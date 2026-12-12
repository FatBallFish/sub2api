#!/usr/bin/env bash
#
# Alibaba Cloud Yunxiao (阿里云效) CI/CD build & remote push-deploy driver for Sub2API.
#
# Commands:
#   ./deploy/yunxiao-ci.sh build  <api|old-frontend|new-frontend|all>
#   ./deploy/yunxiao-ci.sh deploy <api|old-frontend|new-frontend|all>
#
# Required environment variables for `deploy` (configured via Yunxiao Variable Group):
#   SUB2API_DEPLOY_HOST      Target server IP/hostname (default: 159.195.14.17)
#   SUB2API_DEPLOY_PORT      Target SSH port (default: 22)
#   SUB2API_DEPLOY_USER      Target SSH user (default: root)
#   SUB2API_SSH_KEY_B64      Base64-encoded private SSH key (encrypted in Yunxiao Variable Group)
#   SUB2API_SSH_PASSPHRASE   Optional SSH key passphrase (encrypted in Yunxiao Variable Group)
#
# Optional environment variables:
#   TAG / VERSION            Explicit package version (defaults to v<VERSION>-<git-short-sha>)
#   DRY_RUN                  If "true", uploads packages to remote temp dir & verifies checksums/health without overwriting live files
#   SUB2API_USER_SITE_DIR    Default: /opt/1panel/www/sites/mikiko.cc/index
#   SUB2API_ADMIN_SITE_DIR   Default: /opt/1panel/www/sites/admin.mikiko.cc/index
#   SUB2API_API_INSTALL_DIR  Default: /opt/sub2api
#   SUB2API_API_CONFIG_DIR   Default: /etc/sub2api

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUTPUT_DIR="${OUTPUT_DIR:-$ROOT_DIR/release}"

GO_VERSION="${GO_VERSION:-1.27.5}"
NODE_VERSION="${NODE_VERSION:-24.12.0}"
PNPM_VERSION="${PNPM_VERSION:-10.26.1}"
CACHE_ROOT="${CACHE_ROOT:-/root/.cache}"
TOOLCHAIN_DIR="${CACHE_ROOT}/toolchains"

log() {
  printf '[yunxiao-ci] %s\n' "$*"
}

die() {
  printf '[yunxiao-ci] ERROR: %s\n' "$*" >&2
  exit 1
}

ensure_system_tools() {
  local need_install=()
  for bin in curl tar gzip xz; do
    command -v "$bin" >/dev/null 2>&1 || need_install+=("$bin")
  done
  if ! command -v ssh >/dev/null 2>&1 || ! command -v ssh-keygen >/dev/null 2>&1; then
    need_install+=("openssh-clients")
  fi
  if (( ${#need_install[@]} > 0 )); then
    log "installing system packages: ${need_install[*]}"
    if command -v yum >/dev/null 2>&1; then
      yum install -y "${need_install[@]}"
    elif command -v apt-get >/dev/null 2>&1; then
      apt-get update -y && apt-get install -y openssh-client xz-utils tar gzip curl ca-certificates
    fi
  fi
}

ensure_go() {
  local go_home="${TOOLCHAIN_DIR}/go${GO_VERSION}"
  if [[ ! -x "${go_home}/bin/go" ]]; then
    log "downloading Go ${GO_VERSION} from domestic mirror"
    mkdir -p "$TOOLCHAIN_DIR"
    local tmp_tar="/tmp/go${GO_VERSION}.linux-amd64.tar.gz"
    rm -f "$tmp_tar"
    curl -fL --retry 3 --connect-timeout 15 \
      "https://mirrors.aliyun.com/golang/go${GO_VERSION}.linux-amd64.tar.gz" \
      -o "$tmp_tar" \
      || curl -fL --retry 3 --connect-timeout 15 \
        "https://golang.google.cn/dl/go${GO_VERSION}.linux-amd64.tar.gz" \
        -o "$tmp_tar"
    local tmp_extract="${TOOLCHAIN_DIR}/.go-extract-$$"
    rm -rf "$tmp_extract" "$go_home"
    mkdir -p "$tmp_extract"
    tar -xzf "$tmp_tar" -C "$tmp_extract"
    mv "$tmp_extract/go" "$go_home"
    rm -rf "$tmp_extract" "$tmp_tar"
  fi

  export GOROOT="$go_home"
  export PATH="${go_home}/bin:${PATH}"
  export GOPROXY="${GOPROXY:-https://goproxy.cn,https://mirrors.aliyun.com/goproxy/,direct}"
  export GOMODCACHE="${GOMODCACHE:-/go/pkg/mod}"
  export GOCACHE="${GOCACHE:-${CACHE_ROOT}/go-build}"
  export GOTOOLCHAIN=local
  mkdir -p "$GOMODCACHE" "$GOCACHE"
  log "using $(go version)"
}

ensure_node_pnpm() {
  local node_home="${TOOLCHAIN_DIR}/node-v${NODE_VERSION}-linux-x64"
  if [[ ! -x "${node_home}/bin/node" ]]; then
    log "downloading Node.js v${NODE_VERSION} from npmmirror"
    mkdir -p "$TOOLCHAIN_DIR"
    local tmp_tar="/tmp/node-v${NODE_VERSION}-linux-x64.tar.xz"
    rm -f "$tmp_tar"
    curl -fL --retry 3 --connect-timeout 15 \
      "https://npmmirror.com/mirrors/node/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" \
      -o "$tmp_tar"
    local tmp_extract="${TOOLCHAIN_DIR}/.node-extract-$$"
    rm -rf "$tmp_extract" "$node_home"
    mkdir -p "$tmp_extract"
    tar -xJf "$tmp_tar" -C "$tmp_extract"
    mv "${tmp_extract}/node-v${NODE_VERSION}-linux-x64" "$node_home"
    rm -rf "$tmp_extract" "$tmp_tar"
  fi

  export PATH="${node_home}/bin:${PATH}"
  export npm_config_registry="${npm_config_registry:-https://registry.npmmirror.com}"

  if [[ ! -x "${node_home}/bin/pnpm" ]]; then
    log "installing pnpm@${PNPM_VERSION} from npmmirror"
    npm install -g "pnpm@${PNPM_VERSION}" --registry=https://registry.npmmirror.com
  fi

  mkdir -p "${CACHE_ROOT}/pnpm-store"
  pnpm config set store-dir "${CACHE_ROOT}/pnpm-store" >/dev/null 2>&1 || true
  pnpm config set registry "https://registry.npmmirror.com" >/dev/null 2>&1 || true
  export PNPM_CMD="${node_home}/bin/pnpm"
  log "using node $(node -v), pnpm $(pnpm -v)"
}

resolve_package_version() {
  local explicit="${VERSION:-${TAG:-}}"
  if [[ -n "$explicit" && "$explicit" != "auto" && "$explicit" != "latest" ]]; then
    printf '%s\n' "${explicit#v}"
    return
  fi

  if [[ -x "$ROOT_DIR/backend/scripts/resolve-version.sh" ]]; then
    "$ROOT_DIR/backend/scripts/resolve-version.sh" | tr -d '\r\n'
    printf '\n'
    return
  fi

  local base_ver="0.0.0"
  if [[ -f "$ROOT_DIR/backend/cmd/server/VERSION" ]]; then
    base_ver="$(tr -d '\r\n' < "$ROOT_DIR/backend/cmd/server/VERSION")"
  fi
  printf '%s\n' "${base_ver#v}"
}

run_build() {
  local target="$1"
  ensure_system_tools

  case "$target" in
    api)
      ensure_go
      ;;
    old-frontend|new-frontend)
      ensure_node_pnpm
      ;;
    all)
      ensure_go
      ensure_node_pnpm
      ;;
    *)
      die "unsupported build target: $target"
      ;;
  esac

  local pkg_ver
  pkg_ver="$(resolve_package_version)"
  log "building target='${target}' version='${pkg_ver}'"

  "$ROOT_DIR/deploy/package-release.sh" --output-dir "$OUTPUT_DIR" clean
  "$ROOT_DIR/deploy/package-release.sh" --version "$pkg_ver" --output-dir "$OUTPUT_DIR" "$target"
  cp "$ROOT_DIR/deploy/remote-deploy.sh" "$OUTPUT_DIR/remote-deploy.sh"
  chmod +x "$OUTPUT_DIR/remote-deploy.sh"

  log "release artifacts ready in $OUTPUT_DIR:"
  ls -lh "$OUTPUT_DIR"
  if [[ -f "$OUTPUT_DIR/checksums.txt" ]]; then
    cat "$OUTPUT_DIR/checksums.txt"
  fi
}

run_deploy() {
  local target="$1"
  case "$target" in
    api|old-frontend|new-frontend|all) ;;
    *) die "unsupported deploy target: $target" ;;
  esac

  ensure_system_tools

  local host="${SUB2API_DEPLOY_HOST:-159.195.14.17}"
  local port="${SUB2API_DEPLOY_PORT:-22}"
  local user="${SUB2API_DEPLOY_USER:-root}"
  local key_b64="${SUB2API_SSH_KEY_B64:-}"
  local passphrase="${SUB2API_SSH_PASSPHRASE:-}"
  local user_site_dir="${SUB2API_USER_SITE_DIR:-/opt/1panel/www/sites/mikiko.cc/index}"
  local admin_site_dir="${SUB2API_ADMIN_SITE_DIR:-/opt/1panel/www/sites/admin.mikiko.cc/index}"
  local api_install_dir="${SUB2API_API_INSTALL_DIR:-/opt/sub2api}"
  local api_config_dir="${SUB2API_API_CONFIG_DIR:-/etc/sub2api}"
  local dry_run="${DRY_RUN:-false}"

  [[ -n "$key_b64" ]] || die "SUB2API_SSH_KEY_B64 is empty; bind the sub2api-overseas-deploy variable group in Yunxiao"
  [[ -d "$OUTPUT_DIR" ]] || die "release directory not found: $OUTPUT_DIR (run 'build' first)"

  local tmp_ssh_dir
  tmp_ssh_dir="$(mktemp -d /tmp/sub2api-ssh.XXXXXX)"
  chmod 700 "$tmp_ssh_dir"
  trap 'rm -rf "'"$tmp_ssh_dir"'"' EXIT

  local key_file="${tmp_ssh_dir}/id_deploy"
  printf '%s' "$key_b64" | tr -d ' \t\r\n' | base64 -d > "$key_file"
  if [[ -n "$(tail -c 1 "$key_file" 2>/dev/null || true)" ]]; then
    printf '\n' >> "$key_file"
  fi
  chmod 600 "$key_file"

  if [[ -n "$passphrase" ]]; then
    ssh-keygen -p -P "$passphrase" -N "" -f "$key_file" </dev/null >/dev/null
  fi

  local files_to_ship=("remote-deploy.sh")
  [[ -f "$OUTPUT_DIR/checksums.txt" ]] && files_to_ship+=("checksums.txt")

  local pkg
  case "$target" in
    api)
      pkg="$(cd "$OUTPUT_DIR" && ls -1 sub2api-api_*.tar.gz | tail -n 1)"
      files_to_ship+=("$pkg")
      ;;
    old-frontend)
      pkg="$(cd "$OUTPUT_DIR" && ls -1 sub2api-old-frontend_*.tar.gz | tail -n 1)"
      files_to_ship+=("$pkg")
      ;;
    new-frontend)
      pkg="$(cd "$OUTPUT_DIR" && ls -1 sub2api-new-frontend_*.tar.gz | tail -n 1)"
      files_to_ship+=("$pkg")
      ;;
    all)
      while IFS= read -r f; do
        [[ -n "$f" ]] && files_to_ship+=("$f")
      done < <(cd "$OUTPUT_DIR" && ls -1 sub2api-api_*.tar.gz sub2api-old-frontend_*.tar.gz sub2api-new-frontend_*.tar.gz)
      ;;
  esac

  local remote_stage="/tmp/sub2api-yunxiao-release-${BUILD_NUMBER:-$$}-$(date +%s)"
  log "pushing [${files_to_ship[*]}] to ${user}@${host}:${port} (target=${target}, dry_run=${dry_run})"

  local ssh_opts=(
    -F /dev/null
    -p "$port"
    -i "$key_file"
    -o BatchMode=yes
    -o IdentitiesOnly=yes
    -o StrictHostKeyChecking=accept-new
    -o ConnectTimeout=20
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=6
  )

  tar -cf - -C "$OUTPUT_DIR" "${files_to_ship[@]}" | ssh "${ssh_opts[@]}" "${user}@${host}" "
    set -euo pipefail
    REMOTE_STAGE='${remote_stage}'
    trap 'rm -rf \"\$REMOTE_STAGE\"' EXIT
    mkdir -p \"\$REMOTE_STAGE\"
    tar -xf - -C \"\$REMOTE_STAGE\"
    chmod +x \"\$REMOTE_STAGE/remote-deploy.sh\"

    echo '[remote] uploaded files:'
    ls -lh \"\$REMOTE_STAGE\"
    if [[ -f \"\$REMOTE_STAGE/checksums.txt\" ]]; then
      (
        cd \"\$REMOTE_STAGE\"
        for archive in sub2api-*.tar.gz; do
          [[ -f \"\$archive\" ]] || continue
          expected=\$(awk -v f=\"\$archive\" '\$2 == f { print \$1; exit }' checksums.txt)
          if [[ -n \"\$expected\" ]]; then
            actual=\$(sha256sum \"\$archive\" | awk '{print \$1}')
            [[ \"\$actual\" == \"\$expected\" ]] || { echo \"SHA256 mismatch for \$archive\" >&2; exit 1; }
            echo \"[remote] SHA256 OK: \$archive (\$actual)\"
          fi
        done
      )
    fi

    if [[ '${dry_run}' == 'true' ]]; then
      echo '[remote] DRY_RUN=true: verified SSH push & SHA256 checksums without modifying live files.'
      systemctl is-active sub2api
      curl -fsS http://127.0.0.1:8080/health && echo ''
      exit 0
    fi

    \"\$REMOTE_STAGE/remote-deploy.sh\" \
      --release-dir \"\$REMOTE_STAGE\" \
      --user-site-dir '${user_site_dir}' \
      --admin-site-dir '${admin_site_dir}' \
      --api-install-dir '${api_install_dir}' \
      --api-config-dir '${api_config_dir}' \
      '${target}'

    echo '[remote] running post-deploy verification probes...'
    if [[ '${target}' == 'api' || '${target}' == 'all' ]]; then
      curl -fsS http://127.0.0.1:8080/health && echo ''
    fi
    if [[ '${target}' == 'old-frontend' || '${target}' == 'all' ]]; then
      CODE=\$(curl -sk -o /dev/null -w '%{http_code}' --resolve admin.mikiko.cc:443:127.0.0.1 https://admin.mikiko.cc/)
      echo \"[remote] https://admin.mikiko.cc/ -> HTTP \$CODE\"
      [[ \"\$CODE\" == '200' ]]
    fi
    if [[ '${target}' == 'new-frontend' || '${target}' == 'all' ]]; then
      CODE=\$(curl -sk -o /dev/null -w '%{http_code}' --resolve mikiko.cc:443:127.0.0.1 https://mikiko.cc/)
      echo \"[remote] https://mikiko.cc/ -> HTTP \$CODE\"
      [[ \"\$CODE\" == '200' ]]
    fi
    echo '[remote] deployment succeeded!'
  "
}

main() {
  local action="${1:-}"
  local target="${2:-}"
  [[ -n "$action" && -n "$target" ]] || die "usage: $0 <build|deploy> <api|old-frontend|new-frontend|all>"

  case "$action" in
    build)
      run_build "$target"
      ;;
    deploy)
      run_deploy "$target"
      ;;
    *)
      die "unknown action: $action"
      ;;
  esac
}

main "$@"

#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_DIR="${RELEASE_DIR:-$SCRIPT_DIR}"
USER_SITE_DIR="${USER_SITE_DIR:-/opt/1panel/www/sites/mikiko.cc/index}"
ADMIN_SITE_DIR="${ADMIN_SITE_DIR:-/opt/1panel/www/sites/admin.mikiko.cc/index}"
API_INSTALL_DIR="${API_INSTALL_DIR:-/opt/sub2api}"
API_CONFIG_DIR="${API_CONFIG_DIR:-/etc/sub2api}"
SERVICE_NAME="${SERVICE_NAME:-sub2api}"
SERVICE_USER="${SERVICE_USER:-sub2api}"
HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:8080/health}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-30}"

usage() {
  cat <<EOF
Usage:
  sudo ./remote-deploy.sh [options] <api|old-frontend|new-frontend|all>

Options:
  --release-dir <path>         Directory containing sub2api-*.tar.gz (default: ${RELEASE_DIR})
  --user-site-dir <path>       New user frontend root (default: ${USER_SITE_DIR})
  --admin-site-dir <path>      Old admin frontend root (default: ${ADMIN_SITE_DIR})
  --api-install-dir <path>     API install directory (default: ${API_INSTALL_DIR})
  --api-config-dir <path>      API config directory (default: ${API_CONFIG_DIR})
  --service-name <name>        systemd service name (default: ${SERVICE_NAME})
  --service-user <user>        systemd service user (default: ${SERVICE_USER})
  --health-url <url>           API health check URL (default: ${HEALTH_URL})
  --health-timeout <seconds>   Health check timeout seconds (default: ${HEALTH_TIMEOUT})
  -h, --help                   Show this help
EOF
}

log() {
  printf '[remote-deploy] %s\n' "$*"
}

die() {
  printf '[remote-deploy] ERROR: %s\n' "$*" >&2
  exit 1
}

require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    die "please run as root"
  fi
}

parse_args() {
  COMMAND=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --release-dir)
        RELEASE_DIR="${2:-}"
        [[ -n "$RELEASE_DIR" ]] || die "--release-dir requires a path"
        shift 2
        ;;
      --user-site-dir)
        USER_SITE_DIR="${2:-}"
        [[ -n "$USER_SITE_DIR" ]] || die "--user-site-dir requires a path"
        shift 2
        ;;
      --admin-site-dir)
        ADMIN_SITE_DIR="${2:-}"
        [[ -n "$ADMIN_SITE_DIR" ]] || die "--admin-site-dir requires a path"
        shift 2
        ;;
      --api-install-dir)
        API_INSTALL_DIR="${2:-}"
        [[ -n "$API_INSTALL_DIR" ]] || die "--api-install-dir requires a path"
        shift 2
        ;;
      --api-config-dir)
        API_CONFIG_DIR="${2:-}"
        [[ -n "$API_CONFIG_DIR" ]] || die "--api-config-dir requires a path"
        shift 2
        ;;
      --service-name)
        SERVICE_NAME="${2:-}"
        [[ -n "$SERVICE_NAME" ]] || die "--service-name requires a value"
        shift 2
        ;;
      --service-user)
        SERVICE_USER="${2:-}"
        [[ -n "$SERVICE_USER" ]] || die "--service-user requires a value"
        shift 2
        ;;
      --health-url)
        HEALTH_URL="${2:-}"
        [[ -n "$HEALTH_URL" ]] || die "--health-url requires a value"
        shift 2
        ;;
      --health-timeout)
        HEALTH_TIMEOUT="${2:-}"
        [[ "$HEALTH_TIMEOUT" =~ ^[0-9]+$ ]] || die "--health-timeout must be numeric"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      api|old-frontend|new-frontend|all)
        COMMAND="$1"
        shift
        ;;
      *)
        die "unknown argument: $1"
        ;;
    esac
  done

  [[ -n "$COMMAND" ]] || {
    usage
    exit 1
  }
}

find_package() {
  local pattern="$1"
  local match
  match="$(find "$RELEASE_DIR" -maxdepth 1 -type f -name "$pattern" | sort | tail -n 1)"
  [[ -n "$match" && -f "$match" ]] || die "package matching '$pattern' not found in $RELEASE_DIR"
  printf '%s\n' "$match"
}

verify_checksum_if_present() {
  local archive="$1"
  local checksum_file="$RELEASE_DIR/checksums.txt"
  [[ -f "$checksum_file" ]] || return 0

  local base
  base="$(basename "$archive")"
  local expected
  expected="$(awk -v f="$base" '$2 == f { print $1; exit }' "$checksum_file")"
  [[ -n "$expected" ]] || return 0

  local actual
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$archive" | awk '{print $1}')"
  else
    actual="$(shasum -a 256 "$archive" | awk '{print $1}')"
  fi

  [[ "$actual" == "$expected" ]] || die "checksum mismatch for $base: expected $expected, got $actual"
  log "verified SHA256 for $base"
}

wait_for_api_health() {
  local elapsed=0
  while (( elapsed < HEALTH_TIMEOUT )); do
    if systemctl is-active --quiet "$SERVICE_NAME" && curl -fsS --max-time 3 "$HEALTH_URL" >/dev/null 2>&1; then
      log "API service '$SERVICE_NAME' is active and healthy ($HEALTH_URL)"
      return 0
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  return 1
}

deploy_api() {
  local archive
  archive="$(find_package 'sub2api-api_*.tar.gz')"
  verify_checksum_if_present "$archive"

  local stage
  stage="$(mktemp -d /tmp/sub2api-api-stage.XXXXXX)"

  log "extracting $(basename "$archive")"
  tar -xzf "$archive" -C "$stage"
  if [[ ! -x "$stage/sub2api" || ! -x "$stage/sub2api-service.sh" ]]; then
    rm -rf "$stage"
    die "sub2api binary or sub2api-service.sh missing in archive"
  fi

  local had_prev=false
  if [[ -f "$API_INSTALL_DIR/sub2api" ]]; then
    log "backing up current binary to $API_INSTALL_DIR/sub2api.prev"
    cp -a "$API_INSTALL_DIR/sub2api" "$API_INSTALL_DIR/sub2api.prev"
    had_prev=true
  fi

  log "installing API binary and migrations via sub2api-service.sh"
  "$stage/sub2api-service.sh" install \
    --binary "$stage/sub2api" \
    --install-dir "$API_INSTALL_DIR" \
    --config-dir "$API_CONFIG_DIR" \
    --service-name "$SERVICE_NAME" \
    --service-user "$SERVICE_USER"
  rm -rf "$stage"

  if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    systemctl start "$SERVICE_NAME"
  fi

  if ! wait_for_api_health; then
    log "ERROR: health check failed after ${HEALTH_TIMEOUT}s; recent service logs:"
    journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 || true
    if [[ "$had_prev" == true && -f "$API_INSTALL_DIR/sub2api.prev" ]]; then
      log "rolling back $API_INSTALL_DIR/sub2api from sub2api.prev"
      cp -a "$API_INSTALL_DIR/sub2api.prev" "$API_INSTALL_DIR/sub2api"
      chown "$SERVICE_USER:$SERVICE_USER" "$API_INSTALL_DIR/sub2api"
      systemctl restart "$SERVICE_NAME" || true
    fi
    die "API deployment failed health check"
  fi

  "$API_INSTALL_DIR/sub2api" -v 2>&1 | head -n 2 || true
}

deploy_static_site() {
  local label="$1"
  local pattern="$2"
  local site_dir="$3"
  local preserve_calculator="$4"

  local archive
  archive="$(find_package "$pattern")"
  verify_checksum_if_present "$archive"

  local parent_dir
  parent_dir="$(dirname "$site_dir")"
  mkdir -p "$parent_dir"

  local stage_dir="${site_dir}.stage-$$"
  rm -rf "$stage_dir"
  mkdir -p "$stage_dir"

  log "extracting $(basename "$archive") for ${label}"
  tar -xzf "$archive" -C "$stage_dir"
  rm -f "$stage_dir/README.txt" "$stage_dir/nginx.example.conf"
  find "$stage_dir" -name '._*' -delete 2>/dev/null || true

  if [[ "$preserve_calculator" == true && ! -f "$stage_dir/relay-pricing-calculator.html" && -f "$site_dir/relay-pricing-calculator.html" ]]; then
    cp -p "$site_dir/relay-pricing-calculator.html" "$stage_dir/relay-pricing-calculator.html"
  fi

  [[ -f "$stage_dir/index.html" ]] || {
    rm -rf "$stage_dir"
    die "index.html missing in extracted ${label} archive"
  }

  chown -R root:root "$stage_dir"
  chmod -R u=rwX,go=rX "$stage_dir"

  local prev_dir="${site_dir}.prev"
  rm -rf "$prev_dir"
  if [[ -d "$site_dir" ]]; then
    mv "$site_dir" "$prev_dir"
  fi
  mv "$stage_dir" "$site_dir"
  log "deployed ${label} -> ${site_dir}"
}

main() {
  parse_args "$@"
  require_root

  case "$COMMAND" in
    api)
      deploy_api
      ;;
    old-frontend)
      deploy_static_site "old admin frontend" "sub2api-old-frontend_*.tar.gz" "$ADMIN_SITE_DIR" true
      ;;
    new-frontend)
      deploy_static_site "new user frontend" "sub2api-new-frontend_*.tar.gz" "$USER_SITE_DIR" false
      ;;
    all)
      deploy_api
      deploy_static_site "old admin frontend" "sub2api-old-frontend_*.tar.gz" "$ADMIN_SITE_DIR" true
      deploy_static_site "new user frontend" "sub2api-new-frontend_*.tar.gz" "$USER_SITE_DIR" false
      ;;
    *)
      usage
      exit 1
      ;;
  esac
}

main "$@"

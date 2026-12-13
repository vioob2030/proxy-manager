#!/usr/bin/env sh
set -eu
umask 0022

APP_DIR="/opt/proxy-manager"
SOURCE_ENV="/etc/proxy-manager/source.env"
PROXYCTL_BIN="/usr/local/bin/proxyctl"
HY2_BIN="/usr/local/bin/hy2"
ANYTLS_BIN="/usr/local/bin/anytls"
SSR_BIN="/usr/local/bin/ssr"
REPO_URL="${PROXY_MANAGER_REPO:-${HY2_MANAGER_REPO:-https://github.com/vioob2030/proxy-manager.git}}"
BRANCH="${PROXY_MANAGER_BRANCH:-${HY2_MANAGER_BRANCH:-main}}"
TMP_DIR=""

cleanup() {
  if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "请使用 root 权限运行。"
    exit 1
  fi
}

install_deps() {
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y ca-certificates curl wget git unzip jq python3 openssl iproute2 procps nftables
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y ca-certificates curl wget git unzip jq python3 openssl iproute procps-ng nftables
  elif command -v yum >/dev/null 2>&1; then
    yum install -y ca-certificates curl wget git unzip jq python3 openssl iproute procps-ng nftables
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache ca-certificates curl wget git unzip jq python3 openssl iproute2 procps nftables bash
  elif command -v zypper >/dev/null 2>&1; then
    zypper --non-interactive install ca-certificates curl wget git unzip jq python3 openssl iproute2 procps nftables
  elif command -v pacman >/dev/null 2>&1; then
    pacman -Sy --noconfirm ca-certificates curl wget git unzip jq python openssl iproute2 procps-ng nftables
  else
    echo "未识别的包管理器，请先安装 curl、wget、git、unzip、jq、python3、openssl、iproute2、nftables。"
    exit 1
  fi
}

persist_source_config() {
  mkdir -p "$(dirname "$SOURCE_ENV")"
  chmod 0700 "$(dirname "$SOURCE_ENV")"
  (
    umask 0177
    cat > "$SOURCE_ENV" <<EOF
PROXY_MANAGER_REPO="${REPO_URL}"
PROXY_MANAGER_BRANCH="${BRANCH}"
EOF
  )
  chmod 0600 "$SOURCE_ENV"
}

validate_staged_tree() {
  src="$1"
  python3 -m py_compile "$src/hy2ctl.py"
  sh -n "$src/install.sh"
  if command -v bash >/dev/null 2>&1; then
    for s in hy2.sh proxyctl.sh anytls-manager.sh ssrmu-modern.sh; do
      bash -n "$src/$s"
    done
  fi
}

sync_project() {
  TMP_DIR="$(mktemp -d)"
  trap cleanup EXIT INT TERM HUP

  echo "正在拉取 proxy-manager 项目 (${REPO_URL} @ ${BRANCH})..."
  if ! git clone --depth 1 --branch "$BRANCH" "$REPO_URL" "$TMP_DIR/src" 2>/dev/null; then
    git clone --depth 1 "$REPO_URL" "$TMP_DIR/src"
  fi

  validate_staged_tree "$TMP_DIR/src"

  mkdir -p "$APP_DIR"
  install -m 0755 "$TMP_DIR/src/proxyctl.sh" "$APP_DIR/proxyctl.sh"
  install -m 0755 "$TMP_DIR/src/hy2ctl.py" "$APP_DIR/hy2ctl.py"
  install -m 0755 "$TMP_DIR/src/hy2.sh" "$APP_DIR/hy2.sh"
  install -m 0755 "$TMP_DIR/src/anytls-manager.sh" "$APP_DIR/anytls-manager.sh"
  install -m 0755 "$TMP_DIR/src/ssrmu-modern.sh" "$APP_DIR/ssrmu-modern.sh"
  install -m 0755 "$TMP_DIR/src/install.sh" "$APP_DIR/install.sh"
  install -m 0644 "$TMP_DIR/src/README.md" "$APP_DIR/README.md"

  persist_source_config

  ln -sf "$APP_DIR/proxyctl.sh" "$PROXYCTL_BIN"
  ln -sf "$APP_DIR/hy2.sh" "$HY2_BIN"
  ln -sf "$APP_DIR/anytls-manager.sh" "$ANYTLS_BIN"
  ln -sf "$APP_DIR/ssrmu-modern.sh" "$SSR_BIN"

  cleanup
  TMP_DIR=""
  trap - EXIT INT TERM HUP
}

main() {
  need_root
  install_deps
  sync_project

  echo "统一管理脚本已安装："
  echo "  总入口   : $PROXYCTL_BIN"
  echo "  Hysteria2: $HY2_BIN"
  echo "  AnyTLS   : $ANYTLS_BIN"
  echo "  SSR      : $SSR_BIN"

  if [ "${AUTO_INSTALL_HY2:-0}" = "1" ]; then
    echo "开始初始化 Hysteria2 服务..."
    "$HY2_BIN" install
  fi
  if [ "${AUTO_INSTALL_ANYTLS:-0}" = "1" ]; then
    echo "开始初始化 AnyTLS 服务..."
    "$ANYTLS_BIN" install
  fi

  if [ "${NO_MENU:-${HY2_NO_MENU:-0}}" != "1" ]; then
    "$PROXYCTL_BIN"
  else
    echo "已跳过自动打开菜单。后续可运行 proxyctl / hy2 / anytls / ssr。"
  fi
}

main "$@"

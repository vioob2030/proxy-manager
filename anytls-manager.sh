#!/usr/bin/env bash
set -Eeuo pipefail
umask 0022

# Official-spec AnyTLS (anytls/anytls-go) one-click installer & manager.
# Reference:
#   - https://github.com/anytls/anytls-go
#   - https://github.com/anytls/anytls-go/blob/main/docs/uri_scheme.md
#   - https://github.com/anytls/anytls-go/blob/main/cmd/server/main.go

PATH=/usr/local/bin:/usr/local/sbin:/bin:/sbin:/usr/bin:/usr/sbin:~/bin
export PATH

SCRIPT_VERSION="1.1.0"
ANYTLS_REPO="anytls/anytls-go"
ANYTLS_BIN="/usr/local/bin/anytls-server"
ANYTLS_DIR="/etc/anytls"
ANYTLS_ENV="${ANYTLS_DIR}/config.env"
ANYTLS_VER_FILE="${ANYTLS_DIR}/version"
ANYTLS_SERVICE="/etc/systemd/system/anytls-server.service"

GREEN='\033[32m'
YELLOW='\033[33m'
RED='\033[31m'
CYAN='\033[36m'
BOLD='\033[1m'
RESET='\033[0m'

info(){ echo -e "${GREEN}[INFO]${RESET} $*"; }
warn(){ echo -e "${YELLOW}[WARN]${RESET} $*" >&2; }
err(){ echo -e "${RED}[ERROR]${RESET} $*" >&2; }
fatal(){ err "$*"; exit 1; }
exists(){ command -v "$1" >/dev/null 2>&1; }

require_root(){ [[ ${EUID} -eq 0 ]] || fatal "请使用 root 权限运行。"; }
require_systemd(){ exists systemctl || fatal "当前系统不支持 systemd，无法托管 anytls-server 服务。"; }

detect_arch(){
  local m
  m="$(uname -m)"
  case "${m}" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *) fatal "暂不支持的系统架构: ${m}（官方 anytls-go 提供 linux_amd64 / linux_arm64）" ;;
  esac
}

ensure_deps(){
  local missing=()
  for cmd in curl unzip openssl python3; do
    exists "${cmd}" || missing+=("${cmd}")
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    return 0
  fi
  info "正在安装缺少的基础依赖: ${missing[*]}"
  if exists apt-get; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y --no-install-recommends ca-certificates curl unzip openssl python3
  elif exists dnf; then
    dnf install -y ca-certificates curl unzip openssl python3
  elif exists yum; then
    yum install -y ca-certificates curl unzip openssl python3
  elif exists apk; then
    apk add --no-cache ca-certificates curl unzip openssl python3 bash
  elif exists zypper; then
    zypper --non-interactive install ca-certificates curl unzip openssl python3
  elif exists pacman; then
    pacman -Sy --noconfirm ca-certificates curl unzip openssl python
  else
    fatal "未识别包管理器，请手动安装: ${missing[*]}"
  fi
}

latest_release_info(){
  # Outputs "tag|sha256" (sha256 may be empty if API is rate-limited)
  local arch tag sha=""
  arch="$(detect_arch)"
  if [[ -n "${ANYTLS_VERSION:-}" ]]; then
    echo "${ANYTLS_VERSION}|"
    return 0
  fi

  local api_json="" api_out=""
  api_json="$(curl -fsSL --retry 3 --connect-timeout 10 --max-time 20 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${ANYTLS_REPO}/releases/latest" 2>/dev/null || true)"
  if [[ -n "${api_json}" ]]; then
    api_out="$(printf '%s' "${api_json}" | python3 -c '
import json, sys
arch = sys.argv[1]
d = json.load(sys.stdin)
tag = d.get("tag_name", "")
ver = tag.lstrip("v")
want = f"anytls_{ver}_linux_{arch}.zip"
sha = ""
for a in d.get("assets", []):
    if a.get("name") == want:
        dig = str(a.get("digest") or "")
        if dig.startswith("sha256:"):
            sha = dig.split(":", 1)[1].lower()
        break
if tag:
    print(f"{tag}|{sha}")
' "${arch}" 2>/dev/null || true)"
  fi
  if [[ -n "${api_out}" ]]; then
    echo "${api_out}"
    return 0
  fi

  # Fallback without GitHub API quota via 302 redirect URL
  local eff_url
  eff_url="$(curl -fsSLI --retry 2 --connect-timeout 10 --max-time 20 \
    -o /dev/null -w '%{url_effective}' \
    "https://github.com/${ANYTLS_REPO}/releases/latest" 2>/dev/null || true)"
  tag="${eff_url##*/}"
  if [[ "${tag}" =~ ^v?[0-9]+\.[0-9]+ ]]; then
    echo "${tag}|"
    return 0
  fi
  fatal "无法获取 anytls-go 最新版本号，可通过环境变量 ANYTLS_VERSION=v0.0.13 手动指定。"
}

latest_release_tag(){
  local info_pair
  info_pair="$(latest_release_info)"
  echo "${info_pair%%|*}"
}

backup_anytls_binary(){
  [[ -x "${ANYTLS_BIN}" ]] || return 0
  local bdir="${ANYTLS_DIR}/backups"
  local bak_file="${bdir}/anytls-server.$(date -u +%Y%m%d-%H%M%S).bak"
  mkdir -p "${bdir}"
  chmod 0700 "${ANYTLS_DIR}" "${bdir}"
  install -m 0755 "${ANYTLS_BIN}" "${bak_file}"
  # Keep recent 3 backups
  ls -1t "${bdir}"/anytls-server.*.bak 2>/dev/null | tail -n +4 | xargs -r rm -f
  echo "${bak_file}"
}

_ANYTLS_TMPDIR=""

cleanup_anytls_tmp(){
  if [[ -n "${_ANYTLS_TMPDIR:-}" && -d "${_ANYTLS_TMPDIR}" ]]; then
    rm -rf "${_ANYTLS_TMPDIR}"
  fi
  _ANYTLS_TMPDIR=""
}

download_and_install_binary(){
  local tag="$1"
  local expected_sha="${2:-}"
  local ver="${tag#v}"
  local arch url tmpdir zip_path bin_found tmp_bin
  arch="$(detect_arch)"
  url="https://github.com/${ANYTLS_REPO}/releases/download/${tag}/anytls_${ver}_linux_${arch}.zip"
  tmpdir="$(mktemp -d)"
  _ANYTLS_TMPDIR="${tmpdir}"
  trap cleanup_anytls_tmp EXIT INT TERM HUP

  zip_path="${tmpdir}/anytls.zip"
  info "正在下载官方 anytls-go ${tag} (${arch})..."
  curl -fsSL --retry 3 --connect-timeout 15 --max-time 120 "${url}" -o "${zip_path}"
  [[ -s "${zip_path}" ]] || fatal "下载的压缩包为空: ${url}"

  if [[ -n "${expected_sha}" ]]; then
    echo "${expected_sha}  ${zip_path}" | sha256sum -c - >/dev/null \
      || fatal "anytls-go 安装包 SHA-256 校验失败（期望: ${expected_sha}）！"
    info "anytls-go 安装包 SHA-256 校验通过。"
  else
    warn "未获取到 GitHub Release SHA-256 摘要，已使用官方 HTTPS 下载。"
  fi

  unzip -qo "${zip_path}" -d "${tmpdir}/extract"
  bin_found="$(find "${tmpdir}/extract" -type f -name 'anytls-server' | head -n 1 || true)"
  [[ -n "${bin_found}" && -f "${bin_found}" ]] || fatal "压缩包中未找到 anytls-server 可执行文件。"

  tmp_bin="${ANYTLS_BIN}.tmp.$$"
  install -m 0755 "${bin_found}" "${tmp_bin}"
  mv -Tf "${tmp_bin}" "${ANYTLS_BIN}"
  mkdir -p "${ANYTLS_DIR}"
  chmod 0700 "${ANYTLS_DIR}"
  printf '%s\n' "${tag}" > "${ANYTLS_VER_FILE}"
  cleanup_anytls_tmp
  trap - EXIT INT TERM HUP
  info "已安装 ${ANYTLS_BIN} (${tag})"
}

detect_public_ip(){
  local ip
  for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://ipv4.icanhazip.com"; do
    ip="$(curl -fsS4 --connect-timeout 4 --max-time 6 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -n "${ip}" ]]; then
      echo "${ip}"
      return 0
    fi
  done
  for url in "https://api64.ipify.org" "https://ifconfig.me/ip" "https://ipv6.icanhazip.com"; do
    ip="$(curl -fsS6 --connect-timeout 4 --max-time 6 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -n "${ip}" ]]; then
      echo "${ip}"
      return 0
    fi
  done
  echo "YOUR_SERVER_IP"
}

gen_password(){
  openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 24
}

load_env(){
  [[ -f "${ANYTLS_ENV}" ]] || return 0
  # Safe systemd EnvironmentFile parser (immune to $, backticks, quotes, backslashes)
  local key val
  while IFS= read -r -d '' key && IFS= read -r -d '' val; do
    case "${key}" in
      LISTEN_ADDR|LISTEN_PORT|PASSWORD|PUBLIC_HOST|SNI|NODE_NAME|PADDING_SCHEME_FILE)
        printf -v "${key}" '%s' "${val}"
        ;;
    esac
  done < <(python3 - "${ANYTLS_ENV}" << 'PY'
import sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    for raw in f:
        line = raw.rstrip("\r\n")
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        if len(v) >= 2 and v[0] == '"' and v[-1] == '"':
            out, i, inner = [], 0, v[1:-1]
            while i < len(inner):
                if inner[i] == "\\" and i + 1 < len(inner):
                    out.append(inner[i + 1])
                    i += 2
                else:
                    out.append(inner[i])
                    i += 1
            v = "".join(out)
        sys.stdout.write(k + "\0" + v + "\0")
PY
  )
}

save_env(){
  if [[ "${PASSWORD:-}" == *'$'* ]]; then
    warn "密码包含 '$' 字符，建议尽量使用字母数字或普通符号以避免 systemd 参数解析异常。"
  fi
  mkdir -p "${ANYTLS_DIR}"
  chmod 0700 "${ANYTLS_DIR}"
  python3 - "${ANYTLS_ENV}" \
    "${LISTEN_ADDR}" "${LISTEN_PORT}" "${PASSWORD}" \
    "${PUBLIC_HOST}" "${SNI}" "${NODE_NAME}" "${PADDING_SCHEME_FILE}" << 'PY'
import os, sys
env_path = sys.argv[1]
keys = ["LISTEN_ADDR", "LISTEN_PORT", "PASSWORD", "PUBLIC_HOST", "SNI", "NODE_NAME", "PADDING_SCHEME_FILE"]
vals = sys.argv[2:9]
lines = []
for k, v in zip(keys, vals):
    if "\n" in v or "\r" in v:
        raise SystemExit(f"配置项 {k} 不能包含换行符")
    esc = v.replace("\\", "\\\\").replace('"', '\\"')
    lines.append(f'{k}="{esc}"\n')
tmp = f"{env_path}.tmp.{os.getpid()}"
with open(tmp, "w", encoding="utf-8", newline="\n") as f:
    f.writelines(lines)
os.chmod(tmp, 0o600)
os.replace(tmp, env_path)
PY
}

stage_padding_scheme(){
  local src="$1"
  local dst="${ANYTLS_DIR}/padding-scheme.txt"
  if [[ -z "${src}" ]]; then
    rm -f "${dst}"
    echo ""
    return 0
  fi
  [[ -r "${src}" ]] || fatal "指定的 padding-scheme 文件不可读: ${src}"
  mkdir -p "${ANYTLS_DIR}"
  chmod 0700 "${ANYTLS_DIR}"
  if [[ "$(readlink -f "${src}")" != "$(readlink -f "${dst}" 2>/dev/null || echo "${dst}")" ]]; then
    install -m 0600 "${src}" "${dst}"
  fi
  echo "${dst}"
}
open_tcp_firewall(){
  local port="$1"
  if exists ufw && ufw status 2>/dev/null | head -n 1 | grep -qi active; then
    ufw allow "${port}/tcp" >/dev/null 2>&1 || true
    return 0
  fi
  if exists firewall-cmd && [[ "$(firewall-cmd --state 2>/dev/null || true)" == "running" ]]; then
    firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
    return 0
  fi
  if exists iptables; then
    iptables -C INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport "${port}" -j ACCEPT || true
  fi
  if exists ip6tables; then
    ip6tables -C INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || ip6tables -I INPUT -p tcp --dport "${port}" -j ACCEPT || true
  fi
}

close_tcp_firewall(){
  local port="$1"
  [[ -n "${port}" ]] || return 0
  if exists ufw && ufw status 2>/dev/null | head -n 1 | grep -qi active; then
    ufw delete allow "${port}/tcp" >/dev/null 2>&1 || true
    return 0
  fi
  if exists firewall-cmd && [[ "$(firewall-cmd --state 2>/dev/null || true)" == "running" ]]; then
    firewall-cmd --permanent --remove-port="${port}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
    return 0
  fi
  if exists iptables; then
    while iptables -C INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null; do
      iptables -D INPUT -p tcp --dport "${port}" -j ACCEPT || break
    done
  fi
  if exists ip6tables; then
    while ip6tables -C INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null; do
      ip6tables -D INPUT -p tcp --dport "${port}" -j ACCEPT || break
    done
  fi
}

write_systemd_unit(){
  load_env
  local exec_cmd="${ANYTLS_BIN} -l \"\${LISTEN_ADDR}\" -p \"\${PASSWORD}\""
  if [[ -n "${PADDING_SCHEME_FILE:-}" ]]; then
    exec_cmd="${exec_cmd} -padding-scheme \"\${PADDING_SCHEME_FILE}\""
  fi

  local tmp_unit
  tmp_unit="$(mktemp)"
  cat > "${tmp_unit}" <<EOF
[Unit]
Description=AnyTLS Official Reference Server (anytls-go)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
EnvironmentFile=${ANYTLS_ENV}
ExecStartPre=+/usr/local/bin/anytls firewall
ExecStart=${exec_cmd}
Restart=always
RestartSec=3s
LimitNOFILE=65535
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectControlGroups=true
ProtectKernelModules=true
RestrictSUIDSGID=true

[Install]
WantedBy=multi-user.target
EOF
  install -m 0644 "${tmp_unit}" "${ANYTLS_SERVICE}"
  rm -f "${tmp_unit}"
  systemctl daemon-reload
  systemctl enable anytls-server.service >/dev/null 2>&1 || true
}

sync_firewall(){
  require_root
  [[ -f "${ANYTLS_ENV}" ]] || return 0
  load_env
  [[ -n "${LISTEN_PORT:-}" ]] && open_tcp_firewall "${LISTEN_PORT}"
}

sync_unit(){
  require_root
  require_systemd
  [[ -f "${ANYTLS_ENV}" ]] || return 0
  write_systemd_unit
}

check_port_available(){
  local port="$1"
  if exists ss; then
    if ss -lntH 2>/dev/null | awk '{print $4}' | grep -Eq "(:|\])${port}$"; then
      return 1
    fi
  fi
  return 0
}

install_anytls(){
  require_root
  require_systemd
  ensure_deps

  local default_port="8443"
  local default_host default_pass default_sni="www.bing.com" default_name="AnyTLS"
  default_host="$(detect_public_ip)"
  default_pass="$(gen_password)"

  local input_port input_host input_pass input_sni input_name input_padding=""
  if [[ "${ANYTLS_NONINTERACTIVE:-0}" == "1" ]]; then
    input_port="${ANYTLS_PORT:-${default_port}}"
    input_host="${ANYTLS_HOST:-${default_host}}"
    input_pass="${ANYTLS_PASSWORD:-${default_pass}}"
    input_sni="${ANYTLS_SNI:-${default_sni}}"
    input_name="${ANYTLS_NODE_NAME:-${default_name}}"
    input_padding="${ANYTLS_PADDING_SCHEME:-}"
  else
    echo -e "\n${BOLD}${CYAN}=== 安装官方 AnyTLS (anytls-go) ===${RESET}"
    echo "提示：Hysteria2 占用 443/udp，AnyTLS 仅监听 TCP，默认 8443/tcp（如 443/tcp 未被占用也可用 443）。"
    read -r -p "监听端口 [默认 ${default_port}]: " input_port
    input_port="${input_port:-${default_port}}"
    read -r -p "服务器公网 IP 或域名 [默认 ${default_host}]: " input_host
    input_host="${input_host:-${default_host}}"
    read -r -p "连接密码 [留空自动生成随机强密码]: " input_pass
    input_pass="${input_pass:-${default_pass}}"
    read -r -p "伪装 SNI（客户端填写，留空默认 ${default_sni}）: " input_sni
    input_sni="${input_sni:-${default_sni}}"
    read -r -p "节点显示名称 [默认 ${default_name}]: " input_name
    input_name="${input_name:-${default_name}}"
    read -r -p "自定义 padding-scheme 文件路径 [留空使用官方默认]: " input_padding
  fi

  [[ "${input_port}" =~ ^[0-9]+$ ]] && (( input_port >= 1 && input_port <= 65535 )) || fatal "无效端口: ${input_port}"
  if [[ -n "${input_padding}" && ! -r "${input_padding}" ]]; then
    fatal "指定的 padding-scheme 文件不可读: ${input_padding}"
  fi

  if ! check_port_available "${input_port}"; then
    warn "检测到 TCP ${input_port} 当前已被其他进程监听，如果启动失败请更换端口。"
  fi

  local info_pair tag sha
  info_pair="$(latest_release_info)"
  tag="${info_pair%%|*}"
  sha="${info_pair#*|}"
  download_and_install_binary "${tag}" "${sha}"

  LISTEN_ADDR="0.0.0.0:${input_port}"
  LISTEN_PORT="${input_port}"
  PASSWORD="${input_pass}"
  PUBLIC_HOST="${input_host}"
  SNI="${input_sni}"
  NODE_NAME="${input_name}"
  PADDING_SCHEME_FILE="$(stage_padding_scheme "${input_padding}")"

  save_env
  write_systemd_unit
  open_tcp_firewall "${LISTEN_PORT}"

  systemctl restart anytls-server.service
  if verify_anytls_listening; then
    info "AnyTLS 服务已启动并设为开机自启！"
    show_client_info
  else
    err "AnyTLS 启动或监听异常，请查看日志："
    journalctl -u anytls-server.service -n 20 --no-pager || true
    exit 1
  fi
}

verify_anytls_listening(){
  load_env
  local i=0
  while (( i < 10 )); do
    if systemctl is-active --quiet anytls-server.service; then
      if ! exists ss || ss -H -ltn "sport = :${LISTEN_PORT}" 2>/dev/null | grep -q .; then
        return 0
      fi
    fi
    sleep 0.5
    i=$((i + 1))
  done
  return 1
}

update_anytls(){
  require_root
  require_systemd
  ensure_deps
  local current="未安装" info_pair latest sha bak_path=""
  [[ -f "${ANYTLS_VER_FILE}" ]] && current="$(cat "${ANYTLS_VER_FILE}")"
  info_pair="$(latest_release_info)"
  latest="${info_pair%%|*}"
  sha="${info_pair#*|}"
  info "当前版本: ${current} | 官方最新: ${latest}"
  if [[ "${current}" == "${latest}" && -x "${ANYTLS_BIN}" ]]; then
    info "当前已是官方最新版本 ${latest}。"
    return 0
  fi
  bak_path="$(backup_anytls_binary || true)"
  download_and_install_binary "${latest}" "${sha}"
  if [[ -f "${ANYTLS_SERVICE}" ]]; then
    write_systemd_unit
    if ! systemctl restart anytls-server.service || ! verify_anytls_listening; then
      err "AnyTLS 内核 ${latest} 启动或监听异常，正在自动回滚..."
      if [[ -n "${bak_path}" && -f "${bak_path}" ]]; then
        install -m 0755 "${bak_path}" "${ANYTLS_BIN}"
        printf '%s\n' "${current}" > "${ANYTLS_VER_FILE}"
        systemctl restart anytls-server.service || true
      fi
      fatal "已自动回滚至 ${current}，请检查兼容性或服务日志 (journalctl -u anytls-server.service)。"
    fi
    info "AnyTLS 内核已更新至 ${latest}，服务重启与端口校验通过。"
  fi
}

render_anytls_info(){
  local raw="${1:-0}"
  [[ -f "${ANYTLS_ENV}" ]] || fatal "尚未初始化 AnyTLS，请先执行安装。"
  load_env

  python3 - "${PUBLIC_HOST}" "${LISTEN_PORT}" "${PASSWORD}" "${SNI}" "${NODE_NAME:-AnyTLS}" "${raw}" << 'PY'
import ipaddress
import sys
from urllib.parse import quote

host, port, password, sni, name, raw = sys.argv[1:7]
name = name.strip() or "AnyTLS"

def is_ip(val: str) -> bool:
    try:
        ipaddress.ip_address(val.strip("[]"))
        return True
    except ValueError:
        return False

host_uri = host
try:
    ip_obj = ipaddress.ip_address(host.strip("[]"))
    if ip_obj.version == 6:
        host_uri = f"[{ip_obj.compressed}]"
except ValueError:
    pass

# Official URI format per https://github.com/anytls/anytls-go/blob/main/docs/uri_scheme.md
enc_pass = quote(password, safe="")
enc_name = quote(name, safe="")
params = []
if sni and not is_ip(sni):
    params.append(f"sni={quote(sni, safe='')}")
# Official anytls-go reference server generates an in-memory self-signed cert -> insecure=1
params.append("insecure=1")
query = "&".join(params)
uri = f"anytls://{enc_pass}@{host_uri}:{port}/?{query}#{enc_name}"

if raw == "1":
    print(uri)
    sys.exit(0)

uri_display = f"\033[32m{uri}\033[0m" if sys.stdout.isatty() else uri
print("\n=== AnyTLS 节点信息 ===")
print(f"监听端口 : {port}/tcp")
print(f"连接地址 : {host}:{port}")
print(f"认证密码 : {password}")
print(f"SNI      : {sni if (sni and not is_ip(sni)) else '(已省略)'}")
print("\nAnyTLS 节点链接:")
print(uri_display)
PY
}

show_uri(){
  render_anytls_info 1
}

show_client_info(){
  render_anytls_info 0
}

edit_config(){
  require_root
  require_systemd
  [[ -f "${ANYTLS_ENV}" ]] || fatal "尚未安装 AnyTLS，请先执行安装。"
  load_env

  echo -e "\n${BOLD}=== 修改 AnyTLS 配置（直接回车保持原值）===${RESET}"
  read -r -p "监听端口 [${LISTEN_PORT}]: " new_port
  read -r -p "公网地址 [${PUBLIC_HOST}]: " new_host
  read -r -p "连接密码 [当前已设置，输入新密码或留空保持]: " new_pass
  read -r -p "SNI [${SNI}]: " new_sni
  read -r -p "节点名称 [${NODE_NAME}]: " new_name
  read -r -p "padding-scheme 路径 [${PADDING_SCHEME_FILE:-默认}，输入 none 清除]: " new_padding

  local old_port="${LISTEN_PORT}"
  LISTEN_PORT="${new_port:-${LISTEN_PORT}}"
  [[ "${LISTEN_PORT}" =~ ^[0-9]+$ ]] && (( LISTEN_PORT >= 1 && LISTEN_PORT <= 65535 )) || fatal "无效端口: ${LISTEN_PORT}"
  LISTEN_ADDR="0.0.0.0:${LISTEN_PORT}"
  PUBLIC_HOST="${new_host:-${PUBLIC_HOST}}"
  PASSWORD="${new_pass:-${PASSWORD}}"
  SNI="${new_sni:-${SNI}}"
  NODE_NAME="${new_name:-${NODE_NAME}}"
  if [[ "${new_padding}" == "none" ]]; then
    PADDING_SCHEME_FILE="$(stage_padding_scheme "")"
  elif [[ -n "${new_padding}" ]]; then
    PADDING_SCHEME_FILE="$(stage_padding_scheme "${new_padding}")"
  fi

  save_env
  write_systemd_unit
  if [[ -n "${old_port}" && "${old_port}" != "${LISTEN_PORT}" ]]; then
    close_tcp_firewall "${old_port}"
  fi
  open_tcp_firewall "${LISTEN_PORT}"
  if [[ -f /etc/systemd/system/ssr-iptables-restore.service ]] && exists ssr; then
    ssr check >/dev/null 2>&1 || true
  fi
  systemctl restart anytls-server.service
  info "配置已更新并重启 anytls-server。"
  show_client_info
}

show_status(){
  echo "=== AnyTLS (anytls-go) 状态 ==="
  if [[ -x "${ANYTLS_BIN}" ]]; then
    local ver="未知"
    [[ -f "${ANYTLS_VER_FILE}" ]] && ver="$(cat "${ANYTLS_VER_FILE}")"
    echo "内核版本       : ${ver} (${ANYTLS_BIN})"
  else
    echo "内核版本       : 未安装"
  fi
  if [[ -f "${ANYTLS_ENV}" ]]; then
    load_env
    echo "监听地址       : ${LISTEN_ADDR} (TCP)"
  fi
  if exists systemctl && [[ -f "${ANYTLS_SERVICE}" ]]; then
    if systemctl is-active --quiet anytls-server.service; then
      echo "服务状态       : 运行中"
    else
      echo "服务状态       : 已停止"
    fi
  else
    echo "服务状态       : 未配置 systemd 单元"
  fi
}

uninstall_anytls(){
  require_root
  echo -e "\n即将卸载 AnyTLS 并删除："
  echo "  - ${ANYTLS_BIN}"
  echo "  - ${ANYTLS_DIR}"
  echo "  - ${ANYTLS_SERVICE}"
  echo "（proxyctl、Hysteria2 与 SSR 会保留）"
  read -r -p "确认卸载请输入 YES: " confirm
  [[ "${confirm}" == "YES" ]] || { echo "已取消。"; return 0; }

  if [[ -f "${ANYTLS_ENV}" ]]; then
    load_env
    close_tcp_firewall "${LISTEN_PORT:-}"
  fi
  if exists systemctl; then
    systemctl disable --now anytls-server.service >/dev/null 2>&1 || true
    rm -f "${ANYTLS_SERVICE}"
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl reset-failed anytls-server.service >/dev/null 2>&1 || true
  fi
  rm -rf "${ANYTLS_DIR}" "${ANYTLS_BIN}"
  info "AnyTLS 已卸载干净。"
}

show_help(){
  cat <<EOF
anytls-manager.sh v${SCRIPT_VERSION} - 官方 AnyTLS (anytls/anytls-go) 一键管理脚本

用法:
  anytls              打开 AnyTLS 交互管理菜单
  anytls install      一键安装并初始化官方 anytls-server
  anytls update       更新 anytls-server 至官方最新版
  anytls info         查看 AnyTLS 节点链接（URI）
  anytls uri          仅输出纯 AnyTLS 节点链接
  anytls edit         修改端口、密码、SNI 或 padding-scheme
  anytls status       查看服务状态
  anytls restart      重启 anytls-server 服务
  anytls logs         查看最近 50 行服务日志
  anytls uninstall    卸载 AnyTLS（保留 proxyctl / hy2 / ssr）
  anytls --help       显示帮助

非交互安装环境变量:
  ANYTLS_NONINTERACTIVE=1 ANYTLS_PORT=8443 ANYTLS_PASSWORD=... ANYTLS_SNI=www.bing.com anytls install
EOF
}

service_action(){
  local action="$1"
  local msg="$2"
  require_root
  systemctl "${action}" anytls-server.service
  info "${msg}"
}

run_menu_action(){
  set +e
  ( set -Eeuo pipefail; "$@" )
  set -e
  return 0
}

interactive_menu(){
  while true; do
    echo -e "\n${BOLD}${CYAN}=========================================${RESET}"
    echo -e "${BOLD}${CYAN}   AnyTLS 官方内核管理菜单 v${SCRIPT_VERSION}${RESET}"
    echo -e "${BOLD}${CYAN}=========================================${RESET}"
    show_status
    echo "-----------------------------------------"
    echo " 1. 安装 / 重新初始化 AnyTLS（官方 anytls-go）"
    echo " 2. 更新 AnyTLS 内核至官方最新版"
    echo " 3. 查看节点链接（URI）"
    echo " 4. 修改端口 / 密码 / SNI / Padding 方案"
    echo " 5. 启动 AnyTLS"
    echo " 6. 停止 AnyTLS"
    echo " 7. 重启 AnyTLS"
    echo " 8. 查看运行日志"
    echo " 9. 卸载 AnyTLS"
    echo " 0. 返回 / 退出"
    echo "-----------------------------------------"
    read -r -p "请输入选项 [0-9]: " choice || exit 0
    case "${choice}" in
      1) run_menu_action install_anytls ;;
      2) run_menu_action update_anytls ;;
      3) run_menu_action show_client_info ;;
      4) run_menu_action edit_config ;;
      5) run_menu_action service_action start "已启动。" ;;
      6) run_menu_action service_action stop "已停止。" ;;
      7) run_menu_action service_action restart "已重启。" ;;
      8) journalctl -u anytls-server.service -n 50 --no-pager || true ;;
      9) run_menu_action uninstall_anytls ;;
      0) exit 0 ;;
      *) warn "无效选项，请输入 0-9。"; continue ;;
    esac
    echo
    read -r -p "按回车键继续..." _ || exit 0
  done
}

main(){
  case "${1:-}" in
    "") interactive_menu ;;
    -h|--help|help) show_help ;;
    install) install_anytls ;;
    update) update_anytls ;;
    info|config) show_client_info ;;
    uri) show_uri ;;
    edit) edit_config ;;
    firewall) sync_firewall ;;
    sync-unit) sync_unit ;;
    status) show_status ;;
    start) service_action start "已启动。" ;;
    stop) service_action stop "已停止。" ;;
    restart) service_action restart "已重启。" ;;
    logs) journalctl -u anytls-server.service -n 50 --no-pager ;;
    uninstall) uninstall_anytls ;;
    *) err "未知子命令: $1"; show_help; exit 1 ;;
  esac
}

main "$@"

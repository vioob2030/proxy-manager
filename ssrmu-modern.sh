#!/usr/bin/env bash
set -Eeuo pipefail

# Compatibility launcher for the classic Toyo ssrmu.sh menu on modern Linux.
# Optimizations in v0.4.0:
# - Uses isolated /usr/local/bin/ssrmu-python2 instead of overriding /usr/local/bin/python.
# - Fixes ARM64 (aarch64) jq compatibility by binding system jq instead of broken x86 jq-linux32.
# - Prevents Debian bullseye archive injection on Ubuntu; cleans Python 2.7 source tarballs after build.
# - Preserves dynamic Hysteria2 UDP port & AnyTLS TCP port rules across iptables/ip6tables restore.
# - Adds 'ssr uninstall' subcommand for isolated removal.

PATH=/usr/local/bin:/usr/local/sbin:/bin:/sbin:/usr/bin:/usr/sbin:~/bin
export PATH
umask 0022

SCRIPT_VERSION="0.4.0"
ORIGINAL_URL="${SSR_ORIGINAL_URL:-https://raw.githubusercontent.com/ToyoDAdoubiBackup/doubi/master/ssrmu.sh}"
WORKDIR="${SSR_WORKDIR:-/root}"
ORIGINAL_SCRIPT="${SSR_ORIGINAL_SCRIPT:-${WORKDIR}/ssrmu-origin.sh}"
PATCHED_SCRIPT="${SSR_PATCHED_SCRIPT:-${WORKDIR}/ssrmu.sh}"
PY2_PREFIX="${PY2_PREFIX:-/opt/python2.7}"
PY2_BIN="${PY2_PREFIX}/bin/python2.7"
SSR_PY2_LINK="/usr/local/bin/ssrmu-python2"
INIT_FILE="/etc/init.d/ssrmu"
SSR_SYSTEMD_UNIT="${SSR_SYSTEMD_UNIT:-/etc/systemd/system/ssrmu.service}"
SSR_MUDB_FILE="${SSR_MUDB_FILE:-/usr/local/shadowsocksr/mudb.json}"
SSR_API_CONF="${SSR_API_CONF:-/usr/local/shadowsocksr/userapiconfig.py}"
SERVICE_RELOAD_STAMP="/run/ssrmu2-service-reloaded"
INSECURE_DOWNLOAD="${SSR_INSECURE_DOWNLOAD:-0}"

info(){ echo -e "\033[32m[INFO]\033[0m $*"; }
warn(){ echo -e "\033[33m[WARN]\033[0m $*" >&2; }
err(){ echo -e "\033[31m[ERROR]\033[0m $*" >&2; }
fatal(){ err "$*"; exit 1; }
exists(){ command -v "$1" >/dev/null 2>&1; }

require_root(){ [[ ${EUID} -eq 0 ]] || fatal "请使用 root 权限运行。"; }

load_os(){
  OS_ID="unknown"; OS_LIKE=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_LIKE="${ID_LIKE:-}"
  fi
}

is_debian(){ [[ "${OS_ID}" == "debian" ]]; }
is_debian_like(){ [[ "${OS_ID}" == "debian" || "${OS_ID}" == "ubuntu" || "${OS_ID} ${OS_LIKE}" == *debian* || "${OS_ID} ${OS_LIKE}" == *ubuntu* ]]; }
is_rhel_like(){ [[ "${OS_ID} ${OS_LIKE}" == *rhel* || "${OS_ID} ${OS_LIKE}" == *fedora* || "${OS_ID} ${OS_LIKE}" == *centos* || "${OS_ID} ${OS_LIKE}" == *rocky* || "${OS_ID} ${OS_LIKE}" == *alma* ]]; }

download_file(){
  local url="$1" dest="$2"
  local tmp="${dest}.tmp.$$"
  rm -f "${tmp}"
  if exists curl; then
    if [[ "${INSECURE_DOWNLOAD}" == "1" ]]; then
      curl -fsSLk --retry 3 --connect-timeout 15 --max-time 120 "${url}" -o "${tmp}"
    else
      curl -fsSL --retry 3 --connect-timeout 15 --max-time 120 "${url}" -o "${tmp}"
    fi
  elif exists wget; then
    if [[ "${INSECURE_DOWNLOAD}" == "1" ]]; then
      wget --no-check-certificate -q -T 30 -t 3 -O "${tmp}" "${url}"
    else
      wget -q -T 30 -t 3 -O "${tmp}" "${url}"
    fi
  else
    fatal "缺少 curl 或 wget，无法下载文件。"
  fi
  [[ -s "${tmp}" ]] || { rm -f "${tmp}"; fatal "下载文件为空: ${url}"; }
  mv -f "${tmp}" "${dest}"
}

cleanup_python_link_loops(){
  local f target resolved
  for f in "${SSR_PY2_LINK}" /usr/local/bin/python2 /usr/local/bin/python2.7; do
    [[ -L "${f}" ]] || continue
    target="$(readlink "${f}" 2>/dev/null || true)"
    resolved="$(readlink -f "${f}" 2>/dev/null || true)"
    if [[ -z "${resolved}" || "${resolved}" == "${f}" || "${target}" == "${f}" || "${target}" == python2 || "${target}" == python2.7 ]]; then
      warn "移除失效的 Python2 软链: ${f} -> ${target:-?}"
      rm -f "${f}"
    fi
  done
}

install_base_deps(){
  local missing=() cmd
  for cmd in wget curl unzip jq iptables netstat pgrep tar; do
    exists "${cmd}" || missing+=("${cmd}")
  done
  if [[ "${SSR_FORCE_DEPS:-0}" == "1" || ${#missing[@]} -gt 0 ]]; then
    if is_debian_like; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -y
      apt-get install -y --no-install-recommends wget curl ca-certificates unzip jq cron iptables net-tools procps sed grep gawk coreutils tar gzip xz-utils vim-tiny || true
    elif is_rhel_like; then
      local pm="yum"; exists dnf && pm="dnf"
      ${pm} -y makecache || true
      ${pm} -y install wget curl ca-certificates unzip jq cronie iptables iptables-services net-tools procps-ng sed grep gawk coreutils tar gzip xz vim-minimal || true
    else
      warn "未识别系统 ${OS_ID}，尝试使用 apt 兼容方式安装依赖"
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -y || true
      apt-get install -y --no-install-recommends wget curl ca-certificates unzip jq cron iptables net-tools procps sed grep gawk coreutils tar gzip xz-utils vim-tiny || true
    fi
  fi
  exists wget || exists curl || fatal "需要 wget 或 curl"
  exists unzip || fatal "需要 unzip"
  mkdir -p /etc/network/if-pre-up.d /etc/iptables /etc/systemd/system /usr/local/bin "${WORKDIR}"
}

python_is_py2(){
  local bin="$1" resolved
  resolved="$(readlink -f "${bin}" 2>/dev/null || true)"
  [[ -n "${resolved}" && -x "${resolved}" ]] || return 1
  "${resolved}" - <<'PY' >/dev/null 2>&1
import sys
raise SystemExit(0 if sys.version_info[0] == 2 else 1)
PY
}

find_python2(){
  local c r resolved
  cleanup_python_link_loops
  for c in /usr/bin/python2.7 /usr/bin/python2 /bin/python2.7 /bin/python2 "${PY2_BIN}" "${SSR_PY2_LINK}" python2.7 python2; do
    if [[ -x "${c}" ]]; then
      r="${c}"
    elif exists "${c}"; then
      r="$(command -v "${c}")"
    else
      continue
    fi
    resolved="$(readlink -f "${r}" 2>/dev/null || true)"
    [[ -n "${resolved}" ]] || continue
    case "${resolved}" in
      /usr/local/bin/python|/usr/local/bin/python2|/usr/local/bin/python2.7|"${SSR_PY2_LINK}") continue ;;
    esac
    python_is_py2 "${resolved}" && echo "${resolved}" && return 0
  done
  return 1
}

link_python2(){
  local py2="$1" resolved
  resolved="$(readlink -f "${py2}" 2>/dev/null || true)"
  [[ -n "${resolved}" && -x "${resolved}" ]] || fatal "无效的 Python2 路径: ${py2}"
  python_is_py2 "${resolved}" || fatal "目标不是 Python2: ${resolved}"

  # Isolated link for SSR; never override /usr/local/bin/python (which may be Python 3).
  ln -sfn "${resolved}" "${SSR_PY2_LINK}"
  [[ -e /usr/local/bin/python2 ]] || ln -sfn "${resolved}" /usr/local/bin/python2
  [[ -e /usr/local/bin/python2.7 ]] || ln -sfn "${resolved}" /usr/local/bin/python2.7
  info "SSR 专用 Python2 运行时: $(${SSR_PY2_LINK} --version 2>&1) (${SSR_PY2_LINK} -> ${resolved})"
}

install_python2_archive(){
  is_debian || return 1
  info "尝试从 Debian bullseye 归档源安装 Python 2.7..."
  local src="/etc/apt/sources.list.d/ssrmu2-python2-bullseye.list"
  local pref="/etc/apt/preferences.d/ssrmu2-python2-bullseye"
  cat >"${src}" <<'EOF'
deb http://archive.debian.org/debian bullseye main
EOF
  cat >"${pref}" <<'EOF'
Package: *
Pin: release n=bullseye
Pin-Priority: 100
EOF
  apt-get -o Acquire::Check-Valid-Until=false update || true
  DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Check-Valid-Until=false install -y --no-install-recommends python2.7-minimal python2.7 || true
  rm -f "${src}" "${pref}"
  apt-get update || true
  find_python2 >/dev/null 2>&1
}

build_python2(){
  info "正在源码编译 Python 2.7.18 至 ${PY2_PREFIX}（可能需要几分钟）..."
  if is_debian_like; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y --no-install-recommends build-essential wget curl ca-certificates tar gzip make gcc zlib1g-dev libbz2-dev libreadline-dev libsqlite3-dev libffi-dev xz-utils || true
  else
    local pm="yum"; exists dnf && pm="dnf"
    ${pm} -y groupinstall "Development Tools" || true
    ${pm} -y install gcc make wget curl tar gzip zlib-devel bzip2-devel readline-devel sqlite-devel libffi-devel xz-devel || true
  fi
  mkdir -p /usr/local/src
  cd /usr/local/src
  download_file "https://www.python.org/ftp/python/2.7.18/Python-2.7.18.tgz" "/usr/local/src/Python-2.7.18.tgz"
  rm -rf Python-2.7.18
  tar -xzf Python-2.7.18.tgz
  cd Python-2.7.18
  ./configure --prefix="${PY2_PREFIX}" --enable-shared
  make -j"$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)"
  make altinstall
  echo "${PY2_PREFIX}/lib" >/etc/ld.so.conf.d/python2.7-local.conf
  ldconfig || true
  cd /
  rm -rf /usr/local/src/Python-2.7.18 /usr/local/src/Python-2.7.18.tgz
}

ensure_python2(){
  local py2
  cleanup_python_link_loops
  if py2="$(find_python2 2>/dev/null)"; then link_python2 "${py2}"; return 0; fi

  if is_debian_like; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y --no-install-recommends python2.7 python2 || true
  elif is_rhel_like; then
    local pm="yum"; exists dnf && pm="dnf"
    ${pm} -y install python2 python2-libs || ${pm} -y install python27 || true
  fi

  if py2="$(find_python2 2>/dev/null)"; then link_python2 "${py2}"; return 0; fi
  if install_python2_archive && py2="$(find_python2 2>/dev/null)"; then link_python2 "${py2}"; return 0; fi
  build_python2
  py2="$(find_python2 2>/dev/null)" || fatal "无法准备 Python 2.7 运行时"
  link_python2 "${py2}"
}

ensure_cron(){
  if exists systemctl; then
    systemctl enable --now cron >/dev/null 2>&1 || systemctl enable --now crond >/dev/null 2>&1 || true
  fi
  service cron restart >/dev/null 2>&1 || service crond restart >/dev/null 2>&1 || true
}

restore_ssr_firewall(){
  if [[ -s /etc/iptables.up.rules ]] && exists iptables-restore; then
    iptables-restore < /etc/iptables.up.rules || true
  fi
  if [[ -s /etc/ip6tables.up.rules ]] && exists ip6tables-restore; then
    ip6tables-restore < /etc/ip6tables.up.rules || true
  fi
  local hp="" ap="" fw
  if [[ -f /etc/hysteria/config.yaml ]]; then
    hp="$(sed -n 's/^listen:[[:space:]]*.*:\([0-9][0-9]*\).*/\1/p' /etc/hysteria/config.yaml | head -n 1 || true)"
    hp="${hp:-443}"
  fi
  if [[ -f /etc/anytls/config.env ]]; then
    ap="$(grep -E '^LISTEN_PORT=' /etc/anytls/config.env | head -n 1 | cut -d= -f2 | tr -d '"\r' || true)"
  fi
  for fw in iptables ip6tables; do
    exists "${fw}" || continue
    case "${hp}" in
      ""|*[!0-9]*) ;;
      *) "${fw}" -C INPUT -p udp --dport "${hp}" -j ACCEPT 2>/dev/null || "${fw}" -I INPUT -p udp --dport "${hp}" -j ACCEPT || true ;;
    esac
    case "${ap}" in
      ""|*[!0-9]*) ;;
      *) "${fw}" -C INPUT -p tcp --dport "${ap}" -j ACCEPT 2>/dev/null || "${fw}" -I INPUT -p tcp --dport "${ap}" -j ACCEPT || true ;;
    esac
  done
  sync_ssr_firewall
}

install_iptables_restore_unit(){
  exists systemctl || return 0
  local unit_path="/etc/systemd/system/ssr-iptables-restore.service"
  local tmp_unit
  tmp_unit="$(mktemp)"
  # After restoring SSR iptables rules, preserve Hysteria2 UDP port and AnyTLS TCP port rules.
  cat >"${tmp_unit}" <<'EOF'
[Unit]
Description=Restore iptables rules for ShadowsocksR (Hysteria2/AnyTLS coexistence-safe)
DefaultDependencies=no
Before=network-pre.target
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/ssr restore-firewall
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  if [[ ! -f "${unit_path}" ]] || ! cmp -s "${tmp_unit}" "${unit_path}"; then
    install -m 0644 "${tmp_unit}" "${unit_path}"
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable ssr-iptables-restore.service >/dev/null 2>&1 || true
  fi
  rm -f "${tmp_unit}"
}

ensure_ssr_jq(){
  local ssr_jq="/usr/local/shadowsocksr/jq"
  local sys_jq
  sys_jq="$(command -v jq || true)"
  [[ -d /usr/local/shadowsocksr && -n "${sys_jq}" ]] || return 0
  if [[ ! -x "${ssr_jq}" ]] || ! "${ssr_jq}" --version >/dev/null 2>&1; then
    ln -sfn "${sys_jq}" "${ssr_jq}"
    info "已绑定系统 jq 至 ${ssr_jq} (${sys_jq})"
  fi
}

download_original(){
  if [[ -s "${ORIGINAL_SCRIPT}" ]]; then
    info "使用已缓存的原版脚本: ${ORIGINAL_SCRIPT}"
  else
    info "正在下载原版 ssrmu.sh..."
    download_file "${ORIGINAL_URL}" "${ORIGINAL_SCRIPT}"
  fi
}

patch_ssr_scripts(){
  local f
  for f in /usr/local/shadowsocksr/initmudbjson.sh /usr/local/shadowsocksr/logrun.sh /usr/local/shadowsocksr/run.sh /usr/local/shadowsocksr/stop.sh; do
    [[ -f "${f}" ]] || continue
    if grep -Eq '(^|[[:space:]`])python[[:space:]]+' "${f}"; then
      sed -i -E \
        -e "s#([[:space:]\`]|^)python[[:space:]]+(mujson_mgr\\.py|server\\.py|-c)#\\1${SSR_PY2_LINK} \\2#g" \
        "${f}" || true
    fi
  done
}

patch_original(){
  cp -f "${ORIGINAL_SCRIPT}" "${PATCHED_SCRIPT}"
  chmod +x "${PATCHED_SCRIPT}"
  sed -i 's#^PATH=.*#PATH=/usr/local/bin:/usr/local/sbin:/bin:/sbin:/usr/bin:/usr/sbin:~/bin#' "${PATCHED_SCRIPT}"
  sed -i -E \
    -e 's#apt-get install -y python([[:space:]]|$)#apt-get install -y python2.7 || true\1#g' \
    -e 's#yum install -y python([[:space:]]|$)#yum install -y python2 || yum install -y python27 || true\1#g' \
    -e 's#apt-get install -y vim unzip cron net-tools#apt-get install -y vim-tiny unzip cron net-tools iptables jq ca-certificates curl#g' \
    -e 's#apt-get install -y vim unzip cron#apt-get install -y vim-tiny unzip cron net-tools iptables jq ca-certificates curl#g' \
    -e 's#yum install -y vim unzip crond net-tools#yum install -y vim-minimal unzip cronie net-tools iptables-services jq ca-certificates curl#g' \
    -e 's#yum install -y vim unzip crond#yum install -y vim-minimal unzip cronie net-tools iptables-services jq ca-certificates curl#g' \
    -e "s#^([[:space:]]*)python_ver=(\"python\"|python|\"/usr/local/bin/python\"|/usr/local/bin/python)([[:space:]]*)\$#\\1python_ver=\"${SSR_PY2_LINK}\"\\3#g" \
    -e "s#([[:space:](\`]|^)python[[:space:]]+(mujson_mgr\\.py|-h|-c)#\\1${SSR_PY2_LINK} \\2#g" \
    -e 's#mv "jq-linux32" "jq"#if command -v jq >/dev/null 2>\&1 \&\& [ "$(uname -m)" != "i386" ] \&\& [ "$(uname -m)" != "i686" ]; then ln -sfn "$(command -v jq)" "jq"; else mv "jq-linux32" "jq"; fi#g' \
    -e 's#mv "jq-linux64" "jq"#if command -v jq >/dev/null 2>\&1 \&\& [ "$(uname -m)" != "i386" ] \&\& [ "$(uname -m)" != "i686" ]; then ln -sfn "$(command -v jq)" "jq"; else mv "jq-linux64" "jq"; fi#g' \
    -e 's#chmod \+x /etc/init\.d/ssrmu#chmod 0755 /etc/init.d/ssrmu#g' \
    -e 's#chmod \+x /etc/network/if-pre-up\.d/iptables#chmod 0755 /etc/network/if-pre-up.d/iptables#g' \
    -e 's#chmod \+x \$\{jq_file\}#chmod 0755 ${jq_file}#g' \
    "${PATCHED_SCRIPT}"

  if exists python3; then
    python3 - "${PATCHED_SCRIPT}" <<'PY'
import re
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    text = f.read()

# 1. Add "0. 返回 / 退出" to SSR main menu and handle "0)"
old_menu_tail = ' ${Green_font_prefix}15.${Font_color_suffix} 升级脚本\n "'
new_menu_tail = ' ${Green_font_prefix}15.${Font_color_suffix} 升级脚本\n————————————\n ${Green_font_prefix} 0.${Font_color_suffix} 返回 / 退出\n "'
if new_menu_tail not in text and old_menu_tail in text:
    text = text.replace(old_menu_tail, new_menu_tail, 1)

text = text.replace('请输入数字 [1-15]：', '请输入数字 [0-15]：')
text = text.replace('请输入正确的数字 [1-15]', '请输入正确的数字 [0-15]')

old_case = 'case "$num" in\n\t1)'
new_case = (
    'case "$num" in\n'
    '\t0)\n'
    '\tif [[ -n "${SSR_EXIT_SENTINEL:-}" ]]; then : > "${SSR_EXIT_SENTINEL}"; fi\n'
    '\techo "已退出。"\n'
    '\texit 0\n'
    '\t;;\n'
    '\t1)'
)
if '\t0)\n' not in text and old_case in text:
    text = text.replace(old_case, new_case, 1)

# 2. Allow 0/empty to return cleanly to SSR main menu without triggering pause
old_cancel_ret = 'if [[ -n "${SSR_CANCEL_SENTINEL:-}" ]]; then : > "${SSR_CANCEL_SENTINEL}"; fi; echo "已返回。"; exit 0'
text = text.replace(
    '[[ -z "${ssr_modify}" ]] && echo "已取消..." && exit 1',
    f'[[ -z "${{ssr_modify}}" || "${{ssr_modify}}" == "0" ]] && {{ {old_cancel_ret}; }}',
)
text = text.replace(
    '[[ -z "${other_num}" ]] && echo "已取消..." && exit 1',
    f'[[ -z "${{other_num}}" || "${{other_num}}" == "0" ]] && {{ {old_cancel_ret}; }}',
)
text = text.replace(
    '[[ -z "${bbr_num}" ]] && echo "已取消..." && exit 1',
    f'[[ -z "${{bbr_num}}" || "${{bbr_num}}" == "0" ]] && {{ {old_cancel_ret}; }}',
)
text = text.replace(
    ' ${Tip} 用户的用户名和端口是无法修改，如果需要修改请使用脚本的 手动修改功能 !"',
    ' ${Green_font_prefix} 0.${Font_color_suffix} 返回 SSR 主菜单\n \n ${Tip} 用户的用户名和端口是无法修改，如果需要修改请使用脚本的 手动修改功能 !"',
)
text = text.replace(
    '—— 说明：该功能适合于SSR服务端经常进程结束，启动该功能后会每分钟检测一次，当进程不存在则自动启动SSR服务端。"',
    '—— 说明：该功能适合于SSR服务端经常进程结束，启动该功能后会每分钟检测一次，当进程不存在则自动启动SSR服务端。\n  ${Green_font_prefix} 0.${Font_color_suffix} 返回 SSR 主菜单"',
)

# 3. Remove obsolete QR code links, highlight SSR URI, and force node remark to "SSR"
text = re.sub(
    r'ss_link=" SS\s+链接 : \$\{Green_font_prefix\}\$\{SSurl\}\$\{Font_color_suffix\}\s*\\n SS\s+二维码 : .*?"',
    'ss_link=" SS    链接 : ${Green_font_prefix}${SSurl}#SS${Font_color_suffix}"',
    text,
)
old_ssr_block = (
    'SSRbase64=$(urlsafe_base64 "${ip}:${port}:${SSRprotocol}:${method}:${SSRobfs}:${SSRPWDbase64}")\n'
    '\tSSRurl="ssr://${SSRbase64}"\n'
    '\tSSRQRcode="http://doub.pw/qr/qr.php?text=${SSRurl}"\n'
    '\tssr_link=" SSR   链接 : ${Red_font_prefix}${SSRurl}${Font_color_suffix} \\n SSR 二维码 : ${Red_font_prefix}${SSRQRcode}${Font_color_suffix} \\n "'
)
new_ssr_block = (
    'SSRremark=$(urlsafe_base64 "SSR")\n'
    '\tSSRbase64=$(urlsafe_base64 "${ip}:${port}:${SSRprotocol}:${method}:${SSRobfs}:${SSRPWDbase64}/?remarks=${SSRremark}")\n'
    '\tSSRurl="ssr://${SSRbase64}"\n'
    '\tssr_link=" SSR   链接 : ${Green_font_prefix}${SSRurl}${Font_color_suffix} \\n "'
)
if old_ssr_block in text:
    text = text.replace(old_ssr_block, new_ssr_block)
else:
    text = text.replace(
        'SSRbase64=$(urlsafe_base64 "${ip}:${port}:${SSRprotocol}:${method}:${SSRobfs}:${SSRPWDbase64}")',
        'SSRremark=$(urlsafe_base64 "SSR")\n\tSSRbase64=$(urlsafe_base64 "${ip}:${port}:${SSRprotocol}:${method}:${SSRobfs}:${SSRPWDbase64}/?remarks=${SSRremark}")',
    )
    text = re.sub(
        r'ssr_link=" SSR\s+链接 : \$\{(?:Red|Green)_font_prefix\}\$\{SSRurl\}\$\{Font_color_suffix\}\s*\\n SSR\s+二维码 : .*?"',
        'ssr_link=" SSR   链接 : ${Green_font_prefix}${SSRurl}${Font_color_suffix} \\n "',
        text,
    )
text = text.replace(' 在浏览器中，打开二维码链接，就可以看到二维码图片。\n', '')
text = text.replace(
    'update-rc.d -f ssrmu remove',
    'systemctl disable --now ssrmu.service >/dev/null 2>&1 || true; rm -f /etc/systemd/system/ssrmu.service; update-rc.d -f ssrmu remove >/dev/null 2>&1 || true',
)
text = text.replace(
    'echo -e "${Info} ShadowsocksR服务 管理脚本下载完成 !"',
    'if command -v ssr >/dev/null 2>&1; then ssr sync-service >/dev/null 2>&1 || true; fi\n\techo -e "${Info} ShadowsocksR服务 管理脚本下载完成 !"',
)

with open(path, "w", encoding="utf-8", newline="\n") as f:
    f.write(text)
PY
  fi
}

sync_ssr_firewall(){
  [[ -f "${SSR_MUDB_FILE}" ]] || return 0
  exists python3 || return 0
  local ports port
  ports="$(python3 -c '
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        rows = json.load(f)
except Exception:
    rows = []
seen = set()
for r in rows:
    if r.get("enable", 1) == 0:
        continue
    p = r.get("port")
    if isinstance(p, int) and 1 <= p <= 65535 and p not in seen:
        seen.add(p)
        print(p)
' "${SSR_MUDB_FILE}")"
  [[ -n "${ports}" ]] || return 0
  for port in ${ports}; do
    if exists ufw && ufw status 2>/dev/null | head -n 1 | grep -qi active; then
      ufw allow "${port}/tcp" >/dev/null 2>&1 || true
      ufw allow "${port}/udp" >/dev/null 2>&1 || true
      continue
    fi
    if exists firewall-cmd && [[ "$(firewall-cmd --state 2>/dev/null || true)" == "running" ]]; then
      firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 || true
      firewall-cmd --permanent --add-port="${port}/udp" >/dev/null 2>&1 || true
      continue
    fi
    for fw in iptables ip6tables; do
      exists "${fw}" || continue
      "${fw}" -C INPUT -p tcp --dport "${port}" -j ACCEPT 2>/dev/null || "${fw}" -I INPUT -p tcp --dport "${port}" -j ACCEPT || true
      "${fw}" -C INPUT -p udp --dport "${port}" -j ACCEPT 2>/dev/null || "${fw}" -I INPUT -p udp --dport "${port}" -j ACCEPT || true
    done
  done
  if exists firewall-cmd && [[ "$(firewall-cmd --state 2>/dev/null || true)" == "running" ]]; then
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
}

ensure_ssr_systemd_unit(){
  exists systemctl && [[ -d /run/systemd/system ]] || return 0
  [[ -f /usr/local/shadowsocksr/server.py && -x "${SSR_PY2_LINK}" ]] || return 0

  local tmp_unit unit_existed=0 unit_changed=0
  [[ -f "${SSR_SYSTEMD_UNIT}" ]] && unit_existed=1
  tmp_unit="$(mktemp)"
  cat > "${tmp_unit}" <<EOF
[Unit]
Description=ShadowsocksR Server (ssrmu-modern supervised)
After=network-online.target ssr-iptables-restore.service
Wants=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
WorkingDirectory=/usr/local/shadowsocksr
ExecStartPre=+/usr/local/bin/ssr firewall
ExecStart=${SSR_PY2_LINK} /usr/local/shadowsocksr/server.py a
Restart=always
RestartSec=3s
LimitNOFILE=65535
StandardOutput=append:/usr/local/shadowsocksr/ssserver.log
StandardError=append:/usr/local/shadowsocksr/ssserver.log

[Install]
WantedBy=multi-user.target
EOF
  if [[ "${unit_existed}" -eq 0 ]] || ! cmp -s "${tmp_unit}" "${SSR_SYSTEMD_UNIT}"; then
    install -m 0644 "${tmp_unit}" "${SSR_SYSTEMD_UNIT}"
    unit_changed=1
  fi
  rm -f "${tmp_unit}"

  if [[ "${unit_changed}" -eq 1 ]]; then
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable ssrmu.service >/dev/null 2>&1 || true
  fi

  # One-time adoption of legacy SysV nohup server.py into systemd supervision
  if pgrep -f '/usr/local/shadowsocksr/server\.py' >/dev/null 2>&1 && ! systemctl is-active --quiet ssrmu.service; then
    pkill -f '/usr/local/shadowsocksr/server\.py' >/dev/null 2>&1 || true
    sleep 1
    systemctl start ssrmu.service >/dev/null 2>&1 || true
    info "已将 ShadowsocksR 服务纳入 systemd 守护（ssrmu.service，支持崩溃自动重启）。"
  fi

  # Wrap /etc/init.d/ssrmu so classic ssrmu.sh start/stop/restart routes cleanly through systemd
  if [[ -f "${INIT_FILE}" ]] && ! grep -q 'ssrmu-modern-systemd-wrapper' "${INIT_FILE}"; then
    local tmp_init
    tmp_init="$(mktemp)"
    cat > "${tmp_init}" <<'EOF'
#!/bin/bash
# ssrmu-modern-systemd-wrapper
### BEGIN INIT INFO
# Provides:          ShadowsocksR
# Required-Start:    $network $local_fs $remote_fs
# Required-Stop:     $network $local_fs $remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: ShadowsocksR systemd wrapper
### END INIT INFO
case "$1" in
  start)
    systemctl start ssrmu.service && echo -e "\033[32m[信息]\033[0m ShadowsocksR 启动成功 !"
    ;;
  stop)
    systemctl stop ssrmu.service && echo -e "\033[32m[信息]\033[0m ShadowsocksR 停止成功 !"
    ;;
  restart)
    systemctl restart ssrmu.service && echo -e "\033[32m[信息]\033[0m ShadowsocksR 重启成功 !"
    ;;
  status)
    systemctl status ssrmu.service --no-pager
    ;;
  *)
    echo "使用方法: $0 { start | stop | restart | status }"
    exit 1
    ;;
esac
EOF
    install -m 0755 "${tmp_init}" "${INIT_FILE}"
    rm -f "${tmp_init}"
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
}

patch_service(){
  ensure_ssr_jq
  patch_ssr_scripts
  ensure_ssr_systemd_unit
  [[ -f "${INIT_FILE}" ]] || return 0
  local changed=0
  if grep -Eq '^[[:space:]]*python_ver=("python"|python|"/usr/local/bin/python"|/usr/local/bin/python)[[:space:]]*$' "${INIT_FILE}"; then
    sed -i -E \
      "s#^([[:space:]]*)python_ver=(\"python\"|python|\"/usr/local/bin/python\"|/usr/local/bin/python)([[:space:]]*)\$#\1python_ver=\"${SSR_PY2_LINK}\"\3#g" \
      "${INIT_FILE}" || true
    changed=1
  fi
  chmod +x "${INIT_FILE}" || true
  if exists systemctl && { [[ "${changed}" -eq 1 ]] || [[ ! -e "${SERVICE_RELOAD_STAMP}" ]]; }; then
    systemctl daemon-reload >/dev/null 2>&1 || true
    mkdir -p "$(dirname "${SERVICE_RELOAD_STAMP}")" 2>/dev/null || true
    touch "${SERVICE_RELOAD_STAMP}" 2>/dev/null || true
  fi
}

service_patch_watch(){
  while true; do
    patch_service
    sleep 3
  done
}

show_ssr_uris(){
  [[ -f "${SSR_MUDB_FILE}" ]] || return 1
  exists python3 || return 1
  python3 - "${SSR_MUDB_FILE}" "${SSR_API_CONF}" << 'PY'
import base64
import json
import re
import sys

mudb_path, api_conf_path = sys.argv[1:3]
with open(mudb_path, "r", encoding="utf-8") as f:
    rows = json.load(f)

ip = ""
try:
    with open(api_conf_path, "r", encoding="utf-8") as f:
        m = re.search(r"SERVER_PUB_ADDR\s*=\s*['\"]([^'\"]*)['\"]", f.read())
        if m:
            ip = m.group(1).strip()
except FileNotFoundError:
    pass

if not ip or ip in ("0.0.0.0", "127.0.0.1"):
    import urllib.request
    for url in ("https://api.ipify.org", "https://ifconfig.me/ip"):
        try:
            with urllib.request.urlopen(url, timeout=4) as r:
                val = r.read().decode().strip()
                if val:
                    ip = val
                    break
        except Exception:
            pass

def b64(s: str) -> str:
    return base64.urlsafe_b64encode(s.encode("utf-8")).decode("ascii").rstrip("=")

remark_b64 = b64("SSR")
for row in rows:
    if row.get("enable", 1) == 0:
        continue
    port = row["port"]
    protocol = str(row.get("protocol", "origin")).replace("_compatible", "")
    method = row.get("method", "aes-256-cfb")
    obfs = str(row.get("obfs", "plain")).replace("_compatible", "")
    pwd_b64 = b64(str(row.get("passwd", "")))
    payload = f"{ip}:{port}:{protocol}:{method}:{obfs}:{pwd_b64}/?remarks={remark_b64}"
    print(f"ssr://{b64(payload)}")
PY
}

show_status(){
  echo "=== ShadowsocksR (ssrmu) 状态 ==="
  if [[ -x "${SSR_PY2_LINK}" ]] && python_is_py2 "${SSR_PY2_LINK}"; then
    echo "Python2 运行时 : $("${SSR_PY2_LINK}" --version 2>&1) (${SSR_PY2_LINK})"
  elif py2="$(find_python2 2>/dev/null)"; then
    echo "Python2 运行时 : $("${py2}" --version 2>&1) (${py2}，尚未建立专用软链)"
  else
    echo "Python2 运行时 : 未安装"
  fi
  if [[ -f "${INIT_FILE}" ]]; then
    if pgrep -f '/usr/local/shadowsocksr/server\.py|shadowsocksr?/server\.py|mudb\.json' >/dev/null 2>&1; then
      echo "SSR 服务状态   : 运行中"
    else
      echo "SSR 服务状态   : 已安装（未运行）"
    fi
  else
    echo "SSR 服务状态   : 未安装"
  fi
  if [[ -f /usr/local/shadowsocksr/mudb.json ]]; then
    echo "用户数据文件   : /usr/local/shadowsocksr/mudb.json"
  fi
}

uninstall_ssr(){
  require_root
  echo -e "\n即将卸载 ShadowsocksR (ssrmu) 并清理："
  echo "  - ${INIT_FILE} 与 /usr/local/shadowsocksr"
  echo "  - ${PATCHED_SCRIPT} / ${ORIGINAL_SCRIPT}"
  echo "  - /etc/systemd/system/ssr-iptables-restore.service"
  echo "  - 专用 Python2 运行时 (${SSR_PY2_LINK}, ${PY2_PREFIX})"
  echo "（proxyctl、Hysteria2 与 AnyTLS 会保留）"
  if [[ "${SSR_UNINSTALL_YES:-0}" != "1" ]]; then
    read -r -p "确认卸载请输入 YES: " confirm
    [[ "${confirm}" == "YES" ]] || { echo "已取消。"; return 0; }
  fi
  if [[ -x "${INIT_FILE}" ]]; then
    "${INIT_FILE}" stop >/dev/null 2>&1 || true
  fi
  pkill -f 'shadowsocksr?/server\.py' >/dev/null 2>&1 || true
  if exists systemctl; then
    systemctl disable --now ssrmu.service >/dev/null 2>&1 || true
    systemctl disable --now ssr-iptables-restore.service >/dev/null 2>&1 || true
    rm -f "${SSR_SYSTEMD_UNIT}" /etc/systemd/system/ssr-iptables-restore.service
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  rm -f "${INIT_FILE}" "${PATCHED_SCRIPT}" "${ORIGINAL_SCRIPT}" "${SSR_PY2_LINK}" "${SERVICE_RELOAD_STAMP}" /etc/ld.so.conf.d/python2.7-local.conf
  rm -rf /usr/local/shadowsocksr "${PY2_PREFIX}"
  ldconfig >/dev/null 2>&1 || true
  info "ShadowsocksR 及隔离 Python2 环境已卸载干净。"
}

show_help(){
  cat <<EOF
ssrmu-modern.sh v${SCRIPT_VERSION} - ShadowsocksR (Toyo ssrmu.sh) 现代 Linux 兼容启动器

用法:
  ssr                 准备兼容环境并启动经典 ssrmu 交互菜单
  ssr uri             输出所有已启用 SSR 节点链接
  ssr status          查看 SSR 与 Python2 运行状态
  ssr check           仅检查/准备兼容环境，不打开交互菜单
  ssr uninstall       卸载 SSR 及隔离 Python2（保留 proxyctl / hy2 / anytls）
  ssr --help          显示帮助信息

环境变量:
  SSR_ORIGINAL_URL       自定义原版 ssrmu.sh 下载地址
  SSR_INSECURE_DOWNLOAD  设为 1 时允许跳过 TLS 证书校验（默认 0）
  PY2_PREFIX             Python 2.7 源码编译安装路径（默认 /opt/python2.7）
EOF
}

_SSR_PY2_SHIM_DIR=""
_SSR_STATE_DIR=""
_SSR_WATCHER_PID=""

cleanup_runtime(){
  if [[ -n "${_SSR_WATCHER_PID:-}" ]]; then
    kill "${_SSR_WATCHER_PID}" >/dev/null 2>&1 || true
    _SSR_WATCHER_PID=""
  fi
  if [[ -n "${_SSR_PY2_SHIM_DIR:-}" && -d "${_SSR_PY2_SHIM_DIR}" ]]; then
    rm -rf "${_SSR_PY2_SHIM_DIR}"
  fi
  if [[ -n "${_SSR_STATE_DIR:-}" && -d "${_SSR_STATE_DIR}" ]]; then
    rm -rf "${_SSR_STATE_DIR}"
  fi
  _SSR_PY2_SHIM_DIR=""
  _SSR_STATE_DIR=""
}

main(){
  case "${1:-}" in
    -h|--help|help)
      show_help
      exit 0
      ;;
    status)
      show_status
      exit 0
      ;;
    uri|links)
      show_ssr_uris
      exit $?
      ;;
    firewall)
      require_root
      sync_ssr_firewall
      exit 0
      ;;
    restore-firewall)
      require_root
      restore_ssr_firewall
      exit 0
      ;;
    sync-service)
      require_root
      patch_service
      exit 0
      ;;
    uninstall)
      uninstall_ssr
      exit 0
      ;;
    check)
      require_root
      load_os
      info "ssrmu-modern v${SCRIPT_VERSION} 环境检查模式 (OS: ${OS_ID})"
      install_base_deps
      ensure_python2
      ensure_cron
      install_iptables_restore_unit
      [[ -s "${ORIGINAL_SCRIPT}" ]] && patch_original
      patch_service
      show_status
      exit 0
      ;;
  esac

  require_root
  load_os
  info "ssrmu-modern 兼容启动器 v${SCRIPT_VERSION} (OS: ${OS_ID} ${OS_LIKE})"
  warn "注意：ShadowsocksR 为停止维护的遗留协议，抗主动探测能力较弱，建议新部署优先使用 Hysteria2 或 AnyTLS。"
  install_base_deps
  ensure_python2
  ensure_cron
  install_iptables_restore_unit
  download_original
  patch_original
  patch_service

  local py2_shim_dir state_dir exit_sentinel cancel_sentinel
  py2_shim_dir="$(mktemp -d)"
  state_dir="$(mktemp -d)"
  _SSR_PY2_SHIM_DIR="${py2_shim_dir}"
  _SSR_STATE_DIR="${state_dir}"
  exit_sentinel="${state_dir}/exit"
  cancel_sentinel="${state_dir}/cancel"
  ln -sfn "${SSR_PY2_LINK}" "${py2_shim_dir}/python"

  service_patch_watch &
  _SSR_WATCHER_PID=$!
  trap cleanup_runtime EXIT INT TERM HUP

  rc=0
  if [[ $# -gt 0 ]]; then
    set +e
    PATH="${py2_shim_dir}:${PATH}" bash "${PATCHED_SCRIPT}" "$@"
    rc=$?
    set -e
  else
    while true; do
      rm -f "${exit_sentinel}" "${cancel_sentinel}"
      set +e
      PATH="${py2_shim_dir}:${PATH}" \
        SSR_EXIT_SENTINEL="${exit_sentinel}" \
        SSR_CANCEL_SENTINEL="${cancel_sentinel}" \
        bash "${PATCHED_SCRIPT}"
      rc=$?
      set -e
      if [[ -e "${exit_sentinel}" ]]; then
        rc=0
        break
      fi
      if [[ ! -e "${cancel_sentinel}" ]]; then
        echo
        read -r -p "按回车键返回 SSR 菜单..." _ || break
      fi
    done
  fi

  patch_service
  cleanup_runtime
  trap - EXIT INT TERM HUP
  exit "${rc}"
}

main "$@"

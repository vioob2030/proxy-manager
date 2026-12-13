#!/usr/bin/env bash
set -Eeuo pipefail
umask 0022

APP_DIR="/opt/proxy-manager"
HY2_BIN="/usr/local/bin/hy2"
ANYTLS_BIN_CMD="/usr/local/bin/anytls"
SSR_BIN="/usr/local/bin/ssr"
PROXYCTL_VERSION="1.6.0"
TUNING_SYSCTL_FILE="/etc/sysctl.d/99-proxy-manager-tuning.conf"
HY2_BBR_SYSCTL_FILE="/etc/sysctl.d/99-hy2-bbr.conf"
LIMITS_CONF_FILE="/etc/security/limits.d/99-proxy-manager.conf"

GREEN='\033[32m'
YELLOW='\033[33m'
RED='\033[31m'
CYAN='\033[36m'
BOLD='\033[1m'
RESET='\033[0m'

info(){ echo -e "${GREEN}[INFO]${RESET} $*"; }
warn(){ echo -e "${YELLOW}[WARN]${RESET} $*"; }
err(){ echo -e "${RED}[ERROR]${RESET} $*" >&2; }

hy2_port_from_config(){
  local port=""
  if [[ -f /etc/hysteria/config.yaml ]]; then
    port="$(sed -n 's/^listen:[[:space:]]*.*:\([0-9][0-9]*\).*/\1/p' /etc/hysteria/config.yaml | head -n 1 || true)"
  fi
  echo "${port:-443}"
}

hy2_status_brief(){
  if [[ ! -x /usr/local/bin/hysteria ]]; then
    echo -e "${YELLOW}未安装${RESET}"
    return
  fi
  local port
  port="$(hy2_port_from_config)"
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet hysteria-server.service 2>/dev/null; then
    echo -e "${GREEN}运行中${RESET} (UDP ${port})"
  else
    echo -e "${RED}已安装 / 未运行${RESET}"
  fi
}

anytls_status_brief(){
  if [[ ! -x /usr/local/bin/anytls-server ]]; then
    echo -e "${YELLOW}未安装${RESET}"
    return
  fi
  local port=""
  if [[ -f /etc/anytls/config.env ]]; then
    port="$(grep -E '^LISTEN_PORT=' /etc/anytls/config.env | head -n 1 | cut -d= -f2 | tr -d '"' || true)"
  fi
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet anytls-server.service 2>/dev/null; then
    echo -e "${GREEN}运行中${RESET} (TCP ${port:-?})"
  else
    echo -e "${RED}已安装 / 未运行${RESET}"
  fi
}

ssr_status_brief(){
  if [[ ! -f /etc/init.d/ssrmu && ! -d /usr/local/shadowsocksr ]]; then
    echo -e "${YELLOW}未安装${RESET}"
    return
  fi
  if pgrep -f '/usr/local/shadowsocksr/server\.py|shadowsocksr?/server\.py|mudb\.json' >/dev/null 2>&1; then
    echo -e "${GREEN}运行中${RESET}"
  else
    echo -e "${RED}已安装 / 未运行${RESET}"
  fi
}

show_overview(){
  echo -e "\n${BOLD}${CYAN}=== 三协议状态总览 (proxy-manager v${PROXYCTL_VERSION}) ===${RESET}"
  echo -e "  Hysteria2 : $(hy2_status_brief)"
  echo -e "  AnyTLS    : $(anytls_status_brief)"
  echo -e "  SSR       : $(ssr_status_brief)"
  local cc qdisc
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '未知')"
  qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo '未知')"
  echo -e "  拥塞控制  : ${cc} / ${qdisc}"
  echo -e "  安装目录  : ${APP_DIR}"
  echo
  if [[ -x "${ANYTLS_BIN_CMD}" ]]; then
    "${ANYTLS_BIN_CMD}" status || true
    echo
  fi
  if [[ -x "${SSR_BIN}" ]]; then
    "${SSR_BIN}" status || true
    echo
  fi
  if [[ -x /usr/local/bin/hysteria && -x "${HY2_BIN}" ]]; then
    "${HY2_BIN}" status || true
  fi
}

print_uri_highlight(){
  local uri="$1"
  if [[ -t 1 ]]; then
    echo -e "${GREEN}${uri}${RESET}"
  else
    echo "${uri}"
  fi
}

show_all_nodes(){
  echo -e "\n${BOLD}${CYAN}=== 所有协议节点链接 ===${RESET}"

  echo -e "\n${BOLD}[Hysteria2]${RESET}"
  if [[ -x /usr/local/bin/hysteria && -x "${HY2_BIN}" ]]; then
    local hy2_uris
    hy2_uris="$("${HY2_BIN}" uri 2>/dev/null || true)"
    if [[ -n "${hy2_uris}" ]]; then
      while IFS= read -r uri; do
        [[ -n "${uri}" ]] && print_uri_highlight "${uri}"
      done <<< "${hy2_uris}"
    else
      warn "已安装，暂无可用节点。"
    fi
  else
    warn "未安装"
  fi

  echo -e "\n${BOLD}[AnyTLS]${RESET}"
  if [[ -f /etc/anytls/config.env && -x "${ANYTLS_BIN_CMD}" ]]; then
    local anytls_uri
    anytls_uri="$("${ANYTLS_BIN_CMD}" uri 2>/dev/null || true)"
    if [[ -n "${anytls_uri}" ]]; then
      print_uri_highlight "${anytls_uri}"
    else
      warn "读取 AnyTLS 节点链接失败。"
    fi
  else
    warn "未安装"
  fi

  echo -e "\n${BOLD}[SSR]${RESET}"
  if [[ -f /usr/local/shadowsocksr/mudb.json && -x "${SSR_BIN}" ]]; then
    local ssr_uris
    ssr_uris="$("${SSR_BIN}" uri 2>/dev/null || true)"
    if [[ -n "${ssr_uris}" ]]; then
      while IFS= read -r uri; do
        [[ -n "${uri}" ]] && print_uri_highlight "${uri}"
      done <<< "${ssr_uris}"
    else
      warn "已安装，暂无可用节点。"
    fi
  else
    warn "未安装"
  fi
}

coexistence_doctor(){
  echo -e "\n${BOLD}${CYAN}=== 多协议共存健康检查 ===${RESET}"
  local issues=0

  # 1. Global python isolation
  if [[ -L /usr/local/bin/python ]]; then
    local py_target
    py_target="$(readlink -f /usr/local/bin/python 2>/dev/null || true)"
    if [[ "${py_target}" == *python2* ]]; then
      warn "检测到旧版残留：/usr/local/bin/python 指向 Python 2 (${py_target})，建议移除以免影响系统 Python3 工具。"
      issues=$((issues + 1))
    else
      info "全局 /usr/local/bin/python 未被 Python 2 覆盖。"
    fi
  else
    info "全局 /usr/local/bin/python 隔离正常。"
  fi

  # 2. SSR vs Hysteria2 UDP port conflict
  local hy2_port anytls_port=""
  hy2_port="$(hy2_port_from_config)"
  if [[ -f /etc/anytls/config.env ]]; then
    anytls_port="$(grep -E '^LISTEN_PORT=' /etc/anytls/config.env | head -n 1 | cut -d= -f2 | tr -d '"\r' || true)"
  fi

  if [[ -f /usr/local/shadowsocksr/mudb.json ]]; then
    if grep -Eq "\"port\"[[:space:]]*:[[:space:]]*${hy2_port}([^0-9]|$)" /usr/local/shadowsocksr/mudb.json; then
      err "端口冲突：SSR 用户配置中使用了 ${hy2_port} 端口，会与 Hysteria2 (${hy2_port}/udp) 冲突！"
      issues=$((issues + 1))
    else
      info "SSR 用户端口未占用 ${hy2_port}，与 Hysteria2 无冲突。"
    fi
  else
    info "未检测到 SSR mudb.json，无端口冲突。"
  fi

  # 3. AnyTLS TCP port vs SSR TCP port conflict
  if [[ -n "${anytls_port}" && -f /usr/local/shadowsocksr/mudb.json ]]; then
    if grep -Eq "\"port\"[[:space:]]*:[[:space:]]*${anytls_port}([^0-9]|$)" /usr/local/shadowsocksr/mudb.json; then
      err "端口冲突：AnyTLS (${anytls_port}/tcp) 与 SSR 用户端口冲突！"
      issues=$((issues + 1))
    else
      info "AnyTLS (${anytls_port}/tcp) 与 SSR 端口无冲突（且 TCP 与 Hysteria2 UDP ${hy2_port} 天然不冲突）。"
    fi
  fi

  # 4. Live listening socket conflict check
  if command -v ss >/dev/null 2>&1; then
    if [[ -x /usr/local/bin/hysteria ]]; then
      local udp_owner
      udp_owner="$(ss -H -lunp "sport = :${hy2_port}" 2>/dev/null || true)"
      if [[ -n "${udp_owner}" && "${udp_owner}" != *hysteria* && "${udp_owner}" == *"users:(("* ]]; then
        err "端口占用冲突：UDP ${hy2_port} 已被非 hysteria 进程占用: ${udp_owner}"
        issues=$((issues + 1))
      fi
    fi
    if [[ -n "${anytls_port}" && -x /usr/local/bin/anytls-server ]]; then
      local tcp_owner
      tcp_owner="$(ss -H -ltnp "sport = :${anytls_port}" 2>/dev/null || true)"
      if [[ -n "${tcp_owner}" && "${tcp_owner}" != *anytls-server* && "${tcp_owner}" == *"users:(("* ]]; then
        err "端口占用冲突：TCP ${anytls_port} 已被非 anytls-server 进程占用: ${tcp_owner}"
        issues=$((issues + 1))
      fi
    fi
  fi

  # 5. iptables-restore coexistence unit & ARM64 SSR jq check
  if [[ -f /etc/systemd/system/ssr-iptables-restore.service ]]; then
    if grep -q 'hysteria/config.yaml' /etc/systemd/system/ssr-iptables-restore.service || grep -q "dport ${hy2_port}" /etc/systemd/system/ssr-iptables-restore.service; then
      info "ssr-iptables-restore.service 已包含 Hysteria2/AnyTLS 共存保护。"
    else
      warn "ssr-iptables-restore.service 为旧版，建议运行 'ssr check' 更新共存保护规则。"
      issues=$((issues + 1))
    fi
  fi
  if [[ -e /usr/local/shadowsocksr/jq ]]; then
    if /usr/local/shadowsocksr/jq --version >/dev/null 2>&1; then
      info "SSR jq 解析器可执行。"
    else
      warn "SSR /usr/local/shadowsocksr/jq 无法在当前架构运行，建议运行 'ssr check' 自动修复。"
      issues=$((issues + 1))
    fi
  fi

  # 6. hy2 doctor
  if [[ -x /usr/local/bin/hysteria && -x "${HY2_BIN}" ]]; then
    echo
    "${HY2_BIN}" doctor || issues=$((issues + 1))
  else
    info "Hysteria2 尚未安装，已跳过 hy2 doctor。"
  fi

  echo
  if [[ "${issues}" -eq 0 ]]; then
    info "共存健康检查通过，未发现冲突。"
  else
    warn "共存健康检查发现 ${issues} 项需要注意的问题，请按上方提示处理。"
  fi
}

uninstall_menu(){
  while true; do
    echo -e "\n${BOLD}=== 卸载管理 ===${RESET}"
    echo " 1. 仅卸载 Hysteria2（保留 proxyctl / AnyTLS / SSR）"
    echo " 2. 仅卸载 AnyTLS（保留 proxyctl / Hysteria2 / SSR）"
    echo " 3. 仅卸载 SSR（保留 proxyctl / Hysteria2 / AnyTLS）"
    echo " 4. 卸载全部协议及统一管理脚本"
    echo " 5. 仅删除统一管理脚本（保留已运行协议服务）"
    echo " 0. 返回"
    read -r -p "请选择 [0-5]: " ans || return 0
    case "${ans}" in
      1) "${HY2_BIN}" uninstall || true; pause_prompt "按回车键继续..." ;;
      2) "${ANYTLS_BIN_CMD}" uninstall || true; pause_prompt "按回车键继续..." ;;
      3) "${SSR_BIN}" uninstall || true; pause_prompt "按回车键继续..." ;;
      4)
        read -r -p "确认卸载所有协议并删除统一管理脚本？输入 YES 确认: " confirm || return 0
        if [[ "${confirm}" == "YES" ]]; then
          [[ -x "${SSR_BIN}" ]] && SSR_UNINSTALL_YES=1 "${SSR_BIN}" uninstall || true
          if [[ -x "${ANYTLS_BIN_CMD}" && -f /etc/anytls/config.env ]]; then
            printf 'YES\n' | "${ANYTLS_BIN_CMD}" uninstall || true
          fi
          if [[ -x "${HY2_BIN}" && ( -f /etc/hysteria/config.yaml || -f /etc/hy2-manager/users.db ) ]]; then
            printf 'YES\n' | "${HY2_BIN}" uninstall || true
          fi
          rm -f /usr/local/bin/proxyctl /usr/local/bin/hy2 /usr/local/bin/anytls /usr/local/bin/ssr
          rm -rf "${APP_DIR}" /etc/proxy-manager
          info "全部协议及统一管理脚本已卸载。"
          exit 0
        else
          echo "已取消。"
          pause_prompt "按回车键继续..."
        fi
        ;;
      5)
        read -r -p "确认删除统一管理脚本及快捷命令？输入 YES 确认: " confirm || return 0
        if [[ "${confirm}" == "YES" ]]; then
          rm -f /usr/local/bin/proxyctl /usr/local/bin/hy2 /usr/local/bin/anytls /usr/local/bin/ssr
          rm -rf "${APP_DIR}" /etc/proxy-manager
          info "统一管理脚本已卸载。"
          exit 0
        else
          echo "已取消。"
          pause_prompt "按回车键继续..."
        fi
        ;;
      0) return 0 ;;
      *) warn "无效选项，请输入 0-5。" ;;
    esac
  done
}

pause_prompt(){
  local msg="${1:-按回车键返回总菜单...}"
  echo
  read -r -p "${msg}" _ || return 0
}

bbr_status_brief(){
  local cc qdisc
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '未知')"
  qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo '未知')"
  if [[ "${cc}" == "bbr" && "${qdisc}" == "fq" ]]; then
    echo -e "${GREEN}${cc} / ${qdisc}${RESET}"
  else
    echo -e "${YELLOW}${cc} / ${qdisc}${RESET}"
  fi
}

render_tuning_sysctl(){
  local mode="${1:-full}"
  cat <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  if [[ "${mode}" == "full" ]]; then
    cat <<'EOF'
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.core.somaxconn = 8192
net.core.netdev_max_backlog = 16384
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 16384
EOF
  fi
}

show_network_tuning_params(){
  echo -e "\n${BOLD}${CYAN}=== 当前网络内核参数 ===${RESET}"
  echo "  内核版本     : $(uname -r)"
  echo "  拥塞控制     : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '未知') (可选: $(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo '未知'))"
  echo "  默认队列     : $(sysctl -n net.core.default_qdisc 2>/dev/null || echo '未知')"
  echo "  rmem_max     : $(sysctl -n net.core.rmem_max 2>/dev/null || echo '未知')"
  echo "  wmem_max     : $(sysctl -n net.core.wmem_max 2>/dev/null || echo '未知')"
  echo "  tcp_rmem     : $(sysctl -n net.ipv4.tcp_rmem 2>/dev/null || echo '未知')"
  echo "  tcp_wmem     : $(sysctl -n net.ipv4.tcp_wmem 2>/dev/null || echo '未知')"
  echo "  somaxconn    : $(sysctl -n net.core.somaxconn 2>/dev/null || echo '未知')"
  echo "  tcp_fastopen : $(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo '未知')"
  echo "  调优配置文件 : $([[ -f "${TUNING_SYSCTL_FILE}" ]] && echo "${TUNING_SYSCTL_FILE} (已存在)" || echo "未创建")"
}

apply_bbr_and_tuning(){
  local mode="${1:-full}"
  if [[ ${EUID} -ne 0 ]]; then
    err "请使用 root 权限执行 BBR 与网络调优。"
    return 1
  fi

  modprobe tcp_bbr >/dev/null 2>&1 || true
  local avail
  avail="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
  if [[ "${avail}" != *bbr* ]]; then
    err "当前内核 ($(uname -r)) 暂未提供 tcp_bbr 模块 (可用算法: ${avail:-未知})。"
    warn "现代 Debian 10+ / Ubuntu 18.04+ 官方内核原生内置 BBR；若当前为老旧内核或容器环境，请升级官方内核并重启后再启用。"
    return 1
  fi

  mkdir -p "$(dirname "${TUNING_SYSCTL_FILE}")" "$(dirname "${LIMITS_CONF_FILE}")"
  render_tuning_sysctl "${mode}" > "${TUNING_SYSCTL_FILE}"
  chmod 0644 "${TUNING_SYSCTL_FILE}"

  if [[ "${mode}" == "full" ]]; then
    cat > "${LIMITS_CONF_FILE}" <<'EOF'
* soft nofile 65535
* hard nofile 65535
root soft nofile 65535
root hard nofile 65535
EOF
    chmod 0644 "${LIMITS_CONF_FILE}"
  fi

  local line key val
  while IFS= read -r line; do
    [[ -n "${line}" && "${line}" != \#* ]] || continue
    key="${line%%=*}"
    val="${line#*=}"
    key="${key// /}"
    val="${val# }"
    if ! sysctl -w "${key}=${val}" >/dev/null 2>&1; then
      warn "跳过当前内核/虚拟化环境不支持的参数: ${key}"
    fi
  done < "${TUNING_SYSCTL_FILE}"
  sysctl --system >/dev/null 2>&1 || true

  local cc qdisc
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '未知')"
  qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo '未知')"
  if [[ "${cc}" == "bbr" && "${qdisc}" == "fq" ]]; then
    if [[ "${mode}" == "full" ]]; then
      info "已启用 BBR/fq 并完成代理网络调优（${TUNING_SYSCTL_FILE}）。"
    else
      info "已启用 BBR/fq 拥塞控制（${TUNING_SYSCTL_FILE}）。"
    fi
    show_network_tuning_params
  else
    warn "配置已写入，但当前运行时值为 ${cc} / ${qdisc}，请检查内核或容器限制。"
  fi
}

reset_network_tuning(){
  if [[ ${EUID} -ne 0 ]]; then
    err "请使用 root 权限执行还原操作。"
    return 1
  fi
  rm -f "${TUNING_SYSCTL_FILE}" "${HY2_BBR_SYSCTL_FILE}" "${LIMITS_CONF_FILE}"
  sysctl --system >/dev/null 2>&1 || true
  info "已移除 proxy-manager 网络调优配置并重载系统 sysctl（部分运行时参数将在重启后完全恢复默认）。"
}

bbr_tuning_menu(){
  while true; do
    echo -e "\n${BOLD}${CYAN}=== BBR 与网络调优 ===${RESET}"
    echo -e "  当前拥塞控制 : $(bbr_status_brief)"
    echo -e "  调优配置     : $([[ -f "${TUNING_SYSCTL_FILE}" ]] && echo -e "${GREEN}已应用${RESET}" || echo -e "${YELLOW}未配置${RESET}")"
    echo "-------------------------------------------"
    echo " 1. 一键开启 BBR + 代理网络调优（推荐：QUIC/UDP + TCP 优化）"
    echo " 2. 仅开启 BBR + fq 拥塞控制"
    echo " 3. 查看当前网络内核参数"
    echo " 4. 还原默认（移除调优配置）"
    echo " 0. 返回"
    echo "-------------------------------------------"
    read -r -p "请选择 [0-4]: " ans || return 0
    case "${ans}" in
      1) apply_bbr_and_tuning "full" || true; pause_prompt "按回车键继续..." ;;
      2) apply_bbr_and_tuning "bbr_only" || true; pause_prompt "按回车键继续..." ;;
      3) show_network_tuning_params; pause_prompt "按回车键继续..." ;;
      4) reset_network_tuning || true; pause_prompt "按回车键继续..." ;;
      0) return 0 ;;
      *) warn "无效选项，请输入 0-4。" ;;
    esac
  done
}

interactive_menu(){
  while true; do
    echo -e "\n${BOLD}${CYAN}===========================================${RESET}"
    echo -e "${BOLD}${CYAN}   Hysteria2 + AnyTLS + SSR 统一面板 v${PROXYCTL_VERSION}${RESET}"
    echo -e "${BOLD}${CYAN}===========================================${RESET}"
    echo -e " Hysteria2 : $(hy2_status_brief)"
    echo -e " AnyTLS    : $(anytls_status_brief)"
    echo -e " SSR       : $(ssr_status_brief)"
    echo -e " 拥塞控制  : $(bbr_status_brief)"
    echo "-------------------------------------------"
    echo " 1. 一键查看所有协议节点（便于复制）"
    echo "-------------------------------------------"
    echo " 2. Hysteria2 管理"
    echo " 3. AnyTLS 管理"
    echo " 4. ShadowsocksR 管理"
    echo "-------------------------------------------"
    echo " 5. 健康检查与状态总览"
    echo " 6. 一键开启 BBR 与网络调优"
    echo " 7. 更新统一管理脚本"
    echo " 8. 卸载管理"
    echo " 0. 退出"
    echo "-------------------------------------------"
    read -r -p "请输入选项 [0-8]: " choice || exit 0
    case "${choice}" in
      1) show_all_nodes; pause_prompt ;;
      2) "${HY2_BIN}" || true ;;
      3) "${ANYTLS_BIN_CMD}" || true ;;
      4) "${SSR_BIN}" || true ;;
      5) show_overview; coexistence_doctor; pause_prompt ;;
      6) apply_bbr_and_tuning "full" || true; pause_prompt ;;
      7) "${HY2_BIN}" update-manager || true; pause_prompt ;;
      8) uninstall_menu ;;
      0) exit 0 ;;
      *) warn "无效选项，请输入 0-8。" ;;
    esac
  done
}

show_help(){
  cat <<EOF
proxyctl v${PROXYCTL_VERSION} - Hysteria2 + AnyTLS + ShadowsocksR 统一管理入口

用法:
  proxyctl                   打开三协议统一交互主菜单
  proxyctl nodes             一键查看所有协议节点链接
  proxyctl hy2 [args...]     透传调用 Hysteria2 管理命令（等同 hy2）
  proxyctl anytls [args...]  透传调用 AnyTLS 官方管理命令（等同 anytls）
  proxyctl ssr [args...]     透传调用 SSR 启动器命令（等同 ssr）
  proxyctl status            查看三协议与 BBR 状态总览
  proxyctl doctor            运行多协议共存健康检查
  proxyctl tune              一键开启 BBR 并应用代理网络调优
  proxyctl bbr               打开 BBR 与网络调优菜单
  proxyctl update            更新统一管理脚本并自动校验回滚
  proxyctl --help            显示帮助信息
EOF
}

main(){
  case "${1:-}" in
    "") interactive_menu ;;
    -h|--help|help) show_help ;;
    nodes|uri|links) show_all_nodes ;;
    hy2) shift; exec "${HY2_BIN}" "$@" ;;
    anytls) shift; exec "${ANYTLS_BIN_CMD}" "$@" ;;
    ssr) shift; exec "${SSR_BIN}" "$@" ;;
    status) show_overview ;;
    doctor) coexistence_doctor ;;
    tune) apply_bbr_and_tuning "full" ;;
    bbr) bbr_tuning_menu ;;
    update|update-manager) exec "${HY2_BIN}" update-manager ;;
    *) err "未知子命令: $1"; show_help; exit 1 ;;
  esac
}

main "$@"

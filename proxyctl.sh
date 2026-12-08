#!/usr/bin/env bash
set -Eeuo pipefail

APP_DIR="/opt/proxy-manager"
HY2_BIN="/usr/local/bin/hy2"
ANYTLS_BIN_CMD="/usr/local/bin/anytls"
SSR_BIN="/usr/local/bin/ssr"
PROXYCTL_VERSION="1.6.0"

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
  echo -e "\n${BOLD}=== 卸载管理 ===${RESET}"
  echo " 1. 仅卸载 Hysteria2（保留 proxyctl / AnyTLS / SSR）"
  echo " 2. 仅卸载 AnyTLS（保留 proxyctl / Hysteria2 / SSR）"
  echo " 3. 仅卸载 SSR（保留 proxyctl / Hysteria2 / AnyTLS）"
  echo " 4. 卸载全部协议及统一管理脚本"
  echo " 5. 仅删除统一管理脚本（保留已运行协议服务）"
  echo " 0. 返回"
  read -r -p "请选择 [0-5]: " ans
  case "${ans}" in
    1) "${HY2_BIN}" uninstall ;;
    2) "${ANYTLS_BIN_CMD}" uninstall ;;
    3) "${SSR_BIN}" uninstall ;;
    4)
      read -r -p "确认卸载所有协议并删除统一管理脚本？输入 YES 确认: " confirm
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
      fi
      ;;
    5)
      read -r -p "确认删除统一管理脚本及快捷命令？输入 YES 确认: " confirm
      if [[ "${confirm}" == "YES" ]]; then
        rm -f /usr/local/bin/proxyctl /usr/local/bin/hy2 /usr/local/bin/anytls /usr/local/bin/ssr
        rm -rf "${APP_DIR}" /etc/proxy-manager
        info "统一管理脚本已卸载。"
        exit 0
      else
        echo "已取消。"
      fi
      ;;
    *) ;;
  esac
}

pause_prompt(){
  echo
  read -r -p "按回车键返回总菜单..." _ || true
}

interactive_menu(){
  while true; do
    echo -e "\n${BOLD}${CYAN}===========================================${RESET}"
    echo -e "${BOLD}${CYAN}   Hysteria2 + AnyTLS + SSR 统一面板 v${PROXYCTL_VERSION}${RESET}"
    echo -e "${BOLD}${CYAN}===========================================${RESET}"
    echo -e " Hysteria2 : $(hy2_status_brief)"
    echo -e " AnyTLS    : $(anytls_status_brief)"
    echo -e " SSR       : $(ssr_status_brief)"
    echo "-------------------------------------------"
    echo " 1. Hysteria2 管理（进入 hy2 主菜单）"
    echo " 2. AnyTLS 管理（官方 anytls-go 一键脚本）"
    echo " 3. ShadowsocksR 管理（进入 ssrmu 经典菜单）"
    echo "-------------------------------------------"
    echo " 4. 查看三协议状态总览"
    echo " 5. 多协议共存健康检查"
    echo " 6. 更新统一管理脚本"
    echo " 7. 卸载管理"
    echo " 0. 退出"
    echo "-------------------------------------------"
    read -r -p "请输入选项 [0-7]: " choice || exit 0
    case "${choice}" in
      1) "${HY2_BIN}" || true ;;
      2) "${ANYTLS_BIN_CMD}" || true ;;
      3) "${SSR_BIN}" || true ;;
      4) show_overview; pause_prompt ;;
      5) coexistence_doctor; pause_prompt ;;
      6) "${HY2_BIN}" update-manager || true; pause_prompt ;;
      7) uninstall_menu; pause_prompt ;;
      0) exit 0 ;;
      *) warn "无效选项，请输入 0-7。" ;;
    esac
  done
}

show_help(){
  cat <<EOF
proxyctl v${PROXYCTL_VERSION} - Hysteria2 + AnyTLS + ShadowsocksR 统一管理入口

用法:
  proxyctl                   打开三协议统一交互主菜单
  proxyctl hy2 [args...]     透传调用 Hysteria2 管理命令（等同 hy2）
  proxyctl anytls [args...]  透传调用 AnyTLS 官方管理命令（等同 anytls）
  proxyctl ssr [args...]     透传调用 SSR 启动器命令（等同 ssr）
  proxyctl status            查看三协议与 BBR 状态总览
  proxyctl doctor            运行多协议共存健康检查
  proxyctl update            更新统一管理脚本并自动校验回滚
  proxyctl --help            显示帮助信息
EOF
}

main(){
  case "${1:-}" in
    "") interactive_menu ;;
    -h|--help|help) show_help ;;
    hy2) shift; exec "${HY2_BIN}" "$@" ;;
    anytls) shift; exec "${ANYTLS_BIN_CMD}" "$@" ;;
    ssr) shift; exec "${SSR_BIN}" "$@" ;;
    status) show_overview ;;
    doctor) coexistence_doctor ;;
    update|update-manager) exec "${HY2_BIN}" update-manager ;;
    *) err "未知子命令: $1"; show_help; exit 1 ;;
  esac
}

main "$@"

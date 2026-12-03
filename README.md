# proxy-manager

将 [hy2-manager](https://www.google.com/search?q=https%3A%2F%2Fgithub.com%2Fvioob2030%2Fhy2-manager)（Hysteria2 多用户管理）、[anytls-go](https://github.com/anytls/anytls-go)（官方规格 AnyTLS 一键管理）与 [ssrmu2](https://www.google.com/search?q=https%3A%2F%2Fgithub.com%2Fvioob2030%2Fssrmu2)（经典 Toyo `ssrmu.sh` 现代 Linux 兼容启动器）整理、优化并合并为一套统一管理的单仓库工具集。

- 统一总入口命令：**`proxyctl`**
- 独立快捷命令：**`hy2`**（Hysteria2）、**`anytls`**（官方 AnyTLS）、**`ssr`**（ShadowsocksR）
- 解决同机共存冲突：Python 2 路径隔离、防火墙 `443/udp` 与 AnyTLS TCP 端口保护、三协议端口冲突检查与独立卸载隔离

## 一键安装

推荐使用 Debian / Ubuntu（需 `root` 权限）：

**使用 `curl`（推荐）：**

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/vioob2030/proxy-manager/main/install.sh)
```

**使用 `wget`：**

```bash
bash <(wget -qO- https://raw.githubusercontent.com/vioob2030/proxy-manager/main/install.sh)
```

若系统默认终端不是 `bash`（如最小化 `sh` 环境），可使用两步法：

```bash
wget -O install.sh https://raw.githubusercontent.com/vioob2030/proxy-manager/main/install.sh && sh install.sh
```

常用安装选项（环境变量，同样适用于 `wget` 方式）：

```bash
# 安装工具集并立即初始化 Hysteria2 / AnyTLS
AUTO_INSTALL_HY2=1 bash <(curl -fsSL https://raw.githubusercontent.com/vioob2030/proxy-manager/main/install.sh)
AUTO_INSTALL_ANYTLS=1 bash <(curl -fsSL https://raw.githubusercontent.com/vioob2030/proxy-manager/main/install.sh)

# 静默安装，不自动打开主菜单
NO_MENU=1 bash <(curl -fsSL https://raw.githubusercontent.com/vioob2030/proxy-manager/main/install.sh)
NO_MENU=1 bash <(wget -qO- https://raw.githubusercontent.com/vioob2030/proxy-manager/main/install.sh)

# 指定自定义 GitHub 仓库或分支（无需修改脚本源码）
PROXY_MANAGER_REPO="https://github.com/你的用户名/你的仓库名.git" \
PROXY_MANAGER_BRANCH="main" \
bash <(curl -fsSL https://raw.githubusercontent.com/你的用户名/你的仓库名/main/install.sh)
```

## 常用命令

| 命令 | 说明 |
| --- | --- |
| `proxyctl` | 打开 Hysteria2 + AnyTLS + SSR 统一交互主菜单 |
| `proxyctl status` | 查看三协议运行状态与 BBR 拥塞控制总览 |
| `proxyctl doctor` | 运行多协议共存健康检查（端口冲突、Python 隔离、防火墙与 `hy2 doctor`） |
| `proxyctl update` | 拉取最新脚本，自动做语法校验与只读自检，失败自动回滚 |
| `hy2` | 进入 Hysteria2 多用户管理主菜单（支持 `hy2 doctor` / `hy2 online` 等全部子命令） |
| `anytls` | 进入官方 AnyTLS 管理菜单（支持 `anytls install` / `info` / `edit` / `update` / `logs`） |
| `ssr` | 准备兼容环境并启动经典 `ssrmu.sh` 交互菜单（支持 `ssr status` / `ssr check`） |

## 合并与优化亮点

1. **官方规格 AnyTLS 一键脚本（`anytls-manager.sh`）**
   - 直接从官方 [anytls/anytls-go Releases](https://github.com/anytls/anytls-go/releases) 拉取 `linux_amd64` / `linux_arm64` 预编译二进制，按官方 `cmd/server/main.go` 参数（`-l`、`-p`、可选 `-padding-scheme`）托管为加固型 `systemd` 服务（`anytls-server.service`）。
   - 严格按照官方 [AnyTLS URI 规范](https://github.com/anytls/anytls-go/blob/main/docs/uri_scheme.md) 生成分享链接（RFC 3986 百分号编码密码与 `#fragment`、IPv6 方括号、IP 作为 SNI 时自动省略），并同步输出 **Mihomo (Clash.Meta)** 与 **sing-box 1.12+** 节点配置片段。
   - AnyTLS 监听 TCP（默认 `8443/tcp`，亦可自定义 `443/tcp`），与 Hysteria2（`443/udp`）天然不冲突。
   - 支持全自动非交互安装：`ANYTLS_NONINTERACTIVE=1 ANYTLS_PORT=8443 anytls install`。
2. **Python 2 路径隔离，不污染系统环境（`ssrmu-modern.sh` v0.3.0）**
   - 不再覆盖全局 `/usr/local/bin/python`，改用专用隔离路径 `/usr/local/bin/ssrmu-python2` 仅给 `ssrmu.sh` 和 `/etc/init.d/ssrmu` 使用。
   - 默认开启 TLS 证书校验与 `.tmp` 原子下载替换，降低后台监听开销。
3. **多协议防火墙与端口共存保护**
   - `ssr-iptables-restore.service` 在恢复规则后自动确保 Hysteria2（`443/udp`）与 AnyTLS（对应 TCP 端口）放行规则不被覆盖。
   - `proxyctl doctor` 会自动校验 SSR 与 Hysteria2 / AnyTLS 的端口冲突及 Python 隔离状态。
4. **安全卸载与无缝数据兼容**
   - 统一代码目录为 `/opt/proxy-manager`，但 Hysteria2 数据库与配置仍保留在 `/etc/hy2-manager` 和 `/etc/hysteria`，无缝兼容旧版 `hy2-manager` 数据；`hy2 uninstall` 和 `anytls uninstall` 均互不误删其他协议与 `proxyctl`。

## 仓库文件结构

```text
proxy-manager/
├── install.sh          # 统一一键安装脚本
├── proxyctl.sh         # 三协议总控菜单与共存健康检查（/usr/local/bin/proxyctl）
├── hy2.sh              # Hysteria2 快捷入口（/usr/local/bin/hy2）
├── hy2ctl.py           # Hysteria2 多用户管理核心（v1.5.0）
├── anytls-manager.sh   # 官方 AnyTLS (anytls-go) 一键脚本（v1.0.0，/usr/local/bin/anytls）
├── ssrmu-modern.sh     # SSR 现代 Linux 兼容启动器（v0.3.0，/usr/local/bin/ssr）
├── README.md           # 使用说明
├── .gitignore
└── .gitattributes      # 强制 LF 换行，避免 Windows 提交破坏脚本执行
```

## 上传到 GitHub

在本地解压后直接初始化并推送到你的新仓库即可：

```bash
cd proxy-manager
git init -b main
git add .
git commit -m "feat: unified proxy-manager for Hysteria2, official AnyTLS, and SSR"
git remote add origin https://github.com/vioob2030/proxy-manager.git
git push -u origin main
```

> 如果你的 GitHub 仓库名不是 `proxy-manager`，只需把 `install.sh`、`hy2ctl.py` 和 `README.md` 中的 `proxy-manager` 批量替换，或安装时直接传入 `PROXY_MANAGER_REPO` 环境变量即可。

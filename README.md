# proxy-manager

将 [hy2-manager](https://github.com/vioob2030/hy2-manager)（Hysteria2 多用户管理）、[anytls-go](https://github.com/anytls/anytls-go)（官方规格 AnyTLS 一键管理）与 [ssrmu2](https://github.com/vioob2030/ssrmu2)（经典 Toyo `ssrmu.sh` 现代 Linux 兼容启动器）整理、优化并合并为一套统一管理的单仓库工具集。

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
| `proxyctl nodes` | 一键汇总查看所有已安装协议的节点分享链接 |
| `proxyctl status` | 查看三协议运行状态与 BBR 拥塞控制总览 |
| `proxyctl doctor` | 运行多协议共存健康检查（端口冲突、Python 隔离、防火墙与 `hy2 doctor`） |
| `proxyctl tune` | 一键开启 BBR 并应用 QUIC/UDP + TCP 代理网络调优 |
| `proxyctl bbr` | 打开 BBR 与网络调优子菜单（支持开启、查看参数、还原） |
| `proxyctl update` | 拉取最新脚本，自动做语法校验与只读自检，失败自动回滚 |
| `hy2` | 进入 Hysteria2 精简管理菜单（支持 `hy2 uri` / `hy2 doctor` 等全部子命令） |
| `anytls` | 进入官方 AnyTLS 管理菜单（支持 `anytls install` / `info` / `uri` / `edit` / `update` / `logs`） |
| `ssr` | 准备兼容环境并启动 `ssrmu.sh` 菜单（支持 `ssr uri` / `ssr status` / `ssr check` / `ssr uninstall`） |

## 合并与优化亮点

1. **官方规格 Hysteria2 多用户管理（`hy2ctl.py` v1.6.0）**
   - 官方二进制下载支持 GitHub Release SHA-256 校验与旧内核备份自动轮转保留（默认保留最近 3 份）。
   - 严格按照 [Hysteria2 官方 URI 规范](https://v2.hysteria.network/docs/developers/URI-Scheme/) 输出分享链接（使用纯密码认证不混入用户名并兼容旧 `user:pass` 格式、支持 IPv6 方括号、IP SNI 自动省略、自签证书 `pinSHA256`、`#Hysteria2` 统一节点名、可选 `obfs=salamander` 与 `mport`）。
   - 支持自定义 UDP 端口、UDP 端口跳跃、ACME 自动域名证书、`masquerade: proxy` 反代伪装与 Salamander 混淆；流量监控引入补偿暂存防止异常丢账，全系统统一 UTC 计时，`hysteria-server.service` 启动前自动同步端口与跳跃防火墙规则。
2. **官方规格 AnyTLS 一键脚本（`anytls-manager.sh` v1.1.0）**
   - 直接从官方 [anytls/anytls-go Releases](https://github.com/anytls/anytls-go/releases) 拉取 `linux_amd64` / `linux_arm64` 预编译二进制，内置 GitHub API 限流重定向兜底与官方 SHA-256 校验，更新前自动轮转备份旧内核并在重启/端口监听失败时自动回滚；托管为 `Restart=always` 加固型 `systemd` 服务（`anytls-server.service`，启动前自动同步防火墙放行）。
   - 严格按照官方 [AnyTLS URI 规范](https://github.com/anytls/anytls-go/blob/main/docs/uri_scheme.md) 与 RFC 6066 生成高亮分享链接（`#AnyTLS`，纯 IP SNI 自动省略），支持 IPv4/IPv6 双栈公网探测兜底。
   - 支持 IPv4/IPv6 双栈防火墙放行、改端口自动清理旧规则与非交互安装：`ANYTLS_NONINTERACTIVE=1 ANYTLS_PORT=8443 anytls install`。
3. **Python 2 路径隔离与 ARM64 兼容（`ssrmu-modern.sh` v0.4.0）**
   - 不再覆盖全局 `/usr/local/bin/python`，改用专用隔离路径 `/usr/local/bin/ssrmu-python2` 仅给 `ssrmu.sh` 和服务端使用；自动托管为原生 systemd 服务 `ssrmu.service`（`Restart=always`，启动前自动同步端口防火墙），并桥接 `/etc/init.d/ssrmu` 保持经典菜单启停兼容。
   - 自动绑定系统 `jq` 修复 ARM64 架构兼容性，禁止向 Ubuntu 混加 Debian bullseye 源，源码编译后自动清理构建残留，移除失效二维码输出并为 `ssr://` 链接自动写入 `SSR` 节点备注，支持 `ssr uri` 与 `ssr uninstall`。
4. **多协议防火墙与端口共存保护**
   - `ssr-iptables-restore.service` 动态读取 Hysteria2 实际端口与 AnyTLS 端口，兼容 `iptables`/`ip6tables` 放行规则。
   - `proxyctl doctor` 自动校验三协议真实监听端口冲突、外部占用、Python 2 / `jq` 隔离状态及 `hy2 doctor`。
5. **安全卸载与无缝数据兼容**
   - 统一代码目录为 `/opt/proxy-manager`，持久化自定义仓库源至 `/etc/proxy-manager/source.env`；Hysteria2 数据库与配置保留在 `/etc/hy2-manager` 和 `/etc/hysteria`，`hy2 uninstall`、`anytls uninstall` 与 `ssr uninstall` 均互不误删其他协议与 `proxyctl`。

## 仓库文件结构

```text
proxy-manager/
├── install.sh          # 统一一键安装脚本
├── proxyctl.sh         # 三协议总控菜单与共存健康检查（v1.6.0，/usr/local/bin/proxyctl）
├── hy2.sh              # Hysteria2 快捷入口（/usr/local/bin/hy2）
├── hy2ctl.py           # Hysteria2 多用户管理核心（v1.6.0）
├── anytls-manager.sh   # 官方 AnyTLS (anytls-go) 一键脚本（v1.1.0，/usr/local/bin/anytls）
├── ssrmu-modern.sh     # SSR 现代 Linux 兼容启动器（v0.4.0，/usr/local/bin/ssr）
├── tests/              # 离线单元测试与 Shell 回归测试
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

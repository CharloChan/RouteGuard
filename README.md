# 线路保护（RouteGuard for macOS）

<p align="center">
  <a href="https://github.com/CharloChan/RouteGuard/releases/latest"><img src="https://img.shields.io/github/v/release/CharloChan/RouteGuard?style=flat-square&color=1EDFA9&label=release" alt="Latest Release"></a>
  <a href="https://github.com/CharloChan/RouteGuard/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/CharloChan/RouteGuard/ci.yml?branch=main&style=flat-square&label=CI" alt="CI Status"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-22272E?style=flat-square&logo=apple" alt="macOS 14+ Apple Silicon">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="MIT License"></a>
</p>

[English](#english) · [日常使用](docs/USAGE.md) · [更新日志](CHANGELOG.md) · [安全回报](SECURITY.md)

<p align="center"><img src="docs/images/main.png" width="420" alt="线路保护 v1.0.0 主界面：保护中，固定双跳链路与出口 IP"></p>

面向 Apple Silicon macOS 14+ 与 Mihomo / Clash（TUN 模式，支持 Clash Verge / Clash Party / Clash Nyanpasu / FlClash）的**固定双跳链路与防泄漏常驻保护系统**。
支持自由选择受保护的签名桌面应用（`.app`）与独立原生命令行工具（如 `claude`、`codex` 等，最多 16 项），采用 **UID 物理锁 + 完整保留原 Clash 订阅分流** 架构：普通用户进程内核级禁直出公网（区域网路照常可用），UU远程 / 国内直连 / 自定义分流组 100% 遵循原 Clash 规则；受保护目标（含其服务域名）强制锁定固定双跳（TCP / 固定端口 Hysteria2 → 落地）、独立 IPv4 DoH、官方 Santa 执行拦截、原生 IOKit 休眠唤醒守护、`kqueue` 主核心监控及独立无头 Chrome 自检。

## 工作原理

```mermaid
flowchart LR
  Protected["受保护应用 / 原生 CLI"] --> FixedChain["固定双跳链路（前置 → 落地 + 独立 IPv4 DoH）"]
  FixedChain --> FixedExit["固定公网 IPv4 出口"]
  Everyday["其余日常应用"] --> ClashRules["原 Clash / Mihomo 订阅分流"]
  DirectProbe["普通用户直连公网"] -. "内核级 UID PF 锁拦截" .-> Blocked["PF 阻断"]
  Fault["出口异常 / 核心退出 / 休眠"] --> FailClosed["整机断网 + Santa 锁定拦截（冷却后仅恢复普通联网）"]
```

## 使用前须知

本软件会以 root 身份安装 LaunchDaemon、修改 PF 防火墙并写入 Santa 规则；保护期间一旦判定故障会**整机断网**。请先读完 [docs/USAGE.md](docs/USAGE.md)，并记住紧急恢复入口：

```zsh
./scripts/emergency_recover.command
```

按 [MIT License](LICENSE) 以「现状」提供，不附任何担保。

## 前置条件

打开应用后的「环境准备」清单或运行 `./scripts/install.command --check-only` 会逐项检查：

- Apple Silicon Mac（macOS 14.0 及以上）、管理员帐户与 Xcode 命令行工具（`xcode-select --install`）
- [Clash Verge](https://github.com/clash-verge-rev/clash-verge-rev/releases)（或 Clash Party / Clash Nyanpasu / FlClash）：服务模式 + TUN 已开启
- [Santa](https://github.com/northpolesec/santa/releases)：系统扩展已启用、已授予完全磁盘访问
- Google Chrome（或 Chromium / Brave / Edge，启动自检用）
- 一条固定双跳线路：前置（TCP 型或固定端口 Hysteria2）+ 落地节点

## 安装与分发

- **DMG 独立安装包（推荐）**：从 [GitHub Releases](https://github.com/CharloChan/RouteGuard/releases/latest) 下载或本地构建 `RouteGuard-1.0.0-arm64.dmg`，将 `线路保护.app` 拖入「应用程序」。首次打开若被 macOS 拦截，前往「系统设置 → 隐私与安全性」底部点击「仍要打开」确认一次；进入应用后按「环境准备」指引直接点击「安装后台保护服务」输入管理员密码即可完成部署，无需手动运行终端脚本。
- **从源码安装/升级**：运行 `./scripts/install.command`。自行构建时建议先建立名为「RouteGuard Local Signing」的自签名代码签名证书，否则每次升级后需重新授权「输入监控」（见 USAGE 第 6 节）。

## 目录结构

```text
├── daemon/            # 常驻保护核心后端（事件驱动调度、异步 IPv4 DoH 网关、独立 Chrome CDP 自检）
├── helpers/           # 原生系统组件源码（SleepFence.swift、GuardExecCanary.c）
├── app/               # 原生 SwiftUI macOS 控制端（线路保护.app 源码与单元测试）
├── scripts/           # 统一构建、安装升级、恢复、卸载入口
├── tests/             # 后端与安装脚本自动化单元测试
├── docs/              # 使用说明
└── dist/              # scripts/build.py 生成的本地构建产物（二进制、App、manifest.json）
```

## 常用命令

```zsh
# 1. 一键编译原生组件、构建并签名「线路保护.app」、生成 dist/manifest.json
python3 scripts/build.py

# 2. 编译、安装 App 到 ~/Applications、生成自包含分发镜像 dist/RouteGuard-1.0.0-arm64.dmg，并运行全量单元测试
python3 scripts/build.py --install-app --dmg --test

# 仅运行 Python 单元测试（仓库根目录）
python3 -m unittest

# 3. 检查前置条件后升级已安装的 root 后台（需本机管理员认证，保持暂停、不改配置基准）；--check-only 只检查
./scripts/install.command

# 4. 紧急离线恢复网络（优先读取 configuration.json，释放自有 PF / Santa 规则）
./scripts/emergency_recover.command

# 5. 紧急恢复后重建已安装的服务（保持暂停）
./scripts/restore_services.command

# 6. 完整卸载（仅清除本软件的 LaunchDaemon、PF anchor、自有 Santa 规则与安装目录）
./scripts/uninstall.command
```

## 已知限制

- 预编译安装包当前面向 **Apple Silicon（`arm64`）· macOS 14+**；暂未提供 Intel Mac 预编译包。
- 自签名分发版未经 Apple 商业开发者公证，首次打开时需在「系统设置 → 隐私与安全性」底部手动点击一次「仍要打开」。
- 以 `sudo`（root）身份运行的受保护 CLI 不受普通用户 UID 物理锁约束，请以普通用户身份运行。

## 文档与致谢

- 日常使用说明：[docs/USAGE.md](docs/USAGE.md)
- 更新日志：[CHANGELOG.md](CHANGELOG.md)
- 参与贡献：[CONTRIBUTING.md](CONTRIBUTING.md)
- 安全问题回报：[SECURITY.md](SECURITY.md)

**第三方致谢**：内嵌 [PyYAML](daemon/vendor/PyYAML-LICENSE.txt)（MIT License）；系统执行拦截依赖 [North Pole Security Santa](https://github.com/northpolesec/santa)；代理分流协同支持 Mihomo / Clash 生态。

## English

RouteGuard v1.0.0 keeps chosen macOS apps and command-line tools on one fixed two-hop route (front node → landing node) on top of Clash Verge / Mihomo-family clients in TUN mode, and blocks them if anything would let their traffic leave another way. Everything else keeps following your Clash rules unchanged.

- **Requires:** Apple Silicon Mac running macOS 14+, an administrator account, Xcode Command Line Tools, Clash Verge (or Clash Party / Nyanpasu / FlClash) in service + TUN mode, Santa (system extension + Full Disk Access), Google Chrome (or Chromium/Brave/Edge), and a front node (TCP-based or fixed-port Hysteria2) plus a landing node. Check with `./scripts/install.command --check-only` or the in-app readiness checklist.
- **Install or upgrade:** download `RouteGuard-1.0.0-arm64.dmg` from [GitHub Releases](https://github.com/CharloChan/RouteGuard/releases/latest) (or build locally), drag `线路保护.app` into `/Applications` (on first launch, allow it once in System Settings → Privacy & Security → Open Anyway) and use the in-app privileged backend installer, or install from source with `./scripts/install.command`.
- **Risks:** it installs a root LaunchDaemon, changes PF firewall rules and adds Santa rules; on a fault it cuts the whole Mac off the network. Recover with `./scripts/emergency_recover.command`; remove with `./scripts/uninstall.command`.
- The app UI and [docs/USAGE.md](docs/USAGE.md) are in Chinese. Provided as is under the [MIT License](LICENSE), without warranty. Report vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

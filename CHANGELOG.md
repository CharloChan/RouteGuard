# 更新日志（Changelog）

## v1.0.10（2026-12-30）

Apple Silicon（M 系列）+ Intel（`x86_64`）双架构 Universal 2 通用支持版本（后台修订 REV 64）：

### 全 Mac 架构通用支持（Universal 2）
- **单安装包原生支持 Apple Silicon 与 Intel Mac（macOS 14+）**（[build.py](scripts/build.py)、[ci.yml](.github/workflows/ci.yml)）：
  - `RouteGuard` 主应用、`SleepFence` 守护进程与 `GuardExecCanary` 哨兵全部改为 `arm64 + x86_64` Universal 2 胖二进制（`--dmg` 与 GitHub Release 默认产出 `RouteGuard-1.0.10-universal.dmg`，本地开发构建仍默认本机单架构以保持编译速度，并支持 `--arch {native,universal,arm64,x86_64}` 显式指定）；
  - `run_swift_tests()` 自动按宿主架构选择目标三元组，支持在 Intel Mac 本地直接跑全量测试；
  - CI 同步校验全部 3 个二进制的 `lipo` 双架构切片与两个切片的 `minos 14.0`。
- **修复 Intel 独立显卡 Metal 纹理兼容性**（[LiquidGlassEngine.swift](app/LiquidGlassEngine.swift)）：
  - `ensureTextures()` 根据 `device.hasUnifiedMemory` 动态选用 `.shared`（Apple Silicon / Intel 核显）或 `.managed`（Intel AMD 独显），避免独显机型创建共享模式纹理失败。

## v1.0.9（2026-12-25）

通用虚拟组网私有内网放行升级版本（后台修订 REV 63，零公网与零 DNS 泄漏边界不变）：

### 全主流组网软件兼容
- **将「允许虚拟组网内网（`allowMeshLan`）」扩展覆盖全部 4 个标准私有 IPv4 网段**（[guardlib.py](daemon/guardlib.py) `mesh_lan_rules()`）：
  - 在 `100.64.0.0/10`（Tailscale / Headscale / NetBird / EasyTier）基础上同步支持 `10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`（ZeroTier / WireGuard / OpenVPN / 企业内网 VPN 等），兼容 `utun*` 与 `feth*` 虚拟网卡；
  - 继续排除物理网卡（`! en*`）、死锁全部私有网段 TCP/UDP `53 / 853` DNS 端口、100% 禁止所有公网 IP / Exit Node / IPv6 与故障态放行，全部展开规则直接纳入 `pfctl -sr` SHA-256 完整性校验；
  - 界面文案与命令面板同步去品牌化为 **「允许虚拟组网内网」**，兼容原有开关配置无感升级。

## v1.0.8（2026-12-24）

高负载巡检看门狗误杀修复与 Santa 瞬时抖动加固版本（后台修订 REV 62，12 秒看门狗熔断红线保持不变）：

### 稳定性修复
- **根治高负载下 `monitor-lease-expired` 误杀**（[resident.py](daemon/resident.py)、[guard_service.py](daemon/guard_service.py)、[delegates.py](daemon/delegates.py)）：
  - 在 `check_structure()` 入口、每个已完成的关键子检查后（`network` / `firewall` / `tun` / `app-route` / `chain`）以及 `delegates.py` 的 `lsof` 3 秒超时重试前，分别原地刷新 24 字节 `write_lease()`，并将稳态 `LEASE_INTERVAL` 收紧至 `2.0s`；
  - 正常巡检高负载叠加（如同时运行大量受保护进程与 `lsof` / `pfctl` 抖动）时租约间隔始终保持 `≤ 5s`，彻底消除误杀；后台真正挂死或崩溃时 SleepFence 仍严格在 12 秒内熔断。
- **加固 `santactl` 只读查询瞬时抖动与错误诊断**（[guardlib.py](daemon/guardlib.py)、[launch_gate.py](daemon/launch_gate.py)）：
  - `guardlib.cmd()` 失败异常现在总是附带退出码 `rc=...` 及 `stderr / stdout` 摘要，消除空报错 `santactl failed: `；
  - `LaunchGate` 的只读查询（`available()` / `exported()`）遇单次非零返回时等待 `0.3s` 复检一次，确认连续异常才熔断。

## v1.0.7（2026-12-24）

可选 Tailscale / CGNAT 组网内网精準放行版本（后台修订 REV 61，零公网与零 DNS 泄漏边界不变）：

### 跨网点对点组网支持
- **新增「允许 Tailscale 组网内网（`100.64.0.0/10`）」偏好开关**（默认关闭，保护中可实时切换并热重载 PF）：
  - 在 PF 围栏中紧随 `GUARD_TUN` 之后新增最小权限规则 `GUARD_MESH_DNS` + `GUARD_MESH`：排除物理网卡 `en*`，**死锁 `100.64.0.0/10` 的 TCP/UDP 53 & 853 DNS 端口**，仅放行非物理网卡上 `from 100.64.0.0/10 to 100.64.0.0/10` 的 IPv4 节点间互访（SSH / RDP / SMB 等）；
  - **零绕过保证**：IPv6、Exit Node 公网出口、Subnet Router 非 CGNAT 路由、MagicDNS 以及故障/休眠 `BLOCK` 态仍 100% 保持阻断，确保受保护应用固定出口不产生任何泄漏面。

## v1.0.6（2026-12-23）

全网段通用第三方 VPN DNS 接管检测增强版本（后台修订 REV 60）：

### 通用检测增强
- **扩展系统主 DNS 路由归属检查至所有非环回 IPv4 / IPv6 网段**（[guardlib.py](daemon/guardlib.py) `system_dns_no_third_party_vpn`）：不再限于 `100.64.0.0/10` 网段；无论任何第三方 VPN / 代理软件使用 `10.x`、`172.16.x`、`198.19.x`、`100.64.x`、公网 IP 或 IPv6 ULA，只要将 `resolver #1` 主 DNS 流量引向任何非当前代理 TUN 的 `utun*` 网卡，均在待命与保护期间即时捕获并明确提示。

## v1.0.5（2026-12-23）

第三方 VPN DNS 接管冲突即时检测与可读提示版本（后台修订 REV 59）：

### 诊断与防冲突增强
- **即时捕获第三方 VPN 抢占系统 DNS（如 Tailscale MagicDNS `100.100.100.100`）**：
  - 新增 `system_dns_no_third_party_vpn()` 检测 macOS 全局主解析器（`scutil --dns` `resolver #1`）是否被 Tailscale（`100.100.100.100`）或其他非当前代理 TUN 的第三方 VPN 网卡接管（不影响分域名 `domain:` 局部解析器与正常 Clash DNS）；
  - **待命阶段**即通过 `startBlocked` 提前给出明确中文原因与关闭指引，避免启用后受保护应用因 PF 阻断第三方 `utun` 而静默转圈加载失败；
  - **保护期间**依托 `NetworkWatcher`（`State:/Network/Global/DNS` 事件监听）在 10 ms 级即时捕获外部 VPN 静默开启 DNS 接管，并在「物理网络与 DHCP」检查项直接指出原因。

## v1.0.4（2026-12-23）

唤醒复检可靠性、断网手动暂停体验与稳态出口探测降频优化版本（后台修订 REV 58，零泄漏安全边界完全不变）：

### 唤醒复检与手动暂停修复
- **修复休眠唤醒复检超时失败**：唤醒进入 `_recheck_hold()` 后，加载围栏前先调用 `restart_sidecar()` 仅重启固定链路 sidecar `mihomo`（清掉睡前僵死的 Hysteria2 QUIC/UDP 与半死 TCP 会话，保留业务网关端口与主 Clash overlay），并在两次唤醒出口探测间加入 2 秒可中断退避，平滑吸收 Wi-Fi 刚唤醒时的短抖动。
- **修复主代理核心已退出时无法手动暂停的问题**：仅在用户主动触发 `pause()` 且经系统进程表确认主代理核心确实未运行时，跳过内存 overlay 还原并直接释放 PF 与应用锁回到 `PAUSED`；核心崩溃但用户未主动暂停时仍 100% 维持阻断锁死，核心存活但拒绝还原时仍严格 fail-closed，同时将 `gate.release()` 移至 PF 与配置还原成功之后执行。
- **自检与唤醒复检支持即时「取消并暂停」**：控制线程收到 `pause` 请求时立刻置位中断标志，打断进行中的启动检查、唤醒复检、冻结复核与独立无头 Chrome 等待循环（自动清理临时进程组），界面在自检/唤醒阶段同步开放可点击的 **「取消」** 按钮。

### 稳态扫 IP 优化与故障诊断
- **大幅降低稳态外部出口探测频率并减少偶发冻结**：`GUARDED` 稳态外部出口巡检由每 15 秒双源并发优化为每 **45 秒交替单源探测**（每小时外联从 480 次降至 80 次，降幅 83%，`health.py` TTL 同步扩展至 120s），单次 `curl` 超时由 5 秒放宽至 8 秒；主源超时时立刻自动切换备用源交叉复核，消除单源限流导致的无谓短暂冻结（返回错误 IP 仍 0 ms 立即阻断）。
- **Hysteria2 认证失败（301）明确诊断提示**：sidecar 日志级别设为 `warning`（仅记录错误告警），出口探测持续失败且命中 `status code: 301` / `authentication failed` 时直接给出清晰中文排查提示。

## v1.0.3（2026-12-23）

Liquid Glass 界面升级、功耗/SSD 写放大优化、大体积二进制与 Reality 后量子参数兼容性修复版本（后台修订 REV 57）：

### 协议与兼容性修复
- **支持 VLESS Reality 后量子密钥交换参数 `support-x25519mlkem768`**：在选点与链路构建共用同一套 `reality-opts` 白名单校验，放行布尔值 `support-x25519mlkem768` 并严格拦截非法类型或未支持字段，同时在 `daily_capabilities()` 暴露 `realityOptionKeys`。

### 后台稳定性、功耗与启动优化
- **消除待机 CPU 与 SSD 写放大**：
  - 界面状态脉冲改用原生 `CALayer` 并配合窗口遮挡监测（`WindowOcclusionObserver`），待机/收起后界面 CPU 降至 `0%`；节流 `ORDINARY_LOCKED` 后台轮询，降低空闲后台开销；
  - `SleepFence` 租约续期改为固定 24 字节原位 `os.pwrite` 且仅在围栏阶段写入，消除每日 GB 级 SSD 写放大；
  - 直连泄漏探针改用当前 Python 解释器与纯 Socket 探测，减少子进程与 `xcrun` shim 开销。
- **修复大体积二进制超时与无故误触发**：
  - 对超大 Mach-O 二进制（> 128 MB，如 300+ MB `claude` 副本）自动按体积单文件拆批执行 `santactl fileinfo`（25s 超时、有效规则核验周期 600s）；
  - `codesign --verify` 超时放宽至 30s 并支持超时单次重试（真实签名失败不重试），清单校验预算提升至 120s；
  - `stop_protected_apps` 强制按主进程优先顺序执行，避免 Electron GPU Helper 先于主进程退出导致 macOS CrashReporter `SIGTRAP` 崩溃弹窗。
- **启动提速、高负载 Chrome 自检与升级竞态修复**：
  - 伴随二进制扫描改用 `os.scandir` 并跳过 `.noindex` 及 Chromium/Electron 缓存目录（如 `Cache.noindex`），显著缩短启用前扫描耗时；
  - 独立隔离无头 Chrome 冷启动超时从 15s 放宽至 30s，高负载渲染或编译场景下仍可稳定通过；
  - 修复 `upgrade_resident.py` 中 `launchctl bootout` 后异步卸载未完成即执行 `bootstrap` 的竞态，增加卸载轮询等待、瞬态失败退避重试与未变更 plist 跳过重写。

### 界面体验升级
- **Liquid Glass Metal 渲染引擎与过渡统一**：新增 `LiquidGlassEngine`（折射透镜、Fresnel 边缘高光、弹窗/光扫效果），统一抽屉、弹窗与 Toast 状态机，修复 3D 地球悬停准星与首轮飞机位置对齐。

## v1.0.2（2026-12-06）

高负载稳定性与跨境抖动容错修复版本（不降低任何安全边界）：

### 后台稳定性与性能优化
- **根治高负载 / 高交换内存压力下的 `monitor-lease-expired` 误触发**：
  - 修复主循环 `tick()` 末尾使用过时开始时间戳判断续租导致耗时检查后漏写租约的问题，改为始终以实时连续时钟刷新并在结构检查后即时补续租；
  - 将 `GUARDED` 期间的周期性 Santa 状态检查（`gatecheck`）异步化至后台线程池并设置 25 秒严格超时，主循环不再因 `santactl` 慢响应被阻塞，同时消除 PF / TUN / 应用路由巡检盲区；
  - 消除 `LaunchGate.verify()` 中重复的第二次 `santactl rule --export` 并为导出临时文件做线程隔离，减少 1/3 的 Santa 子进程开销；
  - 扩容后台巡检线程池（4 → 6）并将代理进程 `lsof` 超时重试上限从 `5s + 8s` 收紧至 `3s + 5s`，确保单次结构检查永远低于 `SleepFence` 的 12 秒死锁兜底阈值。
- **优化冻结零泄漏窗口内的出口抖动复核与故障诊断证据**：
  - 纯超时场景在应用已 `SIGSTOP` 冻结、业务隧道已切断后支持最多 2 次有界复核（间隔 2 秒、每次先核对结构完整性），平滑吸收跨境双跳节点 8–12 秒瞬时抖动；出口 IP 不符（`mismatch`）或结构异常仍保持 0 ms 立即阻断清退；
  - 出口探测触发故障时保留最后一轮探测的错误码、阶段与 `204` 旁路诊断证据，便于直接定位节点故障原因。

## v1.0.1（2026-12-05）

稳定性与界面细节修复版本：

### 后台稳定性修复
- **修复 Claude Desktop 伴随组件热更新导致的完整性误报断网**：
  - 跳过用户数据目录中的临时原子交换目录（`aside/`），并在伴随文件于扫描间隙瞬时消失时安全忽略（主 `.app` 与主 CLI 消失仍严格触发故障保护）；
  - 将 `claude-code-fixed/a/claude.app` 类单字母槽位目录泛化至槽位父目录前缀（如 `claude-code-fixed/`），确保槽位轮换持续受固定路由覆盖；
  - 保护期间检测到伴随二进制版本轮换时，仅当全部主程序未变、每个变动伴随二进制均通过 `codesign --verify`、其 `TeamID:SigningID` 已在 Santa 拦截规则内且路径已受当前 Clash 前缀规则覆盖时，原子刷新清单基线，不再误杀断网；未签名、哈希锁定、新 SigningID 或未覆盖路径变更仍严格立即阻断。

### 界面交互修复
- **修复防护自检 25 格矩阵滑动卡顿与文字重影**：将晶格间隙纳入悬停热区并加入整块矩阵粘滞悬停与 140ms 离开防抖，仅对底部状态条显隐布尔态做动画，横向/斜向扫过矩阵丝滑无抽搐。

## v1.0.0（2026-12-04）

首个正式发布版本，提供完整的固定双跳链路保护、原生 SwiftUI 控制端与自包含 `.dmg` 分发安装包。

### 核心保护与后台能力
- **UID 物理锁 + 原分流零干扰**：内核级阻止本机普通用户进程直出公网，受保护桌面应用（含签名及按哈希锁定的自签名 `.app`）与原生 CLI（最多 16 项）及其自动学习的服务域名锁定固定双跳出口（前置/落地支持 `VLESS / Trojan / SS / VMess / SOCKS5 / HTTP` TCP 节点，前置另支持固定单端口 `Hysteria2`，独立 IPv4 DoH，禁 UDP），其余日常应用与局域网沿用原代理规则。
- **多 Mihomo 代理核心对接**：自动探测并支持 Clash Verge、Clash Party / Mihomo Party、Clash Nyanpasu、FlClash，以及自定义控制端路径与密钥。
- **故障零泄漏与休眠唤醒守护**：集成官方 Santa 启动拦截、`SleepFence` 原生 IOKit 休眠唤醒冻结、独立无头 Chrome（含 Chromium / Brave / Edge）WebRTC & DNS 启动自检、可调故障冷却时长与闲置自动退出。

### 原生 macOS 界面与体验
- **统一主窗与菜单栏面板**：3D 地球 / 暗夜平面双视图、3 套高对比深色主题（极夜白瓷 / 曜石黑金 / 深海湛蓝）、手势滑动防误触暂停开关、25 项实时防护自检矩阵、活动与持久历史故障记录、快捷指令面板（`⌘K`）、6 步首次上手引导与脱敏诊断导出。
- **环境准备与故障恢复清晰呈现**：内置 6 项前置条件自检引导、故障阻断 / 冷却 / 应用锁定 / 休眠冻结全阶段精准状态反馈与紧急恢复 / 完整卸载入口。

### 独立分发与系统兼容
- **自包含 `.app` 与 `.dmg` 镜像**：将经 SHA-256 校验的后台模块与原生组件封签打包至应用内，支持在应用内通过 macOS 原生管理员授权弹窗一键安装与更新后台服务，无需依赖源码仓库。
- **跨版本兼容**：统一以 `macOS 14.0` 为部署目标构建（Apple Silicon `arm64`），支持 macOS 14 及以上版本。

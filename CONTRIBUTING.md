# 参与贡献 / Contributing

感谢对 **线路保护（RouteGuard for macOS）** 的关注与贡献！本项目面向安全关键型网络隔离场景，提交改动前请先阅读以下开发约定。

## 开发环境

无需安装完整 Xcode，只需：
- Apple Silicon Mac（macOS 14.0 及以上）
- Xcode Command Line Tools（`xcode-select --install`，提供 `swiftc`、`clang` 与 `/usr/bin/python3`）

## 构建与测试

在仓库根目录执行：

```zsh
# 全量编译、打包自包含 DMG 并运行 Swift + Python 单元测试
python3 scripts/build.py --dmg --test

# 同步安装到本地 ~/Applications 并跑全量测试
python3 scripts/build.py --install-app --test

# 仅运行 Python 单元测试
python3 -m unittest
```

所有 PR 均须通过 GitHub Actions CI 中的全部 Swift（`LiveTests`）与 Python 单元测试，且构建产物保持 `minos 14.0` 部署目标与严格的 `codesign --verify --deep --strict` 校验。

## 关键开发规范

1. **SwiftUI 保持纯 CLT `swiftc` 可编译**：
   - Command Line Tools 附带的 `swiftc` 不包含完整 Xcode 的 SwiftUI Macro 插件（`StateMacro`），因此 `app/` 下所有视图状态**一律使用 `@GuardViewState`**，不要使用 `@State`。
2. **后台协议修订号（`BACKEND_REVISION`）对齐**：
   - `daemon/resident.py` 中的 `BACKEND_REVISION` 必须与 `app/LiveGuard.swift` 中的 `LiveStore.backendRevision` 保持一致（`tests/test_preflight.py` 会强制校验）。
   - 修改 `daemon/` 的对外控制协议或行为时，请同步递增修订号（保持单调递增）。
3. **故障宁可阻断，绝不静默降级（Fail-Closed）**：
   - 任何涉及 `pf` 防火墙、Santa 规则、出口 IP 核验或休眠冻结的逻辑都必须维持零泄漏原则，并附带对应的单元测试覆盖故障路径与恢复路径。
4. **隐私与脱敏底线**：
   - 诊断导出与测试样例中不得包含真实节点地址、代理密码、订阅链接或个人公网 IP；所有新增日志字段需检查 `daemon/redact.py` 是否完整脱敏。

## 安全漏洞回报

涉及流量泄漏、本地提权或断网规则残留等安全问题，请**勿**通过公开 Issue 或 PR 披露，请按 [SECURITY.md](SECURITY.md) 指引私密回报。

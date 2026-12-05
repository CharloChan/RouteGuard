## 变更说明

- 简述本次 PR 解决的问题或新增的能力。

## 变更类型

- [ ] Bug 修复
- [ ] 新功能
- [ ] UI / 交互优化
- [ ] 文档或构建脚本调整

## 测试与验证

- [ ] 已在本地运行 `python3 scripts/build.py --dmg --test` 且全部 Swift 与 Python 测试通过
- [ ] 若修改了守护进程协议或 `daemon/` 行为，已同步评估 `BACKEND_REVISION`（`daemon/resident.py` 与 `app/LiveGuard.swift`）
- [ ] 若修改了 SwiftUI 代码，未引入 `@State` 宏（继续使用 `@GuardViewState` 以保持纯 CLT `swiftc` 可编译）
- [ ] 未提交任何个人节点地址、订阅链接、密钥或真实公网 IP

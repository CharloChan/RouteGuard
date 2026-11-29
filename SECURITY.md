# 安全问题回报 / Security Policy

## 支持的版本

只维护最新修订版（`main` 分支）。旧修订版的问题请先升级后再确认。

## 如何回报

**请勿在公开 issue 中回报漏洞。** 请使用本仓库的 GitHub 私密漏洞回报：仓库页面 → Security → Report a vulnerability。

回报时请附上：

- macOS、Clash Verge / Mihomo、Santa 的版本
- 重现步骤，以及实际与预期的行为
- App「活动」页「导出诊断…」生成的脱敏报告（如相关）

请不要附上节点地址、密码、订阅链接等凭证。

## 范围

以下属于安全问题：

- 受保护目标的流量在保护期间未经固定链路发出（IP、DNS、WebRTC、IPv6 等任何途径）
- 普通用户能借后台进程或其控制通道取得 root 权限，或修改保护状态
- 紧急恢复或卸载后仍残留本软件的 PF / Santa 规则，导致无法联网

使用说明中已注明的限制（例如以 sudo 运行的 CLI 不受 UID 锁约束）不在此列。

---

**English.** Please do not report vulnerabilities in public issues. Use GitHub private vulnerability reporting (Security → Report a vulnerability) and include your macOS, Clash Verge / Mihomo and Santa versions, steps to reproduce, and, if relevant, the redacted report from the app's "导出诊断…" (Export diagnostics). Never include node addresses, passwords or subscription links. In scope: protected traffic leaving outside the fixed chain while protecting, privilege escalation through the daemon or its control channel, and rules left behind after recovery or uninstall. Only the latest revision on `main` is supported.

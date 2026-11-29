import SwiftUI
import AppKit

// MARK: - Stage 4 Data Contract (Shared Single Source of Truth with daemon/preflight.py)

enum PreflightActionKind: String, Codable, Equatable, Sendable {
    case openSettings = "open_settings"
    case copyCommand = "copy_command"
    case openURL = "open_url"
    case none = "none"
}

struct PreflightCheckItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let reason: String
    let passed: Bool
    let detail: String?
    let actionKind: PreflightActionKind?
    let actionLabel: String?
    let actionValue: String?
    let secondaryLabel: String?
    let secondaryValue: String?
    let commandPreview: String?
    let showsToggleDiagram: Bool?
    let helpSteps: [String]?

    var effectiveActionKind: PreflightActionKind { actionKind ?? .none }
    var statusText: String {
        if passed { return "已就绪" }
        if let detail, !detail.isEmpty { return detail }
        return "待处理"
    }
}

struct PreflightReport: Codable, Equatable, Sendable {
    let ready: Bool
    let items: [PreflightCheckItem]

    var passedItems: [PreflightCheckItem] { items.filter(\.passed) }
    var missingItems: [PreflightCheckItem] { items.filter { !$0.passed } }
    var primaryMissing: PreflightCheckItem? { missingItems.first }
    var otherMissing: [PreflightCheckItem] {
        guard let first = primaryMissing else { return [] }
        return missingItems.filter { $0.id != first.id }
    }
    var passedCount: Int { passedItems.count }
    var totalCount: Int { items.count }

    /// Left-to-right progress bar order: passed (green) -> primary missing (amber) -> remaining (muted).
    var orderedForProgressBar: [PreflightCheckItem] {
        passedItems + (primaryMissing.map { [$0] } ?? []) + otherMissing
    }

    static func decode(from data: Data) throws -> PreflightReport {
        try JSONDecoder().decode(PreflightReport.self, from: data)
    }

    /// Reference samples for SwiftUI testing & offline visual verification (never used unless injected).
    static let sampleMissingSanta = PreflightReport(
        ready: false,
        items: [
            .init(id: "xcode_clt", title: "Xcode 命令行工具", reason: "用于本地编译与校验底层辅助组件。", passed: true, detail: "已安装", actionKind: .copyCommand, actionLabel: nil, actionValue: "xcode-select --install", secondaryLabel: nil, secondaryValue: nil, commandPreview: nil, showsToggleDiagram: false, helpSteps: nil),
            .init(id: "clash_tun", title: "Clash Verge · TUN 与服务模式", reason: "用于承接日常应用分流，并与固定出口隔离通道协同工作。", passed: true, detail: "运行中", actionKind: nil, actionLabel: nil, actionValue: nil, secondaryLabel: nil, secondaryValue: nil, commandPreview: nil, showsToggleDiagram: false, helpSteps: nil),
            .init(id: "chrome", title: "Google Chrome", reason: "用于启用保护前核验浏览器真实出口 IP，确认无泄露后再放行。", passed: true, detail: "已安装", actionKind: .openURL, actionLabel: nil, actionValue: "https://www.google.com/chrome/", secondaryLabel: nil, secondaryValue: nil, commandPreview: nil, showsToggleDiagram: false, helpSteps: nil),
            .init(id: "santa_fda", title: "Santa 系统扩展与完全磁盘访问", reason: "用于在断网或出口异常时拦截受保护应用启动，不读取你的个人文件。", passed: false, detail: "需在系统设置开启", actionKind: .openSettings, actionLabel: "打开系统设置", actionValue: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles", secondaryLabel: "如何开启", secondaryValue: nil, commandPreview: nil, showsToggleDiagram: true, helpSteps: ["在「隐私与安全性 › 完全磁盘访问权限」中找到 Santa 并开启开关。", "切回线路保护窗口后将自动复检，无需手动刷新。"]),
            .init(id: "daemon", title: "后台保护服务", reason: "用于在底层维护固定出口防火墙规则与休眠唤醒保护。", passed: false, detail: "等待前置权限", actionKind: .copyCommand, actionLabel: "一键复制安装指令", actionValue: "bash scripts/install.command", secondaryLabel: nil, secondaryValue: nil, commandPreview: "bash scripts/install.command", showsToggleDiagram: false, helpSteps: nil),
        ]
    )

    static let sampleMissingChrome = PreflightReport(
        ready: false,
        items: [
            .init(id: "xcode_clt", title: "Xcode 命令行工具", reason: "用于本地编译与校验底层辅助组件。", passed: true, detail: "已安装", actionKind: nil, actionLabel: nil, actionValue: nil, secondaryLabel: nil, secondaryValue: nil, commandPreview: nil, showsToggleDiagram: false, helpSteps: nil),
            .init(id: "clash_tun", title: "Clash Verge · TUN 与服务模式", reason: "用于承接日常应用分流，并与固定出口隔离通道协同工作。", passed: true, detail: "运行中", actionKind: nil, actionLabel: nil, actionValue: nil, secondaryLabel: nil, secondaryValue: nil, commandPreview: nil, showsToggleDiagram: false, helpSteps: nil),
            .init(id: "santa_fda", title: "Santa 系统扩展与完全磁盘访问", reason: "用于在断网或出口异常时拦截受保护应用启动，不读取你的个人文件。", passed: true, detail: "已授权", actionKind: nil, actionLabel: nil, actionValue: nil, secondaryLabel: nil, secondaryValue: nil, commandPreview: nil, showsToggleDiagram: false, helpSteps: nil),
            .init(id: "daemon", title: "后台保护服务", reason: "用于在底层维护固定出口防火墙规则与休眠唤醒保护。", passed: true, detail: "已就绪", actionKind: nil, actionLabel: nil, actionValue: nil, secondaryLabel: nil, secondaryValue: nil, commandPreview: nil, showsToggleDiagram: false, helpSteps: nil),
            .init(id: "chrome", title: "Google Chrome", reason: "用于启用保护前核验浏览器真实出口 IP，确认无泄露后再放行。", passed: false, detail: "未检测到应用", actionKind: .openURL, actionLabel: "前往下载 Chrome", actionValue: "https://www.google.com/chrome/", secondaryLabel: "复制 brew 指令", secondaryValue: "brew install --cask google-chrome", commandPreview: nil, showsToggleDiagram: false, helpSteps: nil),
        ]
    )

    static let sampleMissingDaemon = PreflightReport(
        ready: false,
        items: [
            .init(id: "xcode_clt", title: "Xcode 命令行工具", reason: "用于本地编译与校验底层辅助组件。", passed: true, detail: "已安装", actionKind: nil, actionLabel: nil, actionValue: nil, secondaryLabel: nil, secondaryValue: nil, commandPreview: nil, showsToggleDiagram: false, helpSteps: nil),
            .init(id: "chrome", title: "Google Chrome", reason: "用于启用保护前核验浏览器真实出口 IP，确认无泄露后再放行。", passed: true, detail: "已安装", actionKind: nil, actionLabel: nil, actionValue: nil, secondaryLabel: nil, secondaryValue: nil, commandPreview: nil, showsToggleDiagram: false, helpSteps: nil),
            .init(id: "daemon", title: "安装后台保护服务", reason: "用于在底层维护固定出口防火墙规则与休眠唤醒保护；安装后保持待命，不改动原 Clash 配置。", passed: false, detail: "尚未安装", actionKind: .copyCommand, actionLabel: "一键复制安装指令", actionValue: "bash scripts/install.command", secondaryLabel: nil, secondaryValue: nil, commandPreview: "bash scripts/install.command", showsToggleDiagram: false, helpSteps: nil),
            .init(id: "clash_tun", title: "Clash Verge · TUN 与服务模式", reason: "用于承接日常应用分流，并与固定出口隔离通道协同工作。", passed: false, detail: "安装后核验", actionKind: nil, actionLabel: nil, actionValue: nil, secondaryLabel: nil, secondaryValue: nil, commandPreview: nil, showsToggleDiagram: false, helpSteps: nil),
            .init(id: "santa_fda", title: "Santa 系统扩展与完全磁盘访问", reason: "用于在断网或出口异常时拦截受保护应用启动，不读取你的个人文件。", passed: false, detail: "安装后核验", actionKind: .openSettings, actionLabel: "打开系统设置", actionValue: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles", secondaryLabel: nil, secondaryValue: nil, commandPreview: nil, showsToggleDiagram: true, helpSteps: nil),
        ]
    )
}

enum OnboardingStore {
    static let completedKey = "guard.onboarding.firstUseTourCompleted"
    static let totalSteps = FirstUseTourStep.allCases.count
}

// MARK: - AnchorPreference System (Zero Hardcoded Coordinates!)

enum TourSpotlightID: Hashable, Sendable {
    case topStatusBar
    case routeGlobe
    case routesAndApps
    case privacyAndAwake
    case masterSwitch
}

struct TourSpotlightAnchorKey: PreferenceKey {
    static let defaultValue: [TourSpotlightID: Anchor<CGRect>] = [:]
    static func reduce(value: inout [TourSpotlightID: Anchor<CGRect>], nextValue: () -> [TourSpotlightID: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, new in new }
    }
}

extension View {
    func tourSpotlightTarget(_ id: TourSpotlightID) -> some View {
        anchorPreference(key: TourSpotlightAnchorKey.self, value: .bounds) { [id: $0] }
    }
}

// MARK: - Stage 4 View: Pre-Flight Readiness Checklist (环境准备检查单)

struct PreflightReadinessView: View {
    @ObservedObject var live: LiveStore
    let report: PreflightReport
    let mapMode: String
    let homeLocation: String
    let onRecheck: () -> Void
    let onDismissLater: (() -> Void)?

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var appeared = false
    @GuardViewState private var copiedCommandID: String? = nil
    @GuardViewState private var awaitingSettingsID: String? = nil
    @GuardViewState private var expandedHelpID: String? = nil

    var body: some View {
        ZStack(alignment: .top) {
            theme.night.ignoresSafeArea()
            FilmGrainOverlay(opacity: 0.024).ignoresSafeArea()

            VStack(spacing: 0) {
                topGlobeHeader
                    .frame(height: 220)

                readinessCard
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
                    .padding(.top, -4)
                    .opacity(appeared ? 1 : 0)
                    .scaleEffect(appeared ? 1.0 : (motion ? 0.96 : 1.0))
                    .offset(y: appeared ? 0 : (motion ? 12 : 0))
                    .animation(motion ? GuardTokens.smooth : nil, value: appeared)
            }
        }
        .onAppear { appeared = true }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            awaitingSettingsID = nil
            onRecheck()
        }
    }

    @ViewBuilder
    private var topGlobeHeader: some View {
        FlightDeckRadarCanvas(
            mapMode: mapMode,
            phase: "PAUSED",
            isStarting: false,
            entry: live.frontGeo,
            exit: live.exitGeo,
            entryName: GuardGeoEngine.stripLeadingFlagEmoji(live.snapshot?.chain?.first ?? "前置"),
            exitName: GuardGeoEngine.stripLeadingFlagEmoji(live.snapshot?.chain?.last ?? "落地"),
            entryNetwork: live.frontNetwork,
            exitNetwork: live.exitNetwork,
            homeLocation: homeLocation,
            pingTrigger: 0,
            holdReleaseProgress: 0,
            onTapLocal: {}
        )
        .overlay(alignment: .top) {
            ZStack {
                WindowDragStrip().frame(height: 44)
                HStack(spacing: 6) {
                    Color.clear.frame(width: 68, height: 26)
                    Spacer()
                    HStack(spacing: 0) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(report.ready ? theme.accent : Color.orange)
                                .frame(width: 6, height: 6)
                            Text(report.ready ? "准备就绪" : "环境准备")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                        }
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background((report.ready ? theme.accent : Color.orange).opacity(0.14), in: Capsule())

                        Text("\(report.passedCount)/\(report.totalCount) 就绪")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.76))
                            .contentTransition(motion ? .numericText() : .identity)
                            .padding(.horizontal, 9).padding(.vertical, 5)
                    }
                    .padding(2)
                    .background(Color.white.opacity(0.05), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8))
                }
                .padding(.horizontal, 14)
                .padding(.top, 9)
            }
        }
    }

    @ViewBuilder
    private var readinessCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            progressHeader

            if report.ready {
                allReadyBanner
            } else {
                if let focus = report.primaryMissing {
                    focusedMissingCard(focus)
                        .transition(motion ? .opacity.combined(with: .scale(scale: 0.96)) : .opacity)
                }
                if !report.otherMissing.isEmpty {
                    queuedMissingSection
                }
                if !report.passedItems.isEmpty {
                    passedSummarySection
                }
            }

            Spacer(minLength: 2)
            bottomFooter
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            LinearGradient(colors: [theme.passTop, theme.passBottom], startPoint: .top, endPoint: .bottom),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.white.opacity(0.11), lineWidth: 0.9))
        .animation(motion ? GuardTokens.smooth : nil, value: report)
    }

    @ViewBuilder
    private var progressHeader: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(report.ready ? "运行环境已就绪" : "完成以下准备即可启用保护")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white.opacity(0.96))
                Spacer()
                Text("\(report.passedCount) / \(report.totalCount) 已就绪")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.accent)
                    .contentTransition(motion ? .numericText() : .identity)
            }
            HStack(spacing: 4) {
                ForEach(report.orderedForProgressBar) { item in
                    let isFocus = item.id == report.primaryMissing?.id
                    Capsule()
                        .fill(item.passed ? theme.accent : (isFocus ? Color.orange : Color.white.opacity(0.13)))
                        .frame(height: 3.5)
                        .animation(motion ? GuardTokens.snappy : nil, value: item.passed)
                }
            }
        }
    }

    @ViewBuilder
    private var allReadyBanner: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(theme.accent.opacity(0.18)).frame(width: 28, height: 28)
                AnimatedCheckGlyph(drawn: true)
                    .stroke(theme.accent, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    .frame(width: 12, height: 12)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("全部必要条件已通过")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white.opacity(0.96))
                Text("正在进入线路保护主界面…")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.62))
            }
            Spacer()
        }
        .padding(13)
        .background(theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(theme.accent.opacity(0.36), lineWidth: 0.9))
    }

    @ViewBuilder
    private func focusedMissingCard(_ focus: PreflightCheckItem) -> some View {
        let isCopied = copiedCommandID == focus.id
        let isAwaiting = awaitingSettingsID == focus.id
        let helpOpen = expandedHelpID == focus.id

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                ZStack {
                    Circle().fill(Color.orange.opacity(0.16)).frame(width: 24, height: 24)
                    Image(systemName: iconFor(focus.id))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(focus.title)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white.opacity(0.96))
                    HStack(spacing: 6) {
                        if isAwaiting {
                            LiveSignalBarsGlyph(active: true, emergency: false, animating: true)
                                .scaleEffect(0.75)
                                .frame(width: 11, height: 10)
                        }
                        Text(isAwaiting ? "正在等待系统设置开启，切回后自动复检…" : focus.statusText)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(isAwaiting ? theme.accent : Color.orange.opacity(0.92))
                    }
                }
                Spacer()
            }

            Text(focus.reason)
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.74))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)

            if focus.showsToggleDiagram == true {
                MiniSystemToggleDiagram(appLabel: "Santa", pathLabel: "隐私与安全性 › 完全磁盘访问权限")
            }

            if let cmd = focus.commandPreview, !cmd.isEmpty {
                MiniTerminalCommandSlot(command: cmd, copied: isCopied) {
                    copyText(cmd, id: focus.id)
                }
            }

            if helpOpen, let steps = focus.helpSteps, !steps.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { idx, step in
                        Text("\(idx + 1). \(step)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.74))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .transition(motion ? .opacity.combined(with: .move(edge: .top)) : .opacity)
            }

            HStack(spacing: 8) {
                if let label = focus.actionLabel, !label.isEmpty {
                    Button {
                        performPrimaryAction(for: focus)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isCopied ? "checkmark" : primarySymbol(for: focus.effectiveActionKind))
                                .font(.system(size: 11, weight: .semibold))
                                .contentTransition(motion ? .symbolEffect(.replace) : .identity)
                            Text(isCopied ? "已复制指令" : label)
                                .font(.system(size: 12, weight: .semibold))
                        }
                    }
                    .buttonStyle(JewelProminentButtonStyle(fullWidth: true, accentOverride: isCopied ? theme.accent : nil))
                }

                if let secLabel = focus.secondaryLabel, !secLabel.isEmpty {
                    let secCopied = copiedCommandID == "\(focus.id)-sec"
                    Button {
                        if let val = focus.secondaryValue, !val.isEmpty {
                            copyText(val, id: "\(focus.id)-sec")
                        } else if let steps = focus.helpSteps, !steps.isEmpty {
                            GuardHaptics.tap()
                            GuardSoundEngine.tick()
                            withAnimation(motion ? GuardTokens.snappy : nil) {
                                expandedHelpID = helpOpen ? nil : focus.id
                            }
                        }
                    } label: {
                        Text(secCopied ? "✓ 已复制" : secLabel)
                            .foregroundStyle(secCopied ? theme.accent : .white.opacity(0.86))
                    }
                    .buttonStyle(GlassSecondaryButtonStyle())
                }
            }
        }
        .padding(12)
        .background(
            LinearGradient(colors: [Color.orange.opacity(0.08), Color.white.opacity(0.025)], startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.orange.opacity(0.34), lineWidth: 0.9))
    }

    @ViewBuilder
    private var queuedMissingSection: some View {
        VStack(spacing: 5) {
            ForEach(report.otherMissing) { item in
                HStack(spacing: 8) {
                    Circle().fill(Color.white.opacity(0.24)).frame(width: 6, height: 6)
                    Text(item.title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                    Spacer()
                    Text(item.statusText)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.42))
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.white.opacity(0.028), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private var passedSummarySection: some View {
        VStack(spacing: 0) {
            ForEach(Array(report.passedItems.enumerated()), id: \.element.id) { idx, item in
                HStack(spacing: 7) {
                    ZStack {
                        Circle().fill(theme.accent.opacity(0.18)).frame(width: 14, height: 14)
                        AnimatedCheckGlyph(drawn: true)
                            .stroke(theme.accent, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 7, height: 7)
                    }
                    Text(item.title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.68))
                    Spacer()
                    Text("已就绪")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.accent.opacity(0.78))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                if idx < report.passedItems.count - 1 {
                    HairlineDivider().padding(.horizontal, 10)
                }
            }
        }
        .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.white.opacity(0.07), lineWidth: 0.7))
    }

    @ViewBuilder
    private var bottomFooter: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 10))
                .foregroundStyle(theme.accent.opacity(0.85))
            Text("切回窗口时自动复检，全部就绪后自动进入")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.46))
            Spacer()
            if let onDismissLater {
                Button("稍后处理") { onDismissLater() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private func performPrimaryAction(for item: PreflightCheckItem) {
        switch item.effectiveActionKind {
        case .openSettings:
            if let raw = item.actionValue, let url = URL(string: raw) { NSWorkspace.shared.open(url) }
            withAnimation(motion ? GuardTokens.tap : nil) { awaitingSettingsID = item.id }
            GuardHaptics.tap()
            GuardSoundEngine.tick()
        case .openURL:
            if let raw = item.actionValue, let url = URL(string: raw) { NSWorkspace.shared.open(url) }
            GuardHaptics.tap()
            GuardSoundEngine.tick()
        case .copyCommand:
            if let cmd = item.actionValue ?? item.commandPreview, !cmd.isEmpty { copyText(cmd, id: item.id) }
        case .none:
            onRecheck()
        }
    }

    private func copyText(_ text: String, id: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        GuardHaptics.confirm()
        GuardSoundEngine.copyConfirm()
        withAnimation(motion ? GuardTokens.tap : nil) { copiedCommandID = id }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if copiedCommandID == id {
                withAnimation(motion ? GuardTokens.tap : nil) { copiedCommandID = nil }
            }
        }
    }

    private func primarySymbol(for kind: PreflightActionKind) -> String {
        switch kind {
        case .copyCommand: return "doc.on.doc"
        case .openSettings, .openURL: return "arrow.up.forward.square"
        case .none: return "arrow.clockwise"
        }
    }

    private func iconFor(_ id: String) -> String {
        switch id {
        case "santa_fda", "santa_ext": return "lock.shield.fill"
        case "chrome": return "globe"
        case "daemon": return "terminal.fill"
        case "clash_tun": return "network"
        default: return "wrench.and.screwdriver.fill"
        }
    }
}

private struct MiniSystemToggleDiagram: View {
    let appLabel: String
    let pathLabel: String
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @Environment(\.controlActiveState) private var controlActive

    var body: some View {
        let animate = motion && controlActive != .inactive
        TimelineView(.animation(minimumInterval: animate ? 1.2 : 10.0, paused: !animate)) { tl in
            let toggledOn: Bool = animate ? (Int(tl.date.timeIntervalSinceReferenceDate / 1.4) % 2 == 1) : true
            HStack(spacing: 9) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(pathLabel)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.48))
                    HStack(spacing: 5) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 10))
                            .foregroundStyle(theme.accent)
                        Text(appLabel)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                    }
                }
                Spacer()
                TealToggleSwitch(isOn: .constant(toggledOn), disabled: false)
                    .scaleEffect(0.82)
                    .frame(width: 30, height: 18)
                    .allowsHitTesting(false)
                    .animation(motion ? GuardTokens.tactile : nil, value: toggledOn)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75))
        }
    }
}

private struct MiniTerminalCommandSlot: View {
    let command: String
    let copied: Bool
    let onCopy: () -> Void
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @Environment(\.controlActiveState) private var controlActive
    @GuardViewState private var hovered = false

    var body: some View {
        let blink = motion && controlActive != .inactive
        Button(action: onCopy) {
            HStack(spacing: 7) {
                Text("$")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(theme.accent)
                HStack(spacing: 3) {
                    Text(command)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.90))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if blink {
                        TimelineView(.animation(minimumInterval: 0.65, paused: !blink)) { tl in
                            let vis = Int(tl.date.timeIntervalSinceReferenceDate / 0.65) % 2 == 0
                            Rectangle()
                                .fill(theme.accent.opacity(vis ? 0.85 : 0.15))
                                .frame(width: 5, height: 11)
                        }
                    }
                }
                Spacer()
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(copied || hovered ? theme.accent : .white.opacity(0.5))
                    .contentTransition(motion ? .symbolEffect(.replace) : .identity)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.black.opacity(hovered ? 0.48 : 0.38), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(hovered || copied ? theme.accent.opacity(0.42) : Color.white.opacity(0.10), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("点击复制终端安装指令")
    }
}

// MARK: - Stage 5 View: 6-Step Interactive HUD Tour (AnchorPreference + Strict Hit-Test Isolation)

enum FirstUseTourStep: Int, CaseIterable, Equatable, Sendable {
    case routeGlobe = 1
    case routesAndApps = 2
    case topStatusBar = 3
    case privacyAndAwake = 4
    case pauseAndFailClosed = 5
    case armProtection = 6

    var targetID: TourSpotlightID {
        switch self {
        case .routeGlobe, .pauseAndFailClosed: return .routeGlobe
        case .routesAndApps: return .routesAndApps
        case .topStatusBar: return .topStatusBar
        case .privacyAndAwake: return .privacyAndAwake
        case .armProtection: return .masterSwitch
        }
    }

    /// Only steps 1 (3D globe drag/double-click) and 6 (real "检查并启用" button) pass hits through the spotlight cutout.
    var allowsCutoutPassthrough: Bool {
        self == .routeGlobe || self == .armProtection
    }

    /// Card sits below the spotlight for upper targets, and above for lower boarding-pass targets.
    var cardBelowCutout: Bool {
        self == .routeGlobe || self == .topStatusBar || self == .pauseAndFailClosed
    }

    var symbol: String {
        switch self {
        case .routeGlobe: return "globe.americas.fill"
        case .routesAndApps: return "app.badge.checkmark"
        case .topStatusBar: return "checklist.checked"
        case .privacyAndAwake: return "eye.slash.fill"
        case .pauseAndFailClosed: return "shield.lefthalf.filled.badge.checkmark"
        case .armProtection: return "checkmark.shield.fill"
        }
    }

    var title: String {
        switch self {
        case .routeGlobe: return "了解双跳固定线路"
        case .routesAndApps: return "桌面应用、CLI 与双轨分流"
        case .topStatusBar: return "25 项健康自检 · 记录 · ⌘K"
        case .privacyAndAwake: return "隐私遮罩 · 防休眠 · 菜单栏常驻"
        case .pauseAndFailClosed: return "试滑暂停 · 断网与合盖自动阻断"
        case .armProtection: return "准备就绪，开始启用保护"
        }
    }

    var detail: String {
        switch self {
        case .routeGlobe: return "受保护应用的流量先经前置加密中转，再由固定落地出口离开，确保出口 IP 始终一致。"
        case .routesAndApps: return "桌面应用与原生 CLI（如 claude、codex）加入清单后锁定固定出口，其余日常应用保持原 Clash 分流；暂停态可换线路、收藏多套方案并用 ‹ › 快捷切换。"
        case .topStatusBar: return "顶部可随时查看 25 项自检矩阵与运行记录脉冲图；按下 ⌘K 可一键复检、切主题或直达任意功能。"
        case .privacyAndAwake: return "点 👁 一键隐藏出口 IP 防截屏录屏泄露，开「防休眠」避免挂机断链；关闭主窗口后顶部菜单栏仍常驻控制。"
        case .pauseAndFailClosed: return "保护中向右滑动即可安全暂停；若出口波动或合盖睡眠，系统会自动断网阻断、冻结受保护应用并在唤醒或冷却后复检。"
        case .armProtection: return "启用时会先安全退出已选受保护应用，并完成 25 项隔离与出口自检，全部通过后即锁定固定出口。"
        }
    }

    var cutoutCornerRadius: CGFloat {
        switch self {
        case .routeGlobe, .pauseAndFailClosed: return 22
        case .topStatusBar: return 16
        case .routesAndApps: return 16
        case .privacyAndAwake: return 14
        case .armProtection: return 14
        }
    }

    func adjustedCutout(from raw: CGRect, in container: CGSize) -> CGRect {
        switch self {
        case .routeGlobe, .pauseAndFailClosed:
            // Trim top chrome (42pt) and bottom heading readout (20pt) so aperture frames the 3D globe cleanly.
            let top = raw.minY + 42
            let bottom = max(top + 140, raw.maxY - 18)
            return CGRect(x: raw.minX + 10, y: top, width: max(80, raw.width - 20), height: bottom - top)
        case .topStatusBar:
            return raw.insetBy(dx: -4, dy: -4)
        case .routesAndApps:
            return raw.insetBy(dx: -4, dy: -2)
        case .privacyAndAwake:
            return raw.insetBy(dx: -4, dy: -3)
        case .armProtection:
            return raw.insetBy(dx: -3, dy: -3)
        }
    }

    func fallbackRect(in size: CGSize) -> CGRect {
        let w = size.width, h = size.height
        switch self {
        case .routeGlobe, .pauseAndFailClosed: return CGRect(x: 10, y: 42, width: w - 20, height: max(180, h - 332))
        case .topStatusBar: return CGRect(x: max(80, w - 280), y: 7, width: 266, height: 34)
        case .routesAndApps: return CGRect(x: 14, y: max(250, h - 270), width: w - 28, height: 196)
        case .privacyAndAwake: return CGRect(x: 16, y: max(310, h - 186), width: w - 32, height: 108)
        case .armProtection: return CGRect(x: 24, y: max(360, h - 72), width: w - 48, height: 48)
        }
    }
}

/// Animatable even-odd spotlight mask morphing smoothly between anchor-measured bounds.
private struct AnimatableSpotlightShape: Shape {
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var height: CGFloat
    var cornerRadius: CGFloat

    init(rect: CGRect, cornerRadius: CGFloat) {
        self.x = rect.origin.x
        self.y = rect.origin.y
        self.width = rect.size.width
        self.height = rect.size.height
        self.cornerRadius = cornerRadius
    }

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>>> {
        get { .init(.init(x, y), .init(width, .init(height, cornerRadius))) }
        set {
            x = newValue.first.first
            y = newValue.first.second
            width = newValue.second.first
            height = newValue.second.second.first
            cornerRadius = newValue.second.second.second
        }
    }

    func path(in bounds: CGRect) -> Path {
        var path = Path()
        path.addRect(bounds)
        let cutout = CGRect(x: x, y: y, width: max(1, width), height: max(1, height))
        let r = min(cornerRadius, min(cutout.width, cutout.height) * 0.5)
        path.addRoundedRect(in: cutout, cornerSize: CGSize(width: r, height: r))
        return path
    }
}

/// Precision aviation HUD corner-bracket reticle (`┌ ┐ └ ┘`) replacing heavy full-box strokes.
private struct HUDCornerBracketsShape: Shape {
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var height: CGFloat
    var cornerRadius: CGFloat
    var armLength: CGFloat

    init(rect: CGRect, cornerRadius: CGFloat, armLength: CGFloat = 14) {
        self.x = rect.origin.x
        self.y = rect.origin.y
        self.width = rect.size.width
        self.height = rect.size.height
        self.cornerRadius = cornerRadius
        self.armLength = armLength
    }

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>>> {
        get { .init(.init(x, y), .init(width, .init(height, cornerRadius))) }
        set {
            x = newValue.first.first
            y = newValue.first.second
            width = newValue.second.first
            height = newValue.second.second.first
            cornerRadius = newValue.second.second.second
        }
    }

    func path(in _: CGRect) -> Path {
        let r = CGRect(x: x, y: y, width: max(16, width), height: max(16, height))
        let cr = min(cornerRadius, min(r.width, r.height) * 0.45)
        let arm = min(armLength, min(r.width, r.height) * 0.25)
        var p = Path()

        // Top-left bracket
        p.move(to: CGPoint(x: r.minX, y: r.minY + cr + arm))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + cr))
        p.addArc(center: CGPoint(x: r.minX + cr, y: r.minY + cr), radius: cr, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.addLine(to: CGPoint(x: r.minX + cr + arm, y: r.minY))

        // Top-right bracket
        p.move(to: CGPoint(x: r.maxX - cr - arm, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - cr, y: r.minY))
        p.addArc(center: CGPoint(x: r.maxX - cr, y: r.minY + cr), radius: cr, startAngle: .degrees(270), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + cr + arm))

        // Bottom-right bracket
        p.move(to: CGPoint(x: r.maxX, y: r.maxY - cr - arm))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - cr))
        p.addArc(center: CGPoint(x: r.maxX - cr, y: r.maxY - cr), radius: cr, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        p.addLine(to: CGPoint(x: r.maxX - cr - arm, y: r.maxY))

        // Bottom-left bracket
        p.move(to: CGPoint(x: r.minX + cr + arm, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + cr, y: r.maxY))
        p.addArc(center: CGPoint(x: r.minX + cr, y: r.maxY - cr), radius: cr, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY - cr - arm))

        return p
    }
}

/// Seamless TipKit-style briefing card shape with dynamic horizontal pointer caret pointing at the spotlight target.
private struct TourPopoverShape: InsettableShape {
    var cornerRadius: CGFloat = 16
    var caretUp: Bool
    var caretNormX: CGFloat = 0.5
    var insetAmount: CGFloat = 0

    var animatableData: CGFloat {
        get { caretNormX }
        set { caretNormX = newValue }
    }

    func inset(by amount: CGFloat) -> TourPopoverShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: insetAmount, dy: insetAmount)
        let cr = min(cornerRadius, min(r.width, r.height) * 0.5)
        let caretW: CGFloat = 14
        let caretH: CGFloat = 7
        let clampedX = min(r.maxX - cr - caretW, max(r.minX + cr + caretW, r.minX + r.width * caretNormX))

        var p = Path()
        if caretUp {
            let bodyTop = r.minY + caretH
            p.move(to: CGPoint(x: r.minX + cr, y: bodyTop))
            p.addLine(to: CGPoint(x: clampedX - caretW / 2, y: bodyTop))
            p.addLine(to: CGPoint(x: clampedX, y: r.minY))
            p.addLine(to: CGPoint(x: clampedX + caretW / 2, y: bodyTop))
            p.addLine(to: CGPoint(x: r.maxX - cr, y: bodyTop))
            p.addArc(center: CGPoint(x: r.maxX - cr, y: bodyTop + cr), radius: cr, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
            p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - cr))
            p.addArc(center: CGPoint(x: r.maxX - cr, y: r.maxY - cr), radius: cr, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
            p.addLine(to: CGPoint(x: r.minX + cr, y: r.maxY))
            p.addArc(center: CGPoint(x: r.minX + cr, y: r.maxY - cr), radius: cr, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
            p.addLine(to: CGPoint(x: r.minX, y: bodyTop + cr))
            p.addArc(center: CGPoint(x: r.minX + cr, y: bodyTop + cr), radius: cr, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        } else {
            let bodyBottom = r.maxY - caretH
            p.move(to: CGPoint(x: r.minX + cr, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX - cr, y: r.minY))
            p.addArc(center: CGPoint(x: r.maxX - cr, y: r.minY + cr), radius: cr, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
            p.addLine(to: CGPoint(x: r.maxX, y: bodyBottom - cr))
            p.addArc(center: CGPoint(x: r.maxX - cr, y: bodyBottom - cr), radius: cr, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
            p.addLine(to: CGPoint(x: clampedX + caretW / 2, y: bodyBottom))
            p.addLine(to: CGPoint(x: clampedX, y: r.maxY))
            p.addLine(to: CGPoint(x: clampedX - caretW / 2, y: bodyBottom))
            p.addLine(to: CGPoint(x: r.minX + cr, y: bodyBottom))
            p.addArc(center: CGPoint(x: r.minX + cr, y: bodyBottom - cr), radius: cr, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
            p.addLine(to: CGPoint(x: r.minX, y: r.minY + cr))
            p.addArc(center: CGPoint(x: r.minX + cr, y: r.minY + cr), radius: cr, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        }
        p.closeSubpath()
        return p
    }
}

struct FirstUseTourOverlay: View {
    @Binding var step: FirstUseTourStep?
    let anchors: [TourSpotlightID: Anchor<CGRect>]
    var isAlreadyGuarded: Bool = false
    let globeDragged: Bool
    let faultPreviewActive: Bool
    let onRehearsalSlideProgress: (CGFloat) -> Void
    let onToggleFaultPreview: () -> Void
    let onFinish: () -> Void

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @Namespace private var stepDotsNS
    @FocusState private var tourFocused: Bool

    @GuardViewState private var entered = false
    @GuardViewState private var focusPulse = false
    @GuardViewState private var cardSize = CGSize(width: 380, height: 220)
    @GuardViewState private var cardHoverNorm = CGPoint(x: 0.5, y: 0.2)
    @GuardViewState private var cardHovered = false
    // Interactive sandbox states inside the 6 steps
    @GuardViewState private var demoAppSelection: String = "chatgpt" // "chatgpt" | "codex" | "safari"
    @GuardViewState private var miniScanStep: Int = 25
    @GuardViewState private var miniScanning = false
    @GuardViewState private var demoPrivacyOn = false
    @GuardViewState private var demoAwakeOn = true
    @GuardViewState private var rehearsalCompleted = false
    @GuardViewState private var faultFlowStage: Int = 0 // 0=idle, 1=blocked, 2=frozen, 3=recheck

    private func allowsPassthrough(for active: FirstUseTourStep) -> Bool {
        if active == .armProtection && isAlreadyGuarded { return false }
        return active.allowsCutoutPassthrough
    }

    var body: some View {
        if let active = step {
            GeometryReader { proxy in
                let rawRect = anchors[active.targetID].map { proxy[$0] }
                let rect = rawRect.map { active.adjustedCutout(from: $0, in: proxy.size) } ?? active.fallbackRect(in: proxy.size)
                let radius = active.cutoutCornerRadius
                let haloTint: Color = (active == .pauseAndFailClosed && faultPreviewActive) ? theme.danger : theme.accent
                let caretNormX = max(0.14, min(0.86, (rect.midX - 18) / max(1, proxy.size.width - 36)))

                ZStack(alignment: .top) {
                    // 1. Strict Hit-Tested Dimmed Backdrop (NEVER lets stray clicks escape to non-guided controls!)
                    backdropLayer(rect: rect, radius: radius, passthroughCutout: allowsPassthrough(for: active))

                    // 2. Precision Aviation HUD Corner Brackets (`┌ ┐ └ ┘`) + Subtle Outer Glow
                    HUDCornerBracketsShape(rect: rect, cornerRadius: radius, armLength: active == .topStatusBar ? 10 : 16)
                        .stroke(haloTint.opacity(focusPulse ? 1.0 : 0.92), style: StrokeStyle(lineWidth: active == .routeGlobe ? 1.5 : 1.9, lineCap: .round, lineJoin: .round))
                        .shadow(color: haloTint.opacity(focusPulse ? 0.85 : 0.45), radius: focusPulse ? 12 : 7)
                        .scaleEffect(focusPulse && motion ? 1.014 : 1.0, anchor: UnitPoint(x: rect.midX / max(1, proxy.size.width), y: rect.midY / max(1, proxy.size.height)))
                        .allowsHitTesting(false)

                    // Soft hairline outline connecting the brackets
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(haloTint.opacity(0.24), lineWidth: 0.75)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .allowsHitTesting(false)

                    // 3. Persistent Holographic Briefing Card positioned dynamically from real anchor bounds!
                    cardPlacement(for: active, cutout: rect, container: proxy.size, caretNormX: caretNormX)
                }
                .opacity(entered ? 1 : 0)
                .animation(motion ? GuardTokens.smooth : nil, value: active)
                .animation(motion ? GuardTokens.tap : nil, value: faultPreviewActive)
                .animation(motion ? GuardTokens.tactile : nil, value: focusPulse)
                .focusable()
                .focused($tourFocused)
                .focusEffectDisabled()
                .onAppear {
                    resetSandboxStates()
                    tourFocused = true
                    if motion {
                        withAnimation(GuardTokens.smooth) { entered = true }
                    } else {
                        entered = true
                    }
                }
                .onDisappear {
                    entered = false
                    cardHovered = false
                }
                .onChange(of: step) { _, newStep in
                    if newStep == nil {
                        resetSandboxStates()
                        entered = false
                    } else {
                        tourFocused = true
                    }
                }
                .onChange(of: faultPreviewActive) { _, activeFault in
                    if activeFault {
                        runFaultFlowSequence()
                    } else {
                        faultFlowStage = 0
                    }
                }
                .onKeyPress(.rightArrow) { advance(from: active); return .handled }
                .onKeyPress(.return) {
                    if active != .armProtection || isAlreadyGuarded { advance(from: active); return .handled }
                    return .ignored
                }
                .onKeyPress(.leftArrow) { goBack(from: active); return .handled }
                .onKeyPress(.escape) { skip(); return .handled }
            }
        }
    }

    private func resetSandboxStates() {
        demoAppSelection = "chatgpt"
        miniScanStep = 25
        miniScanning = false
        demoPrivacyOn = false
        demoAwakeOn = true
        rehearsalCompleted = false
        faultFlowStage = 0
        cardHovered = false
    }

    @ViewBuilder
    private func backdropLayer(rect: CGRect, radius: CGFloat, passthroughCutout: Bool) -> some View {
        let maskShape = AnimatableSpotlightShape(rect: rect, cornerRadius: radius)
        if passthroughCutout {
            // Only the dimmed area OUTSIDE the cutout captures hits; clicks/drags inside the cutout pass to the REAL control!
            maskShape
                .fill(Color.black.opacity(0.64), style: FillStyle(eoFill: true))
                .contentShape(maskShape, eoFill: true)
                .onTapGesture { triggerFocusPulse() }
        } else {
            // Full underlying protection for sandbox steps: zero accidental taps on any underlying app button!
            ZStack {
                maskShape
                    .fill(Color.black.opacity(0.66), style: FillStyle(eoFill: true))
                Color.clear
            }
            .contentShape(Rectangle())
            .onTapGesture { triggerFocusPulse() }
        }
    }

    /// Anchors card cleanly below top cutouts or directly above bottom cutouts with zero overlap.
    @ViewBuilder
    private func cardPlacement(for active: FirstUseTourStep, cutout: CGRect, container: CGSize, caretNormX: CGFloat) -> some View {
        if active.cardBelowCutout {
            VStack(spacing: 0) {
                Color.clear.frame(height: min(container.height - 230, cutout.maxY + 8)).allowsHitTesting(false)
                tourCard(for: active, caretNormX: caretNormX)
                    .padding(.horizontal, 16)
                Spacer(minLength: 0).allowsHitTesting(false)
            }
        } else {
            VStack(spacing: 0) {
                Spacer(minLength: 0).allowsHitTesting(false)
                tourCard(for: active, caretNormX: caretNormX)
                    .padding(.horizontal, 16)
                Color.clear.frame(height: max(16, container.height - cutout.minY + 8)).allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func tourCard(for active: FirstUseTourStep, caretNormX: CGFloat) -> some View {
        let shape = TourPopoverShape(cornerRadius: 16, caretUp: active.cardBelowCutout, caretNormX: caretNormX)
        let cardAccent: Color = (active == .pauseAndFailClosed && faultPreviewActive) ? theme.danger : theme.accent
        let stepTitle = (active == .armProtection && isAlreadyGuarded) ? "保护运行中，已掌握全部操作" : active.title
        let stepDetail = (active == .armProtection && isAlreadyGuarded)
            ? "当前固定出口保护正在稳定运行；需要调整线路或受保护应用时，向右滑动底部滑条暂停保护即可修改。"
            : active.detail

        VStack(alignment: .leading, spacing: 9) {
            // Top bar: Semantic morphing symbol + rolling step count + clickable 6-dot progress bar + Skip
            HStack(spacing: 7) {
                HStack(spacing: 5) {
                    Image(systemName: active.symbol)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(cardAccent)
                        .contentTransition(motion ? .symbolEffect(.replace) : .identity)
                    Text("快速上手 · \(active.rawValue) / \(OnboardingStore.totalSteps)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(cardAccent)
                        .contentTransition(motion ? .numericText() : .identity)
                }
                Spacer(minLength: 4)
                // Clickable 6-step pill bar with matchedGeometryEffect gliding indicator
                HStack(spacing: 3.5) {
                    ForEach(FirstUseTourStep.allCases, id: \.self) { s in
                        Button {
                            guard s != active else { return }
                            GuardHaptics.tap()
                            GuardSoundEngine.tick()
                            withAnimation(motion ? GuardTokens.smooth : nil) { step = s }
                        } label: {
                            ZStack {
                                Capsule()
                                    .fill(s.rawValue < active.rawValue ? theme.accent : Color.white.opacity(0.22))
                                    .frame(width: s == active ? 15 : 7, height: 4)
                                if s == active {
                                    Capsule()
                                        .fill(Color.white)
                                        .frame(width: 15, height: 4)
                                        .matchedGeometryEffect(id: "activeStepPill", in: stepDotsNS)
                                }
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Spacer(minLength: 4)
                Button("跳过") { skip() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }

            Text(stepTitle)
                .font(.system(size: 13.5, weight: .bold))
                .foregroundStyle(.white.opacity(0.96))

            Text(stepDetail)
                .font(.system(size: 11.2))
                .foregroundStyle(.white.opacity(0.76))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)

            // Bespoke Interactive Try-It-Yourself Sandbox Graphic per Step!
            interactiveSandbox(for: active)

            footerControls(for: active)
        }
        .padding(.horizontal, 14)
        .padding(.top, active.cardBelowCutout ? 19 : 13)
        .padding(.bottom, active.cardBelowCutout ? 13 : 19)
        .background {
            ZStack {
                LinearGradient(
                    colors: [theme.passTop.opacity(0.97), theme.passBottom.opacity(0.985)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [cardAccent.opacity(0.18), theme.foil.opacity(0.55), .clear],
                    center: UnitPoint(x: cardHoverNorm.x, y: cardHoverNorm.y),
                    startRadius: 4,
                    endRadius: max(cardSize.width, 180) * 0.72
                )
                .opacity(cardHovered ? 1 : 0)
                .animation(.easeOut(duration: 0.18), value: cardHovered)
            }
            .clipShape(shape)
            .background(
                GeometryReader { g in
                    Color.clear
                        .onAppear { cardSize = g.size }
                        .onChange(of: g.size) { _, newSize in cardSize = newSize }
                }
            )
            .allowsHitTesting(false)
        }
        .overlay(
            shape
                .strokeBorder(cardAccent.opacity(cardHovered ? 0.56 : 0.38), lineWidth: 1.0)
                .allowsHitTesting(false)
                .animation(.easeOut(duration: 0.18), value: cardHovered)
        )
        .contentShape(shape)
        .onContinuousHover { hp in
            switch hp {
            case .active(let pt):
                cardHovered = true
                cardHoverNorm = CGPoint(
                    x: max(0, min(1, pt.x / max(1, cardSize.width))),
                    y: max(0, min(1, pt.y / max(1, cardSize.height)))
                )
            case .ended:
                cardHovered = false
            }
        }
        .shadow(color: .black.opacity(0.68), radius: 24, y: 10)
        .scaleEffect(entered ? 1.0 : (motion ? 0.95 : 1.0))
    }

    // MARK: - 6 Bespoke Interactive Micro-Sandboxes (Reusing Production GuardDesignSystem Craft)

    @ViewBuilder
    private func interactiveSandbox(for active: FirstUseTourStep) -> some View {
        switch active {
        case .routeGlobe:
            // Live 3-Node Mini Flight Path powered by razor-fine OpticalLaserBeam with 2-leg relay handoff!
            DualHopOpticalRelayStrip()

        case .routesAndApps:
            // Interactive Dual-Lane Switcher reusing FluidChoicePill + CountryFlagBadge + MorphingShieldGlyph + OpticalLaserBeam!
            let isGuardedApp = demoAppSelection != "safari"
            VStack(spacing: 7) {
                FluidChoicePill(
                    selection: $demoAppSelection,
                    options: [
                        ("chatgpt", "ChatGPT"),
                        ("codex", "codex CLI"),
                        ("safari", "Safari")
                    ]
                )
                .frame(maxWidth: .infinity)

                HStack(spacing: 7) {
                    Text(isGuardedApp ? "受保护目标" : "日常应用")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(isGuardedApp ? theme.accent : .white.opacity(0.65))
                    ZStack {
                        if isGuardedApp {
                            OpticalLaserBeam(color: theme.accent, running: motion, speed: 0.95, beamRatio: 0.45, lineHeight: 1.6, railOpacity: 0.30)
                        } else {
                            Canvas { ctx, size in
                                var p = Path()
                                p.move(to: CGPoint(x: 2, y: size.height / 2))
                                p.addLine(to: CGPoint(x: size.width - 2, y: size.height / 2))
                                ctx.stroke(p, with: .color(Color.white.opacity(0.28)), style: StrokeStyle(lineWidth: 1.4, dash: [3.5, 3.5]))
                            }
                        }
                    }
                    .frame(height: 12)
                    HStack(spacing: 4) {
                        if isGuardedApp {
                            MorphingShieldGlyph(guarded: true, emergency: false, size: 13)
                            CountryFlagBadge(iso: "US", width: 14, height: 9.5)
                            Text("固定出口")
                                .font(.system(size: 9.5, weight: .semibold))
                        } else {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 9, weight: .bold))
                            Text("原 Clash 分流")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                    }
                    .foregroundStyle(isGuardedApp ? theme.accent : .white.opacity(0.68))
                }
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background((isGuardedApp ? theme.accent : Color.white).opacity(isGuardedApp ? 0.09 : 0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .padding(8)
            .background(Color.black.opacity(0.26), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.7))

        case .topStatusBar:
            // Interactive Mini 25-Cell Health Matrix reusing LiveSignalBarsGlyph + AnimatedCheckGlyph + ⌘K Keycap!
            HStack(spacing: 9) {
                VStack(alignment: .leading, spacing: 3.5) {
                    let counts = [7, 9, 3, 4, 2]
                    ForEach(0..<counts.count, id: \.self) { row in
                        let offset = counts.prefix(row).reduce(0, +)
                        HStack(spacing: 3) {
                            ForEach(0..<counts[row], id: \.self) { col in
                                let idx = offset + col
                                let isWave = miniScanning && idx == miniScanStep
                                let lit = idx < miniScanStep
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(isWave ? Color.white : (lit ? theme.accent.opacity(0.86) : Color.white.opacity(0.08)))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                                            .strokeBorder(lit ? theme.accent.opacity(0.45) : Color.white.opacity(0.14), lineWidth: 0.5)
                                    )
                                    .shadow(color: isWave ? .white.opacity(0.7) : .clear, radius: 3)
                                    .frame(width: 11, height: 5.8)
                            }
                        }
                    }
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 5) {
                    Button {
                        runMiniMatrixWave()
                    } label: {
                        HStack(spacing: 5) {
                            if miniScanning {
                                LiveSignalBarsGlyph(active: true, emergency: false, animating: true)
                                    .scaleEffect(0.82)
                                    .frame(width: 12, height: 10)
                            } else {
                                AnimatedCheckGlyph(drawn: miniScanStep == 25)
                                    .stroke(theme.accent, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                                    .frame(width: 8.5, height: 8.5)
                            }
                            Text(miniScanning ? "扫描 \(miniScanStep)/25" : "体验体检波")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        }
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 8.5).padding(.vertical, 4.5)
                        .background(theme.accent.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.accent.opacity(0.38), lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 4) {
                        Text("⌘ K")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 6).padding(.vertical, 2.5)
                            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.7))
                        Text("随时唤起指令")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
            }
            .padding(9)
            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.7))

        case .privacyAndAwake:
            // Reuses REAL PrivacyEyeGlyph + SolariFlapCode (3D mechanical flip!) + CockpitAwakeKey!
            HStack(spacing: 8) {
                Button {
                    GuardHaptics.levelChange()
                    GuardSoundEngine.flap()
                    withAnimation(motion ? GuardTokens.tap : nil) { demoPrivacyOn.toggle() }
                } label: {
                    HStack(spacing: 7) {
                        PrivacyEyeGlyph(hidden: demoPrivacyOn)
                            .foregroundStyle(demoPrivacyOn ? theme.accent : .white.opacity(0.85))
                        SolariFlapCode(
                            code: demoPrivacyOn ? "•••.•••.••.••" : "24.249.30.21",
                            fontSize: 10.8,
                            weight: .bold,
                            parallel: true
                        )
                        Spacer(minLength: 0)
                        Text(demoPrivacyOn ? "已遮罩" : "点按遮罩")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(demoPrivacyOn ? theme.accent : .white.opacity(0.42))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8.5, style: .continuous).strokeBorder(demoPrivacyOn ? theme.accent.opacity(0.45) : Color.white.opacity(0.11), lineWidth: 0.8))
                }
                .buttonStyle(CockpitKeyPressStyle())

                CockpitAwakeKey(isOn: demoAwakeOn, isGuarded: true, disabled: false) {
                    withAnimation(motion ? GuardTokens.snappy : nil) { demoAwakeOn.toggle() }
                }
            }

        case .pauseAndFailClosed:
            // Reuses REAL SlideToPause (orange gradient trail + chevron→pause morph + alignment haptic!) live-coupled to 3D Globe arc!
            VStack(spacing: 7) {
                if rehearsalCompleted {
                    Button {
                        GuardHaptics.tap()
                        withAnimation(motion ? GuardTokens.tap : nil) { rehearsalCompleted = false }
                    } label: {
                        HStack(spacing: 6) {
                            AnimatedCheckGlyph(drawn: true)
                                .stroke(theme.accent, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                                .frame(width: 9, height: 9)
                            Text("已掌握安全暂停 · 点击可再次演练")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(theme.accent)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background(theme.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(theme.accent.opacity(0.45), lineWidth: 0.85))
                    }
                    .buttonStyle(.plain)
                    .transition(motion ? .opacity.combined(with: .scale(scale: 0.97)) : .opacity)
                } else {
                    SlideToPause(
                        title: "试着向右滑动 · 观察上方航线回缩",
                        height: 34,
                        onProgress: { p in onRehearsalSlideProgress(p) },
                        pausing: false
                    ) {
                        onRehearsalSlideProgress(0)
                        withAnimation(motion ? GuardTokens.snappy : nil) { rehearsalCompleted = true }
                    }
                    .transition(.opacity)
                }

                ZStack {
                    OpticalLaserBeam(
                        color: faultPreviewActive ? theme.danger : theme.accent,
                        running: motion,
                        speed: faultPreviewActive ? 1.15 : 0.72,
                        beamRatio: 0.36,
                        lineHeight: 1.4,
                        railOpacity: 0.16
                    )
                    .frame(height: 6)
                    .padding(.horizontal, 26)
                    HStack(spacing: 5) {
                        flowPill("1. 断网阻断", tint: theme.danger, active: faultFlowStage >= 1)
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.white.opacity(0.35))
                        flowPill("2. 冻结应用", tint: .orange, active: faultFlowStage >= 2)
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.white.opacity(0.35))
                        flowPill("3. 自动复检", tint: theme.accent, active: faultFlowStage >= 3)
                    }
                }
            }

        case .armProtection:
            // 3-Shield Readiness Mini Strip pointing cleanly toward real bottom control
            HStack(spacing: 6) {
                miniNodeBadge("退出所选应用", symbol: "rectangle.portrait.and.arrow.right", tint: .white.opacity(0.78))
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.white.opacity(0.3))
                miniNodeBadge("25 项自检", symbol: "checkmark.shield", tint: theme.accent)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.white.opacity(0.3))
                miniNodeBadge("锁定固定出口", symbol: "lock.fill", tint: theme.accent)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(theme.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(theme.accent.opacity(0.24), lineWidth: 0.7))
        }
    }

    @ViewBuilder
    private func footerControls(for active: FirstUseTourStep) -> some View {
        if active != .armProtection {
            HStack(spacing: 8) {
                if active == .routeGlobe {
                    HStack(spacing: 4.5) {
                        Image(systemName: globeDragged ? "checkmark.circle.fill" : "hand.draw")
                            .font(.system(size: 10))
                            .contentTransition(motion ? .symbolEffect(.replace) : .identity)
                        Text(globeDragged ? "随时可拖拽 · 双击切平面图" : "试着拖拽上方地球")
                            .font(.system(size: 10, weight: globeDragged ? .semibold : .regular))
                    }
                    .foregroundStyle(globeDragged ? theme.accent : .white.opacity(0.54))
                    .animation(motion ? GuardTokens.tap : nil, value: globeDragged)
                } else {
                    Button("上一步") { goBack(from: active) }
                        .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                }

                if active == .pauseAndFailClosed {
                    Button {
                        onToggleFaultPreview()
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(faultPreviewActive ? theme.danger : Color.orange)
                                .frame(width: 5, height: 5)
                            Text(faultPreviewActive ? "恢复正常态" : "演示断网状态")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(faultPreviewActive ? theme.danger : .white.opacity(0.8))
                        .padding(.horizontal, 8.5).padding(.vertical, 5)
                        .background(
                            (faultPreviewActive ? theme.danger : Color.white).opacity(faultPreviewActive ? 0.14 : 0.06),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Button {
                    advance(from: active)
                } label: {
                    HStack(spacing: 4) {
                        Text("下一步")
                        Image(systemName: "arrow.right").font(.system(size: 10, weight: .bold))
                    }
                }
                .buttonStyle(JewelProminentButtonStyle(compact: true))
            }
            .padding(.top, 2)
        } else if isAlreadyGuarded {
            HStack(spacing: 8) {
                Button("上一步") { goBack(from: active) }
                    .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                Spacer()
                Button {
                    finish()
                } label: {
                    HStack(spacing: 4) {
                        Text("完成引导")
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                    }
                }
                .buttonStyle(JewelProminentButtonStyle(compact: true))
            }
            .padding(.top, 2)
        } else {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.accent)
                Text("直接点按下方「检查并启用」即可完成引导")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.accent)
                Spacer()
                Text("设置可重看")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .padding(.top, 2)
        }
    }

    private func miniNodeBadge(_ text: String, symbol: String, tint: Color) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).foregroundStyle(tint)
            Text(text).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(tint).lineLimit(1)
        }
    }

    private func flowPill(_ text: String, tint: Color, active: Bool) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(active ? tint : tint.opacity(0.75))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4.5)
            .background(theme.passBottom.opacity(0.95), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .background(tint.opacity(active ? 0.22 : 0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(tint.opacity(active ? 0.75 : 0.30), lineWidth: active ? 1.0 : 0.7))
    }

    private func triggerFocusPulse() {
        GuardHaptics.alignment()
        GuardSoundEngine.reject()
        focusPulse = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 240_000_000)
            focusPulse = false
        }
    }

    private func runMiniMatrixWave() {
        guard !miniScanning else { return }
        GuardHaptics.tap()
        GuardSoundEngine.tick()
        miniScanning = true
        miniScanStep = 0
        Task { @MainActor in
            for i in 1...25 {
                try? await Task.sleep(nanoseconds: motion ? 48_000_000 : 10_000_000)
                miniScanStep = i
            }
            miniScanning = false
            GuardHaptics.confirm()
            GuardSoundEngine.copyConfirm()
        }
    }

    private func runFaultFlowSequence() {
        faultFlowStage = 1
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 420_000_000)
            if faultPreviewActive { faultFlowStage = 2 }
            try? await Task.sleep(nanoseconds: 420_000_000)
            if faultPreviewActive { faultFlowStage = 3 }
        }
    }

    private func advance(from active: FirstUseTourStep) {
        GuardHaptics.tap()
        GuardSoundEngine.tick()
        onRehearsalSlideProgress(0)
        if let next = FirstUseTourStep(rawValue: active.rawValue + 1) {
            withAnimation(motion ? GuardTokens.smooth : nil) { step = next }
        } else {
            finish()
        }
    }

    private func goBack(from active: FirstUseTourStep) {
        GuardHaptics.tap()
        GuardSoundEngine.tick()
        onRehearsalSlideProgress(0)
        if let prev = FirstUseTourStep(rawValue: active.rawValue - 1) {
            withAnimation(motion ? GuardTokens.smooth : nil) { step = prev }
        }
    }

    private func skip() {
        GuardHaptics.tap()
        GuardSoundEngine.drawerTick()
        onRehearsalSlideProgress(0)
        finish()
    }

    private func finish() {
        withAnimation(motion ? GuardTokens.snappy : nil) { step = nil }
        onFinish()
    }
}

/// Razor-fine 1.6pt optical laser beam matching ConfigurationBar.topEdgeBeam (zero muddy halo, optional relay window).
private struct OpticalLaserBeam: View {
    let color: Color
    var running: Bool = true
    var speed: Double = 0.85
    var phaseRange: ClosedRange<Double> = 0.0...1.0
    var beamRatio: CGFloat = 0.44
    var lineHeight: CGFloat = 1.6
    var railOpacity: Double = 0.22

    @Environment(\.guardMotion) private var motion
    @Environment(\.controlActiveState) private var controlActive

    var body: some View {
        let active = running && motion && controlActive != .inactive
        ZStack(alignment: .leading) {
            Capsule()
                .fill(color.opacity(railOpacity))
                .frame(height: lineHeight)

            if active {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { tl in
                    let cycle = (tl.date.timeIntervalSinceReferenceDate * speed).truncatingRemainder(dividingBy: 1.0)
                    let span = max(0.01, phaseRange.upperBound - phaseRange.lowerBound)
                    let localP = (cycle - phaseRange.lowerBound) / span
                    GeometryReader { geo in
                        if localP >= 0 && localP <= 1 {
                            let w = max(geo.size.width, 1)
                            let beamW = max(24, w * beamRatio)
                            let offsetX = -beamW + (w + beamW) * CGFloat(localP)
                            LinearGradient(
                                colors: [.clear, color, .white.opacity(0.90), .clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: beamW, height: lineHeight)
                            .shadow(color: color.opacity(0.65), radius: 2.5)
                            .offset(x: offsetX, y: (geo.size.height - lineHeight) * 0.5)
                        }
                    }
                }
                .clipped()
            } else {
                // Crisp static specular highlight when Reduce Motion is enabled or window inactive
                GeometryReader { geo in
                    let w = max(geo.size.width, 1)
                    LinearGradient(
                        colors: [.clear, color.opacity(0.85), .white.opacity(0.70), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: max(22, w * 0.36), height: lineHeight)
                    .offset(x: w * 0.32, y: (geo.size.height - lineHeight) * 0.5)
                }
                .clipped()
            }
        }
        .frame(height: max(lineHeight + 4, 6))
    }
}

/// Step 1 dual-hop fiber strip: continuous photon handoff 本机 -> 前置加密 -> 固定出口 with relay node glow.
private struct DualHopOpticalRelayStrip: View {
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @Environment(\.controlActiveState) private var controlActive

    var body: some View {
        let active = motion && controlActive != .inactive
        TimelineView(.animation(minimumInterval: active ? (1.0 / 30.0) : 2.0, paused: !active)) { tl in
            let cycle = active ? (tl.date.timeIntervalSinceReferenceDate * 0.58).truncatingRemainder(dividingBy: 1.0) : 0.92
            let relayLit = cycle >= 0.42 && cycle <= 0.58
            let exitLit = cycle >= 0.88 || cycle <= 0.08

            HStack(spacing: 6) {
                HStack(spacing: 3.5) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                    Text("本机")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                }

                opticalLeg(cycle: cycle, start: 0.02, end: 0.47, accent: theme.accent)

                HStack(spacing: 3.5) {
                    Image(systemName: "bolt.horizontal.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(relayLit ? theme.accent : .white.opacity(0.90))
                        .shadow(color: relayLit ? theme.accent.opacity(0.85) : .clear, radius: 4)
                    Text("前置加密")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(relayLit ? .white : .white.opacity(0.90))
                        .lineLimit(1)
                }

                opticalLeg(cycle: cycle, start: 0.50, end: 0.95, accent: theme.accent)

                HStack(spacing: 3.5) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .shadow(color: exitLit ? theme.accent.opacity(0.90) : .clear, radius: 5)
                    Text("固定出口")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 7)
            .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.7))
        }
    }

    @ViewBuilder
    private func opticalLeg(cycle: Double, start: Double, end: Double, accent: Color) -> some View {
        let p = (cycle - start) / max(0.01, end - start)
        ZStack(alignment: .leading) {
            Capsule()
                .fill(accent.opacity(0.24))
                .frame(height: 1.6)
            GeometryReader { geo in
                if p >= 0 && p <= 1 {
                    let w = max(geo.size.width, 1)
                    let beamW = max(20, w * 0.52)
                    let offsetX = -beamW + (w + beamW) * CGFloat(p)
                    LinearGradient(
                        colors: [.clear, accent, .white.opacity(0.92), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: beamW, height: 1.6)
                    .shadow(color: accent.opacity(0.7), radius: 2.5)
                    .offset(x: offsetX, y: (geo.size.height - 1.6) * 0.5)
                }
            }
            .clipped()
        }
        .frame(height: 6)
    }
}

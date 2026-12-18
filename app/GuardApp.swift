import SwiftUI
import AppKit

final class GuardAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--menubar-only") {
            DispatchQueue.main.async {
                for window in NSApp.windows where window.title == "线路保护" {
                    window.close()
                }
            }
        }
    }
}

@main struct RouteGuardApp: App {
    @NSApplicationDelegateAdaptor(GuardAppDelegate.self) private var appDelegate
    @StateObject private var live = LiveStore()
    @AppStorage("guard.theme") private var themeID = "airbus"
    @AppStorage("guard.menuBarCountry") private var menuBarCountry = true

    private var theme: FlightDeckTheme { FlightDeckTheme(rawValue: themeID) ?? .airbus }

    private var menuBarCountryTag: String? {
        guard menuBarCountry, live.phase == "GUARDED" else { return nil }
        return live.exitGeo?.iso
    }

    var body: some Scene {
        Window("线路保护", id: "main") {
            UnifiedGuardView(live: live).preferredColorScheme(.dark)
        }
        .defaultSize(width: GuardTokens.podWidth, height: GuardTokens.podHeight)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .commands { GuardCommands(live: live) }

        MenuBarExtra {
            GuardStatusMenu(live: live)
                .environment(\.flightDeckTheme, theme)
                .environment(\.colorScheme, .dark)
                .preferredColorScheme(.dark)
        } label: {
            // The label only changes with the state; never animate it (continuous updates to a menu bar
            // label make AppKit re-layout the status item in a loop: 80 % CPU and runaway memory).
            if let iso = menuBarCountryTag {
                HStack(spacing: 3) {
                    Image(systemName: live.symbol)
                    Text(iso).font(.system(size: 11, weight: .semibold, design: .monospaced))
                }
            } else {
                Image(systemName: live.symbol)
            }
        }
        .menuBarExtraStyle(.window)
    }
}

struct GuardCommands: Commands {
    @ObservedObject var live: LiveStore
    @AppStorage("guard.privacy") private var privacyMode = false
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appTermination) {
            Button("退出线路保护") {
                if live.phase == "GUARDED" {
                    let alert = NSAlert()
                    alert.messageText = "线路保护正在运行中"
                    alert.informativeText = "退出界面后后台保护仍会继续运行，但闲置自动退出监控会暂停。确定要退出吗？"
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: "继续运行")
                    alert.addButton(withTitle: "仍要退出")
                    if alert.runModal() == .alertSecondButtonReturn {
                        NSApp.terminate(nil)
                    }
                } else {
                    NSApp.terminate(nil)
                }
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        CommandGroup(replacing: .appSettings) {
            Button("设置…") { openMain(); live.drawerRequest = .settings }
                .keyboardShortcut(",", modifiers: .command)
        }
        CommandMenu("前往") {
            ForEach(Array(GuardSection.allCases.enumerated()), id: \.element) { index, page in
                Button(page.rawValue) { openMain(); live.navigateToSection(page) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            }
            Divider()
            Button("快捷指令面板…") {
                openMain()
                NotificationCenter.default.post(name: .guardCommandPalette, object: nil)
            }
            .keyboardShortcut("k", modifiers: .command)
            Button("搜索节点") {
                openMain()
                live.navigateToSection(.routes)
                live.searchRequest += 1
            }
            .keyboardShortcut("f")
            .disabled(!live.configurable || live.phase != "PAUSED" || live.candidateActive)
            Button("刷新") { live.refreshCurrent() }.keyboardShortcut("r").disabled(live.showsBusy || live.candidateActive)
        }
        CommandMenu("保护") {
            Button("检查并启用…") { openMain(); live.requestArm() }.disabled(!live.canArm)
            Button(live.phase == "GUARDED" ? "暂停保护…" : "暂停保护") {
                if live.phase == "GUARDED" {
                    openMain()
                    live.drawerRequest = .confirmPause
                } else {
                    live.perform("pause")
                }
            }
            .disabled(!live.canPause)
            Divider()
            Button("立即复检") { live.perform("recheck") }.disabled(live.phase != "GUARDED" || live.showsBusy)
            Button(privacyMode ? "关闭隐私模糊遮罩" : "开启隐私模糊遮罩") {
                privacyMode.toggle()
            }
            .keyboardShortcut("p", modifiers: [.option, .command])
        }
    }
    func openMain() { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
}

/// NotchNook × Little Snitch Mini × One Switch × Dato Tactile Menu Bar Popover (344pt).
struct GuardStatusMenu: View {
    @ObservedObject var live: LiveStore
    @AppStorage("guard.privacy") private var privacyMode = false
    @AppStorage("guard.reduceMotion") private var quiet = false
    @Environment(\.accessibilityReduceMotion) private var systemQuiet
    @Environment(\.openWindow) private var openWindow
    @Environment(\.flightDeckTheme) private var theme
    @GuardViewState private var ctaHovered = false
    @GuardViewState private var recheckSpin = false
    @GuardViewState private var popoverVisible = false
    @GuardViewState private var confirmQuit = false

    private var motion: Bool { !quiet && !systemQuiet }
    private var isGuarded: Bool { live.phase == "GUARDED" }
    private var isStarting: Bool { live.operation == "arm" || ["CHECKING", "BROWSER_CHECKING", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING"].contains(live.phase) }
    private var isLocked: Bool { live.phase == "ORDINARY_LOCKED" }
    private var isSleep: Bool { live.phase == "SLEEP_HOLD" }
    private var emergency: Bool { !live.connected || ["BLOCKED", "COOLDOWN", "ERROR", "UNAVAILABLE", "WAITING_FOR_CORE", "WAITING_FOR_NETWORK", "RESTORING"].contains(live.phase) }
    private var hasPendingReview: Bool { live.candidateState == "ready" }
    private var isProbingCandidate: Bool { live.candidateState == "checking" }
    private var hasUnsavedDraft: Bool { live.phase == "PAUSED" && live.dirty && !hasPendingReview && !isProbingCandidate }
    private var hasPendingConfig: Bool { hasPendingReview || isProbingCandidate || hasUnsavedDraft }

    private var frontNode: ConfigNode? {
        live.node(live.initializedDraft ? live.draft.frontID : (live.snapshot?.frontNodeID ?? ""))
    }
    private var landingNode: ConfigNode? {
        live.node(live.initializedDraft ? live.draft.landingID : (live.snapshot?.landingNodeID ?? ""))
    }
    private var frontDisplayName: String { frontNode?.name ?? live.snapshot?.chain?.first ?? "未设前置" }
    private var landingDisplayName: String { landingNode?.name ?? live.snapshot?.chain?.last ?? "未设落地" }
    private var entryGeo: GeoCountryInfo? {
        live.initializedDraft && live.draft.frontID != live.snapshot?.frontNodeID ? nil : live.frontGeo
    }
    private var exitGeo: GeoCountryInfo? {
        live.initializedDraft && live.draft.landingID != live.snapshot?.landingNodeID ? nil : live.exitGeo
    }

    private var canCyclePresets: Bool {
        live.presets.count > 1 && live.phase == "PAUSED" && !live.editingLocked && live.catalog != nil
    }

    private var auroraColor: Color {
        if emergency { return theme.danger }
        if isLocked || hasPendingConfig { return Color.orange }
        if isSleep { return Color(red: 0.48, green: 0.78, blue: 1.0) }
        if isGuarded || isStarting { return theme.accent }
        return Color(red: 0.45, green: 0.68, blue: 0.98)
    }

    private var statusTitle: String {
        if !live.connected { return "未连接" }
        if hasPendingReview { return "待确认配置" }
        if isProbingCandidate { return "核验出口中" }
        if hasUnsavedDraft { return "配置未保存" }
        return live.compactStatusTitle
    }

    var body: some View {
        ZStack(alignment: .top) {
            backdropLayer

            VStack(alignment: .leading, spacing: 11) {
                // Opened many times a day: content is simply there, no entrance replay.
                headerBar
                routeCard
                controlTilesRow

                if live.phase == "COOLDOWN", let remaining = live.snapshot?.cooldownRemaining {
                    cooldownBanner(remaining: remaining)
                } else if live.connected && (live.isFaultOrRecoveryPhase || isSleep) {
                    statusDetailBanner
                }

                primaryActionRow

                HairlineDivider()

                footerBar
            }
            .padding(14)
        }
        .floatingTipLayer()
        .environment(\.guardMotion, motion)
        .environment(\.guardWindowVisible, popoverVisible)
        .frame(width: 344)
        .onAppear { popoverVisible = true }
        .onDisappear { popoverVisible = false; confirmQuit = false }
    }

    @ViewBuilder
    private var backdropLayer: some View {
        theme.night
        LiquidAtmosphereBackdrop(
            accent: auroraColor,
            secondary: theme.atmosphere,
            active: isGuarded || emergency || hasPendingConfig,
            alert: emergency
        )
        RadialGradient(
            colors: [auroraColor.opacity(isGuarded || emergency || hasPendingConfig ? 0.22 : 0.12), .clear],
            center: UnitPoint(x: 0.5, y: 0.0),
            startRadius: 4,
            endRadius: 220
        )
        .allowsHitTesting(false)

        Canvas { ctx, size in
            let step: CGFloat = 18
            let dotCol = Color.white.opacity(0.045)
            for y in stride(from: 10.0, to: min(size.height * 0.42, 130.0), by: step) {
                for x in stride(from: 10.0, to: size.width, by: step) {
                    ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.2, height: 1.2)), with: .color(dotCol))
                }
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                if isGuarded || isStarting || isProbingCandidate {
                    LiveSignalBarsGlyph(active: true, emergency: emergency, tint: isProbingCandidate ? .orange : nil, animating: popoverVisible && (isGuarded || isStarting || isProbingCandidate))
                } else {
                    Circle()
                        .fill(auroraColor)
                        .frame(width: 6.5, height: 6.5)
                        .shadow(color: auroraColor.opacity(0.85), radius: 4)
                }
                Text(statusTitle)
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.95))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .liquidGlass(in: Capsule(), tier: .clear, tint: emergency ? theme.danger : nil)

            Spacer()

            if isGuarded {
                Button {
                    openHealthDrawer()
                } label: {
                    HStack(spacing: 4) {
                        MorphingShieldGlyph(guarded: true, emergency: live.failedChecksCount > 0, size: 12, pulsing: popoverVisible)
                        LiquidRollingNumber(
                            text: "\(live.passedChecksCount)/\(live.totalChecksCount) 通过",
                            font: .system(size: 10, weight: .semibold),
                            color: live.failedChecksCount > 0 ? theme.danger : theme.accent
                        )
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .liquidGlass(in: Capsule(), tier: .control, tint: live.failedChecksCount > 0 ? theme.danger : nil, interactive: true)
                }
                .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: .white, glowIntensity: 0.16, wobbleScale: 0.88))
                .help("点击在主窗口查看检查结果")
            } else if hasPendingReview {
                Button {
                    openReviewDrawer()
                } label: {
                    Text("出口检查完成 →")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .liquidGlass(in: Capsule(), tier: .control, tint: .orange, interactive: true)
                }
                .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: .orange, glowIntensity: 0.16, wobbleScale: 0.88))
            } else if isLocked {
                HStack(spacing: 4) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text("启动已拦截")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(Color.orange.opacity(0.12), in: Capsule())
            } else if !live.connected {
                Text("后台离线")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(theme.danger.opacity(0.90))
            }
        }
    }

    @ViewBuilder
    private var routeCard: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        SpotlightCell(tint: .white, active: false) {
            VStack(spacing: 0) {
                // Dual-Hop Route Header (HKG ── 11,663 KM ── LAX)
                HStack(alignment: .center, spacing: 4) {
                    Button { openRouteDrawer() } label: {
                        let sameCountryHop = entryGeo != nil && entryGeo?.iso == exitGeo?.iso
                        let frontCode = GuardGeoEngine.smartHopHeadline(iso: entryGeo?.iso, displayName: frontDisplayName, sameCountry: sameCountryHop)
                        VStack(alignment: .leading, spacing: 3) {
                            SolariFlapCode(code: frontCode, fontSize: frontCode.count >= 4 ? 17 : 20)
                            HStack(spacing: 4) {
                                if let entryGeo { CountryFlagBadge(iso: entryGeo.iso, width: 13, height: 9) }
                                Text(GuardGeoEngine.stripLeadingFlagEmoji(frontDisplayName))
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.60))
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(AirportCardButtonStyle())

                    VStack(spacing: 3) {
                        MiniFlightArcBanner(active: isGuarded, emergency: emergency)
                        if canCyclePresets {
                            HStack(spacing: 12) {
                                Button {
                                    GuardHaptics.levelChange()
                                    GuardSoundEngine.flap()
                                    cyclePreset(-1)
                                } label: {
                                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.60))
                                        .frame(width: 20, height: 20)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("上一收藏方案")
                                .help("切换上一收藏方案")
                                Button {
                                    GuardHaptics.levelChange()
                                    GuardSoundEngine.flap()
                                    cyclePreset(1)
                                } label: {
                                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.60))
                                        .frame(width: 20, height: 20)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("下一收藏方案")
                                .help("切换下一收藏方案")
                            }
                        }
                    }

                    Button { openRouteDrawer() } label: {
                        let sameCountryHop = entryGeo != nil && entryGeo?.iso == exitGeo?.iso
                        let exitCode = GuardGeoEngine.smartHopHeadline(iso: exitGeo?.iso, displayName: landingDisplayName, sameCountry: sameCountryHop)
                        VStack(alignment: .trailing, spacing: 3) {
                            SolariFlapCode(code: exitCode, fontSize: exitCode.count >= 4 ? 17 : 20)
                            HStack(spacing: 4) {
                                if let exitGeo { CountryFlagBadge(iso: exitGeo.iso, width: 13, height: 9) }
                                Text(GuardGeoEngine.stripLeadingFlagEmoji(landingDisplayName))
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.60))
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(AirportCardButtonStyle())
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 9)

                HairlineDivider().padding(.horizontal, 12)

                // Exit IP + Destination Solar Time
                HStack(alignment: .top, spacing: 8) {
                    FlightDeckIPRow(
                        ip: live.snapshot?.expectedIP,
                        privacyMode: $privacyMode,
                        onCopy: { live.copyExitIP() }
                    )
                    Spacer(minLength: 4)
                    TimelineView(.periodic(from: .now, by: 30)) { tl in
                        let duration = live.protectedDurationText(at: tl.date)
                        VStack(alignment: .trailing, spacing: 3) {
                            Text("已保护")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.48))
                            LiquidRollingNumber(
                                text: duration ?? "--",
                                font: .system(size: 13, weight: .semibold),
                                color: duration == nil ? .white.opacity(0.38) : .white.opacity(0.92)
                            )
                        }
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
            }
        }
        .background {
            ZStack {
                LiquidVisualEffectBackdrop(material: .popover, blendingMode: .withinWindow, emphasized: true)
                shape.fill(Color(red: 0.145, green: 0.152, blue: 0.168).opacity(0.60))
                shape.fill(
                    LinearGradient(
                        colors: [Color.white.opacity(0.10), Color.white.opacity(0.015), .clear],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            }
            .clipShape(shape)
        }
        .clipShape(shape)
        .overlay(
            LiquidFresnelRim(
                shape: shape,
                tint: emergency ? theme.danger : .white,
                intensity: emergency ? 1.08 : 0.88,
                chromatic: emergency,
                lineWidth: 0.92
            )
        )
        .shadow(color: emergency ? theme.danger.opacity(0.18) : .clear, radius: 14, y: 3)
        .shadow(color: .black.opacity(0.36), radius: 14, y: 6)
    }

    @ViewBuilder
    private var controlTilesRow: some View {
        let keepAwake = live.snapshot?.keepAwake == true
        let awakeLit = keepAwake && isGuarded
        let desktopCount = live.selectedApplications.filter { !$0.isCLI }.count
        let cliCount = live.selectedApplications.filter { $0.isCLI }.count
        let targetSubtitle: String? = {
            if isGuarded { return "隔离防泄露" }
            if desktopCount > 0 && cliCount > 0 { return "\(desktopCount) 应用 · \(cliCount) CLI" }
            if desktopCount > 0 { return "桌面应用" }
            if cliCount > 0 { return "CLI 工具" }
            return nil
        }()
        HStack(spacing: 8) {
            // Left Control Tile: Protected Targets
            Button {
                openAppsDrawer()
            } label: {
                HStack(spacing: 8) {
                    if !live.selectedApplications.isEmpty {
                        OverlappingAppStack(apps: live.selectedApplications, guarded: isGuarded, chipSize: 21)
                    } else {
                        Image(systemName: "app.badge.plus")
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 0) {
                            LiquidRollingNumber(
                                text: "\(live.selectedApplications.count)",
                                font: .system(size: 10.5, weight: .semibold),
                                color: .white.opacity(0.94)
                            )
                            Text(" 项受保护")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                        }
                        .lineLimit(1)
                        if let targetSubtitle {
                            Text(targetSubtitle)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(isGuarded ? theme.accent.opacity(0.90) : .white.opacity(0.48))
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(MenuBarTileButtonStyle(active: isGuarded, tint: theme.accent))
            .help("点击在主窗口管理受保护应用与 CLI")

            // Right Control Tile: Keep Awake Switch (Restrained in Standby so Primary CTA stays hero!)
            if live.connected {
                Button {
                    GuardHaptics.levelChange()
                    GuardSoundEngine.toggle(on: !keepAwake)
                    live.setKeepAwake(!keepAwake)
                } label: {
                    HStack(spacing: 7) {
                        ZStack {
                            Circle()
                                .fill(awakeLit ? theme.accent.opacity(0.22) : (keepAwake ? Color.white.opacity(0.12) : Color.white.opacity(0.06)))
                                .frame(width: 22, height: 22)
                            // Unified `sun.max.fill / moon.fill` icon matching main window CockpitAwakeKey!
                            Image(systemName: keepAwake ? "sun.max.fill" : "moon.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(awakeLit ? theme.accent : (keepAwake ? .white.opacity(0.88) : .white.opacity(0.46)))
                                .contentTransition(motion ? .symbolEffect(.replace) : .identity)
                                .rotationEffect(.degrees(keepAwake && motion ? 360 : 0))
                                .animation(motion ? GuardTokens.smooth : nil, value: keepAwake)
                        }
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("防休眠")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.90))
                            Text(keepAwake ? (isGuarded ? "保持清醒" : "已预设") : "已关闭")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(awakeLit ? theme.accent : .white.opacity(0.48))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .frame(width: 112, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(MenuBarTileButtonStyle(active: awakeLit, tint: theme.accent))
                .disabled(live.showsBusy)
                .help("保护期间阻止系统休眠，避免锁链中断")
            }
        }
    }

    @ViewBuilder
    private func cooldownBanner(remaining: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("断网冷却 · 正在恢复普通联网", systemImage: "hourglass").foregroundStyle(theme.danger)
                Spacer()
                LiquidRollingNumber(
                    text: remaining <= 0 ? "等待确认" : String(format: "%02d:%02d", remaining / 60, remaining % 60),
                    font: .caption.monospacedDigit().weight(.bold),
                    color: theme.danger
                )
            }
            if let reason = live.activeFaultSummary {
                Text(reason)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.74))
                    .lineLimit(2)
            }
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(red: 0.14, green: 0.148, blue: 0.165).opacity(0.56), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            LiquidFresnelRim(
                shape: RoundedRectangle(cornerRadius: 12, style: .continuous),
                tint: .white,
                intensity: 0.72,
                chromatic: false,
                lineWidth: 0.82
            )
        )
    }

    @ViewBuilder
    private var statusDetailBanner: some View {
        let tint: Color = isSleep ? Color(red: 0.48, green: 0.78, blue: 1.0) : (isLocked ? .orange : theme.danger)
        let icon = isSleep ? "snowflake" : (isLocked ? "lock.shield.fill" : "exclamationmark.triangle.fill")
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                Text(live.subtitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            if let reason = live.activeFaultSummary, reason != live.subtitle {
                Text("原因：\(reason)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.70))
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(red: 0.14, green: 0.148, blue: 0.165).opacity(0.56), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            LiquidFresnelRim(
                shape: RoundedRectangle(cornerRadius: 12, style: .continuous),
                tint: .white,
                intensity: 0.72,
                chromatic: false,
                lineWidth: 0.82
            )
        )
    }

    @ViewBuilder
    private var primaryActionRow: some View {
        HStack(spacing: 8) {
            if hasPendingReview {
                Button {
                    GuardHaptics.confirm()
                    openReviewDrawer()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text("前往主窗口确认出口")
                            .font(.system(size: 12, weight: .bold))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(Color(red: 0.08, green: 0.05, blue: 0.02))
                    .frame(maxWidth: .infinity)
                    .frame(height: 37)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 1.0, green: 0.78, blue: 0.34), Color(red: 0.96, green: 0.62, blue: 0.16)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        in: Capsule()
                    )
                    .shadow(color: Color.orange.opacity(ctaHovered ? 0.38 : 0.22), radius: ctaHovered ? 12 : 8, y: 3)
                }
                .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: .orange, wobbleScale: 0.9))
                .onHover { ctaHovered = $0 }
            } else if isProbingCandidate {
                Button {
                    openRouteDrawer()
                } label: {
                    HStack(spacing: 7) {
                        LiveSignalBarsGlyph(active: true, emergency: false, tint: .orange)
                        Text("正在核验双跳出口…")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.90))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 37)
                    .background(Color.orange.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.orange.opacity(0.36), lineWidth: 0.85))
                }
                .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: .orange, wobbleScale: 0.9))
            } else if hasUnsavedDraft {
                Button {
                    openRouteDrawer()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "pencil.and.outline")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("有未保存修改 · 前往核验")
                            .font(.system(size: 12, weight: .bold))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(Color(red: 0.08, green: 0.05, blue: 0.02))
                    .frame(maxWidth: .infinity)
                    .frame(height: 37)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 1.0, green: 0.78, blue: 0.34), Color(red: 0.96, green: 0.62, blue: 0.16)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        in: Capsule()
                    )
                    .shadow(color: Color.orange.opacity(0.24), radius: 8, y: 2)
                }
                .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: .orange, wobbleScale: 0.9))
            } else if isStarting {
                Button {
                    openMain()
                } label: {
                    HStack(spacing: 7) {
                        LiveSignalBarsGlyph(active: true, emergency: false)
                        Text("正在执行全部自检并启用…")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(theme.accent)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 37)
                    .background(theme.accent.opacity(0.12), in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.accent.opacity(0.36), lineWidth: 0.85))
                }
                .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: theme.accent, wobbleScale: 0.9))
            } else if !live.connected {
                Button {
                    GuardHaptics.tap()
                    GuardSoundEngine.tick()
                    Task { await live.refresh() }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .bold))
                        Text("重新连接本机后台")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(maxWidth: .infinity)
                    .frame(height: 37)
                    .background(theme.danger.opacity(0.18), in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.danger.opacity(0.42), lineWidth: 0.85))
                }
                .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: theme.danger, wobbleScale: 0.9))
                .disabled(live.showsBusy)
            } else if ["PAUSED", "ORDINARY_LOCKED"].contains(live.phase) {
                Button {
                    GuardHaptics.confirm()
                    GuardSoundEngine.tick()
                    openMain()
                    live.requestArm()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 12, weight: .bold))
                        Text(live.startButtonTitle)
                            .font(.system(size: 12.5, weight: .bold))
                    }
                    .foregroundStyle(live.canArm ? theme.ctaText : .white.opacity(0.42))
                    .frame(maxWidth: .infinity)
                    .frame(height: 37)
                    .background(
                        live.canArm
                            ? AnyShapeStyle(LinearGradient(colors: theme.ctaGradient.map { $0.opacity(ctaHovered ? 1.0 : 0.95) }, startPoint: .top, endPoint: .bottom))
                            : AnyShapeStyle(Color.white.opacity(0.08)),
                        in: Capsule()
                    )
                    .overlay(
                        LiquidFresnelRim(
                            shape: Capsule(),
                            tint: .white,
                            intensity: live.canArm ? (ctaHovered ? 1.22 : 0.92) : 0.25,
                            chromatic: false,
                            lineWidth: 0.9
                        )
                    )
                    .shadow(color: Color.black.opacity(live.canArm ? 0.30 : 0.0), radius: ctaHovered ? 12 : 7, y: 3)
                    .animation(GuardTokens.tap, value: ctaHovered)
                }
                .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: .white, wobbleScale: 0.95))
                .disabled(!live.canArm)
                .onHover { ctaHovered = $0 }

                if isLocked && live.canPause {
                    Button {
                        GuardHaptics.tap()
                        live.perform("pause")
                    } label: {
                        Text("解锁暂停")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .buttonStyle(GlassSecondaryButtonStyle())
                    .help("解除受保护应用的启动锁定并回到待命")
                }
            } else if isGuarded {
                SlideToPause(height: 37, pausing: live.operation == "pause") { live.perform("pause") }
                    .disabled(!live.canPause)
            } else {
                Button {
                    live.perform("pause")
                } label: {
                    Label("暂停保护", systemImage: "pause.fill")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(GlassSecondaryButtonStyle(fullWidth: true))
                .disabled(!live.canPause)
            }

            if isGuarded {
                Button {
                    if motion {
                        withAnimation(.easeInOut(duration: 0.55)) { recheckSpin.toggle() }
                    }
                    live.perform("recheck")
                } label: {
                    Image(systemName: "arrow.trianglehead.2.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                        .rotationEffect(.degrees(recheckSpin ? 360 : 0))
                        .frame(width: 37, height: 37)
                        .liquidGlass(in: Circle(), tier: .control, tint: nil, interactive: true)
                }
                .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: .white, wobbleScale: 0.95))
                .disabled(live.showsBusy)
                .accessibilityLabel("立即复检全部防护")
                .help("立即复检全部防护")
            }
        }
    }

    @ViewBuilder
    private var footerBar: some View {
        HStack(spacing: 4) {
            Button {
                openMain()
            } label: {
                Label("打开主窗口", systemImage: "macwindow")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(MenuBarFooterPillStyle())

            Spacer()

            Button {
                openMain()
                live.drawerRequest = .settings
            } label: {
                Label("设置", systemImage: "slider.horizontal.3")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(MenuBarFooterPillStyle())

            if confirmQuit && isGuarded {
                Button {
                    NSApp.terminate(nil)
                } label: {
                    Label("确认退出？", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(MenuBarFooterPillStyle(destructive: true))
                .help("保护中退出界面后，守护仍在后台运行，但闲置输入监控会暂停")
            } else {
                Button {
                    if isGuarded {
                        confirmQuit = true
                    } else {
                        NSApp.terminate(nil)
                    }
                } label: {
                    Label("退出", systemImage: "power")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(MenuBarFooterPillStyle(destructive: true))
                .help(isGuarded ? "保护中退出界面会暂停闲置输入监控，点击两次确认" : "退出界面程序")
            }
        }
    }

    private func cyclePreset(_ delta: Int) {
        _ = live.cycleDraftPreset(delta)
    }

    private func openMain() { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
    private func openRouteDrawer() { openMain(); live.navigateToSection(.routes) }
    private func openAppsDrawer() { openMain(); live.navigateToSection(.applications) }
    private func openReviewDrawer() { openMain(); live.showReview = true }
    private func openHealthDrawer() {
        openMain()
        live.drawerRequest = .health
    }
}

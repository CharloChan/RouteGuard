import SwiftUI
import AppKit

struct ApplicationsView: View {
    @ObservedObject var live: LiveStore
    var onAddApps: () -> Void
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme
    @GuardViewState private var hoveredAppID: String? = nil

    var apps: [ProtectedApplication] { live.initializedDraft ? live.draftApplications : live.selectedApplications }
    var desktopApps: [ProtectedApplication] { apps.filter { !$0.isCLI } }
    var cliTargets: [ProtectedApplication] { apps.filter { $0.isCLI } }
    var body: some View {
        VStack(spacing: 0) {
            // Pin topology overview & utility actions cleanly above the scroll list (zero half-clipped card while scrolling!)
            VStack(alignment: .leading, spacing: 9) {
                if !apps.isEmpty {
                    IsolationTunnelDiagram(
                        apps: apps,
                        exitGeo: live.exitGeo,
                        guarded: live.phase == "GUARDED",
                        hoveredAppName: apps.first(where: { $0.id == hoveredAppID })?.name,
                        proxyName: live.activeProxyName
                    )
                }

                // Single-line compact utility bar
                HStack(alignment: .center, spacing: 6) {
                    Spacer(minLength: 4)
                    Button {
                        pickCustomCLI()
                    } label: {
                        Label("CLI", systemImage: "terminal")
                    }
                    .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                    .help("添加自定义原生命令行工具（Mach-O）")
                    .disabled(live.editingLocked || live.catalog == nil)

                    Button {
                        onAddApps()
                    } label: {
                        Label("添加", systemImage: "plus")
                    }
                    .buttonStyle(JewelProminentButtonStyle(compact: true))
                    .disabled(live.editingLocked || live.catalog == nil)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    if !live.suggestedSiblingTargets.isEmpty && !live.editingLocked {
                        GuardCard(padding: 13, accent: theme.accent) {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(live.suggestedSiblingTargets) { sibling in
                                    HStack(alignment: .center, spacing: 10) {
                                        Image(systemName: "person.2.badge.key.fill")
                                            .font(.callout)
                                            .foregroundStyle(theme.accent)
                                        Text("检测到同开发者\(sibling.isCLI ? " CLI " : "应用")「\(sibling.name)」，建议一并加入以防串 IP。")
                                            .font(.caption)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Spacer(minLength: 4)
                                        Button("加入") {
                                            live.draft.apps.insert(sibling.path)
                                        }
                                        .buttonStyle(JewelProminentButtonStyle(compact: true))
                                    }
                                }
                            }
                        }
                    }

                    if apps.isEmpty {
                        GuardCard(padding: 24) {
                            ActionableEmptyState(
                                symbol: "app.badge",
                                title: "尚未添加受保护目标",
                                subtitle: "可添加桌面应用或原生 CLI"
                            )
                            .frame(maxWidth: .infinity)
                        }
                    } else {
                        MonolithCard {
                            VStack(alignment: .leading, spacing: 0) {
                                if !desktopApps.isEmpty {
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack(spacing: 6) {
                                            Image(systemName: "macwindow")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                            Text("桌面应用")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                            StatusPill(text: "\(desktopApps.count)", tint: .secondary)
                                            Spacer()
                                        }
                                        ForEach(Array(desktopApps.enumerated()), id: \.element.id) { idx, app in
                                            TargetRowView(live: live, item: app)
                                                .onHover { inside in
                                                    if inside { hoveredAppID = app.id }
                                                    else if hoveredAppID == app.id { hoveredAppID = nil }
                                                }
                                                .staggeredReveal(index: idx)
                                            if app.id != desktopApps.last?.id { HairlineDivider() }
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 11)
                                }

                                if !desktopApps.isEmpty && !cliTargets.isEmpty {
                                    HairlineDivider()
                                }

                                if !cliTargets.isEmpty {
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack(spacing: 6) {
                                            Image(systemName: "terminal")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                            Text("命令行工具（CLI）")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                            StatusPill(text: "\(cliTargets.count)", tint: .secondary)
                                            Spacer()
                                        }
                                        ForEach(Array(cliTargets.enumerated()), id: \.element.id) { idx, cli in
                                            TargetRowView(live: live, item: cli)
                                                .onHover { inside in
                                                    if inside { hoveredAppID = cli.id }
                                                    else if hoveredAppID == cli.id { hoveredAppID = nil }
                                                }
                                                .staggeredReveal(index: desktopApps.count + idx)
                                            if cli.id != cliTargets.last?.id { HairlineDivider() }
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 11)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 2)
                .padding(.bottom, 14)
            }
            .scrollVerticalFade(top: 6, bottom: 16)

            ConfigurationBar(live: live)
        }
        .task { if live.catalog == nil { live.loadCatalog() } }
    }

    private func pickCustomCLI() {
        let panel = NSOpenPanel()
        panel.title = "选择独立原生命令行工具（Mach-O）"
        panel.message = "支持 ~/.local/bin、/opt/homebrew/bin 等目录下的独立原生 CLI（如 claude、codex）"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.resolvesAliases = false
        let localBin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin")
        if FileManager.default.fileExists(atPath: localBin.path) {
            panel.directoryURL = localBin
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await live.inspectCustomCLI(path: url.path) }
    }
}

private struct TargetRowView: View {
    @ObservedObject var live: LiveStore
    let item: ProtectedApplication
    @GuardViewState private var showCompanions = false
    @GuardViewState private var showAllDomains = false
    @GuardViewState private var confirmClearDomains = false
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme

    var body: some View {
        let isGuarded = live.phase == "GUARDED"
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 11) {
                AppGlyph(path: item.path, size: 32, isCLI: item.isCLI, name: item.name)
                    .padding(isGuarded ? 1.5 : 0)
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(isGuarded ? theme.accent.opacity(0.55) : .clear, lineWidth: 1.0)
                    )
                    .shadow(color: isGuarded ? theme.accent.opacity(0.22) : .clear, radius: 5)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.name)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        if item.isCLI {
                            Text("CLI")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        } else if item.isHashLockedApp {
                            Text("自签名")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                                .help("无 Apple 开发者团队签名，已按全部执行文件 SHA-256 精确锁定")
                        }
                        if item.companionCount > 0 {
                            Button {
                                withAnimation(motion ? GuardTokens.snappy : nil) { showCompanions.toggle() }
                            } label: {
                                StatusPill(
                                    text: "+\(item.companionCount) 辅助程序",
                                    symbol: showCompanions ? "chevron.down" : "cube.transparent",
                                    tint: .secondary
                                )
                            }
                            .buttonStyle(.plain)
                            .help("点击查看自动覆盖的辅助程序")
                        }
                    }
                    if !live.supports(item) {
                        Text(item.bundleID == live.snapshot?.capabilities?.diagnosticBrowserBundleID ? "用于自检，请移除" : "需要重新检查")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    } else if live.dirty || item.isCLI {
                        HStack(spacing: 5) {
                            if live.dirty {
                                Text("待保存")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                if item.isCLI {
                                    Text("·").font(.caption2).foregroundStyle(.tertiary)
                                }
                            }
                            if item.isCLI {
                                Text(item.path)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                }
                Spacer(minLength: 4)
                if !live.editingLocked {
                    Button {
                        live.draft.apps.remove(item.path)
                    } label: {
                        Image(systemName: "minus.circle")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("移除 " + item.name)
                }
            }
            let automatic = live.automaticDomains(for: item)
            let declared = item.declaredDomains ?? []
            let learned = live.learnedDomains(for: item)
            let canManageLearned = live.phase == "PAUSED" && !live.editingLocked
            if !automatic.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        withAnimation(motion ? GuardTokens.snappy : nil) { showAllDomains.toggle() }
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text("自动：" + automatic.joined(separator: "、"))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .multilineTextAlignment(.leading)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .rotationEffect(.degrees(showAllDomains ? 180 : 0))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("来自应用签名与系统代理组件实际连接，仅本应用使用；新学到的域名在下次启用时生效")
                    .accessibilityLabel(showAllDomains ? "收起自动域名" : "展开全部 \(automatic.count) 个自动域名")

                    if showAllDomains {
                        VStack(alignment: .leading, spacing: 4) {
                            if !declared.isEmpty {
                                Text("签名：" + declared.joined(separator: "、"))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            if !learned.isEmpty {
                                HStack(spacing: 6) {
                                    Text("已学（\(learned.count)）")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.tertiary)
                                    Spacer(minLength: 4)
                                    if canManageLearned {
                                        if confirmClearDomains {
                                            Button("取消") {
                                                withAnimation(motion ? GuardTokens.tap : nil) { confirmClearDomains = false }
                                            }
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .buttonStyle(.plain)
                                            Button("确认清空") {
                                                confirmClearDomains = false
                                                live.clearLearnedDomains(app: item.path)
                                            }
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(theme.danger)
                                            .buttonStyle(.plain)
                                        } else {
                                            Button("清空已学域名") {
                                                withAnimation(motion ? GuardTokens.tap : nil) { confirmClearDomains = true }
                                            }
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.orange)
                                            .buttonStyle(.plain)
                                            .help("清空此应用已学到的系统组件域名")
                                        }
                                    }
                                }
                                ForEach(learned, id: \.self) { host in
                                    HStack(spacing: 5) {
                                        Text(host)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .textSelection(.enabled)
                                        Spacer(minLength: 4)
                                        if canManageLearned {
                                            Button {
                                                live.removeLearnedDomain(app: item.path, host: host)
                                            } label: {
                                                Image(systemName: "xmark.circle.fill")
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(.secondary)
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("移除已学域名 \(host)")
                                            .help("移除已学域名 " + host)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(.leading, 43)
            }
            if showCompanions, let extras = item.extraPrefixes, !extras.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(extras, id: \.self) { prefix in
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.system(size: 9))
                                .foregroundStyle(theme.accent)
                            Text(prefix)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(.leading, 43)
                .padding(.top, 2)
                .clipped()
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
        }
        .padding(.vertical, 2)
    }
}

/// Raycast × Origin UI Command-Palette Application & CLI Chooser rendered IN-PLACE inside FamilyDrawerOverlay (ZERO nested modal sheets!).
struct ApplicationChooser: View {
    @ObservedObject var live: LiveStore
    let onDone: () -> Void
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme
    @GuardViewState private var search = ""
    @GuardViewState private var filterKind = "all"
    @GuardViewState private var selection = Set<String>()
    @GuardViewState private var showExcluded = false
    @FocusState private var searchFocused: Bool

    var maxApps: Int { live.snapshot?.capabilities?.maxApplications ?? 16 }
    var filtered: [ProtectedApplication] {
        live.availableTargets.filter { item in
            let matchesSearch = search.isEmpty || item.name.localizedStandardContains(search) || item.path.localizedStandardContains(search)
            if !matchesSearch { return false }
            if filterKind == "app" { return !item.isCLI }
            if filterKind == "cli" { return item.isCLI }
            return true
        }
    }
    var eligibleCLIs: [ProtectedApplication] { filtered.filter { $0.isCLI && live.supports($0) } }
    var eligibleApps: [ProtectedApplication] { filtered.filter { !$0.isCLI && live.supports($0) } }
    var excludedItems: [ProtectedApplication] { filtered.filter { !live.supports($0) } }
    private var selectedPreviewApps: [ProtectedApplication] {
        live.availableTargets.filter { selection.contains($0.path) }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                FocusedSearchField(
                    placeholder: "搜索应用或命令行工具…",
                    text: $search,
                    badgeText: "\(selection.count)/\(maxApps)",
                    badgeTint: selection.isEmpty ? .secondary : theme.accent,
                    isFocused: $searchFocused
                )

                FluidChoicePill(
                    selection: $filterKind,
                    options: [
                        (value: "all", title: "全部"),
                        (value: "app", title: "桌面应用"),
                        (value: "cli", title: "CLI"),
                    ]
                )
            }
            .padding(.horizontal, 14)
            .padding(.top, 11)
            .padding(.bottom, 10)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 11) {
                    if filtered.isEmpty {
                        ActionableEmptyState(
                            symbol: "app.dashed",
                            title: "没有匹配的目标",
                            subtitle: search.isEmpty ? "当前分类下暂无可添加的应用或 CLI" : "未找到包含「\(search)」的应用或 CLI",
                            actionTitle: "清空筛选条件",
                            onAction: {
                                withAnimation(motion ? GuardTokens.snappy : nil) {
                                    search = ""
                                    filterKind = "all"
                                }
                            }
                        )
                    } else {
                        if !eligibleCLIs.isEmpty {
                            GuardCard(padding: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("命令行工具（\(eligibleCLIs.count)）")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.top, 4)
                                        .padding(.bottom, 5)
                                    ForEach(eligibleCLIs) { item in
                                        chooserRow(item).flightScrollTransition(enabled: motion)
                                    }
                                }
                            }
                        }
                        if !eligibleApps.isEmpty {
                            GuardCard(padding: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("桌面应用（\(eligibleApps.count)）")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.top, 4)
                                        .padding(.bottom, 5)
                                    ForEach(eligibleApps) { item in
                                        chooserRow(item).flightScrollTransition(enabled: motion)
                                    }
                                }
                            }
                        }
                        if !excludedItems.isEmpty {
                            GuardCard(padding: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Button {
                                        withAnimation(motion ? GuardTokens.snappy : nil) { showExcluded.toggle() }
                                    } label: {
                                        HStack(spacing: 6) {
                                            Text("已排除项（\(excludedItems.count)）")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.tertiary)
                                                .rotationEffect(.degrees(showExcluded ? 90 : 0))
                                        }
                                        .padding(.horizontal, 4)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    if showExcluded {
                                        HairlineDivider().padding(.vertical, 5)
                                        ForEach(excludedItems) { item in chooserRow(item) }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 14)
            }
            .scrollVerticalFade(top: 8, bottom: 16)

            HairlineDivider()

            HStack(spacing: 9) {
                if !selectedPreviewApps.isEmpty {
                    OverlappingAppStack(apps: selectedPreviewApps, guarded: false, chipSize: 20)
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
                HStack(spacing: 0) {
                    Text("已选 ")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(selection.isEmpty ? Color.secondary : Color.white.opacity(0.86))
                    LiquidRollingNumber(
                        text: "\(selection.count)",
                        font: .caption.monospacedDigit().weight(.semibold),
                        color: selection.isEmpty ? Color.white.opacity(0.55) : Color.white.opacity(0.94)
                    )
                    Text(" 项")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(selection.isEmpty ? Color.secondary : Color.white.opacity(0.86))
                }
                Spacer()
                Button("应用选择") {
                    GuardHaptics.confirm()
                    live.draft.apps = selection
                    onDone()
                }
                .buttonStyle(JewelProminentButtonStyle(compact: true))
                .keyboardShortcut(.defaultAction)
                .disabled(live.editingLocked)
            }
            .animation(motion ? GuardTokens.snappy : nil, value: selection.count)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        }
        .onAppear {
            selection = live.draft.apps
            searchFocused = true
        }
    }

    @ViewBuilder
    private func chooserRow(_ app: ProtectedApplication) -> some View {
        let supported = live.supports(app)
        let isOn = selection.contains(app.path)
        let atLimit = !isOn && selection.count >= maxApps
        AppChooserRowButton(
            app: app,
            supported: supported,
            isOn: isOn,
            atLimit: atLimit
        ) {
            let nextOn = !isOn
            GuardHaptics.levelChange()
            GuardSoundEngine.toggle(on: nextOn)
            withAnimation(motion ? GuardTokens.tactile : nil) {
                if isOn { selection.remove(app.path) } else { selection.insert(app.path) }
            }
        }
    }
}

/// Isolated accessible Button row for ApplicationChooser (eliminates root hover redraw storms & enables Tab focus).
private struct AppChooserRowButton: View {
    let app: ProtectedApplication
    let supported: Bool
    let isOn: Bool
    let atLimit: Bool
    let onToggle: () -> Void

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var isHovered = false
    @GuardViewState private var isPressed = false

    private var disabled: Bool { !supported || atLimit }

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 11) {
                AppGlyph(path: app.path, size: 28, isCLI: app.isCLI, name: app.name)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(app.name)
                            .font(.callout.weight(isOn ? .semibold : .regular))
                            .foregroundStyle(supported ? .primary : .secondary)
                            .lineLimit(1)
                        if app.isCLI {
                            Text("CLI")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        } else if supported && app.isHashLockedApp {
                            Text("自签名")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        }
                    }
                    if !supported {
                        Text(app.reason ?? "当前不能加入保护")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if app.isCLI {
                        Text(app.path)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if app.isHashLockedApp {
                        Text("按哈希锁定（更新后需重新核验）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if supported {
                    TealCheckCircle(checked: isOn, disabled: atLimit, isPressed: isPressed, isHovered: isHovered, isCircle: false)
                } else {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .frame(width: 18, height: 18)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                isOn ? Color.white.opacity(0.072) : (isHovered && !disabled ? Color.white.opacity(0.048) : Color.clear),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(PressTrackingButtonStyle(isPressed: $isPressed))
        .disabled(disabled)
        .onHover { inside in
            withAnimation(motion ? GuardTokens.tap : nil) { isHovered = inside }
        }
        .accessibilityLabel("\(app.name)\(isOn ? "，已选中" : (supported ? "，未选中" : "，不可选"))")
    }
}

struct ChecksPanel: View {
    @ObservedObject var live: LiveStore
    var embeddedInSheet: Bool = false
    @GuardViewState private var showEndpoints = false
    @GuardViewState private var expandedGroups: Set<String> = []
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme

    private var isScanning: Bool {
        live.operation == "recheck" || ["CHECKING", "BROWSER_CHECKING", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING"].contains(live.phase)
    }

    private static let fallbackCheckTitles: [String: String] = [
        "network": "本机物理网络", "main-core": "代理客户端响应", "core": "固定链路核心",
        "tun": "TUN 与系统路由", "chain": "前置 → 落地绑定", "exit": "最终出口 IP",
        "dns": "线路 DNS 解析", "firewall": "防火墙隔离", "app-route": "应用优先路由",
        "lan-proxy": "局域网代理封堵", "udp": "应用 UDP 防护", "ipv6-policy": "IPv6 策略锁定",
        "tcp-leak": "直连 TCP 探针", "dns-leak": "直连 DNS 探针", "ipv6-leak": "直连 IPv6 探针",
        "dns-tcp-leak": "TCP DNS 泄露探针", "launch": "启动拦截组件", "launch-proof": "拦截实测验证",
        "integrity": "应用签名完整性", "privacy": "浏览器隐私策略", "browser": "独立 Chrome 出口",
        "browser-dns": "浏览器 DNS 校验", "webrtc": "WebRTC 防泄露", "power": "后台与睡眠保护",
        "configuration": "配置基线一致",
    ]

    private var matrixCells: [TelemetryMatrixCell] {
        var result: [TelemetryMatrixCell] = []
        for (gIdx, group) in CheckGroup.all.enumerated() {
            let groupChecks = live.healthChecks.filter { group.ids.contains($0.id) }
            if groupChecks.isEmpty {
                for id in group.ids {
                    result.append(TelemetryMatrixCell(id: id, label: Self.fallbackCheckTitles[id] ?? id, groupTitle: group.title, groupShortTitle: group.shortTitle, groupIndex: gIdx, passed: nil))
                }
            } else {
                for check in groupChecks {
                    let st = live.healthAvailable && live.phase != "PAUSED" ? live.checkState(check) : "unknown"
                    let passed: Bool? = st == "passed" ? true : (st == "failed" ? false : nil)
                    result.append(TelemetryMatrixCell(id: check.id, label: check.title, groupTitle: group.title, groupShortTitle: group.shortTitle, groupIndex: gIdx, passed: passed, checkedAt: check.checkedAt))
                }
            }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: GuardTokens.cardGap) {
            TelemetryMatrixGrid(
                cells: matrixCells,
                isScanning: isScanning,
                isGuarded: live.phase == "GUARDED",
                onSelectGroup: { gIdx in
                    if CheckGroup.all.indices.contains(gIdx) {
                        withAnimation(motion ? .spring(response: 0.34, dampingFraction: 0.72) : nil) {
                            _ = expandedGroups.insert(CheckGroup.all[gIdx].id)
                        }
                    }
                }
            )

            if !embeddedInSheet {
                HStack(alignment: .center) {
                    Label("防护健康矩阵", systemImage: "checklist.checked").font(.callout.weight(.semibold))
                    if live.phase == "GUARDED" {
                        StatusPill(
                            text: "\(live.passedChecksCount)/\(live.totalChecksCount)",
                            tint: live.failedChecksCount > 0 ? .red : theme.accent
                        )
                    } else if live.phase == "PAUSED" {
                        StatusPill(text: "已暂停", tint: .secondary)
                    }
                    Spacer()
                    if live.phase == "GUARDED" {
                        Button(live.operation == "recheck" ? "复检中…" : "立即复检") {
                            GuardHaptics.confirm()
                            GuardSoundEngine.tick()
                            live.perform("recheck")
                        }
                        .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                        .disabled(live.showsBusy)
                    }
                }
                .padding(.horizontal, 4)
            }
            if !live.healthAvailable { NoticeRow(message: "当前检测证据未核实") }

            // `GlassAccordion variant="tiles"`: collapsed groups lie flush as ONE architectural glass slab;
            // opening any group parts it cleanly away from its neighbors with buoyant spring overshoot!
            let hasEndpointTile = live.snapshot?.frontEndpoint != nil
            VStack(spacing: 0) {
                ForEach(Array(CheckGroup.all.enumerated()), id: \.element.id) { idx, group in
                    let isOpen = expandedGroups.contains(group.id)
                    let prevOpen = idx > 0 && expandedGroups.contains(CheckGroup.all[idx - 1].id)
                    let nextOpen: Bool = {
                        if idx + 1 < CheckGroup.all.count { return expandedGroups.contains(CheckGroup.all[idx + 1].id) }
                        return hasEndpointTile ? showEndpoints : false
                    }()
                    let isFirst = idx == 0
                    let isLast = (idx == CheckGroup.all.count - 1) && !hasEndpointTile
                    CheckGroupView(
                        live: live,
                        group: group,
                        isExpanded: Binding(
                            get: { expandedGroups.contains(group.id) },
                            set: { open in
                                if open { expandedGroups.insert(group.id) }
                                else { expandedGroups.remove(group.id) }
                            }
                        ),
                        roundTop: isFirst || isOpen || prevOpen,
                        roundBottom: isLast || isOpen || nextOpen,
                        showBottomHairline: !isLast && !isOpen && !nextOpen,
                        partTopGap: (isOpen && !isFirst) ? 10 : 0,
                        partBottomGap: (isOpen && !isLast) ? 10 : 0
                    )
                    .staggeredReveal(index: idx)
                }

                if let endpoint = live.snapshot?.frontEndpoint {
                    let prevOpen = CheckGroup.all.last.map { expandedGroups.contains($0.id) } ?? false
                    LiquidGlassAccordion(
                        isExpanded: $showEndpoints,
                        roundTop: showEndpoints || prevOpen,
                        roundBottom: true,
                        showBottomHairline: false,
                        partTopGap: showEndpoints ? 10 : 0,
                        partBottomGap: 0
                    ) {
                        HStack(spacing: 8) {
                            Image(systemName: "network")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("链路端点与自检详情")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.84))
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .rotationEffect(.degrees(showEndpoints ? 90 : 0))
                        }
                    } content: {
                        VStack(spacing: 7) {
                            endpointRow("前置服务器", endpoint)
                            endpointRow("落地服务器", live.snapshot?.landingEndpoint ?? "未读取")
                            endpointRow("浏览器自检", live.browserConnectionLabel)
                        }
                        .padding(.horizontal, 4)
                    }
                    .help("服务器地址不等于公网出口；自检使用独立临时 Chromium，不改动日常浏览器")
                }
            }
        }
    }

    func endpointRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.caption2.monospaced()).foregroundStyle(.primary).textSelection(.enabled)
        }
        .font(.caption2)
    }
}

struct CheckGroupView: View {
    @ObservedObject var live: LiveStore
    let group: CheckGroup
    @Binding var isExpanded: Bool
    var roundTop: Bool = true
    var roundBottom: Bool = true
    var showBottomHairline: Bool = false
    var partTopGap: CGFloat = 0
    var partBottomGap: CGFloat = 0
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme

    var checks: [HealthCheck] { live.healthChecks.filter { group.ids.contains($0.id) } }
    var failed: Bool { checks.contains { live.checkState($0) == "failed" } }
    var allPassed: Bool { live.phase == "GUARDED" && !checks.isEmpty && checks.allSatisfy { live.checkState($0) == "passed" } }
    var isScanning: Bool { live.operation == "recheck" || ["CHECKING", "BROWSER_CHECKING", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING"].contains(live.phase) }
    var dotColor: Color {
        if failed { return .red }
        if allPassed { return theme.accent }
        if live.phase == "PAUSED" { return .secondary.opacity(0.4) }
        return .orange
    }

    var body: some View {
        LiquidGlassAccordion(
            isExpanded: $isExpanded,
            semanticTint: failed ? Color.red : nil,
            roundTop: roundTop,
            roundBottom: roundBottom,
            showBottomHairline: showBottomHairline,
            partTopGap: partTopGap,
            partBottomGap: partBottomGap
        ) {
            HStack(spacing: 9) {
                if isScanning {
                    LiveSignalBarsGlyph(active: true, emergency: failed)
                        .scaleEffect(0.75)
                        .frame(width: 11, height: 10)
                } else {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                        .shadow(color: allPassed ? theme.accent.opacity(0.65) : .clear, radius: 3)
                }
                Text(group.title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.95))
                Spacer()
                Text(isScanning ? "检查中…" : live.groupSummary(group))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(isScanning ? theme.accent : (failed ? Color.red : (allPassed ? theme.accent : Color.secondary)))
                    .contentTransition(motion ? .interpolate : .identity)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 12)
            }
        } content: {
            VStack(spacing: 4) {
                ForEach(checks) { check in
                    CheckRow(check: check, state: live.healthAvailable ? live.checkState(check) : "unknown")
                }
            }
        }
        .onChange(of: failed, initial: true) { _, value in
            if value { isExpanded = true }
        }
    }
}

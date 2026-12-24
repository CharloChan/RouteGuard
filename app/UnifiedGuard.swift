import SwiftUI
import AppKit

enum SanctuaryDrawer: Equatable {
    case route
    case pickNode(RouteRole)
    case savePreset
    case apps
    case pickApps
    case health
    case activity
    case settings
    case confirmArm
    case reviewCandidate
    case commandPalette
    case confirmPause
}

extension Notification.Name {
    static let guardCommandPalette = Notification.Name("local.routeguard.commandPalette")
}

struct UnifiedGuardView: View {
    @ObservedObject var live: LiveStore
    /// Optional preview-only initial tour step for offline visual QA (always nil in production).
    var previewTourStep: FirstUseTourStep? = nil
    @AppStorage("guard.reduceMotion") private var quiet = false
    @AppStorage("guard.theme") private var themeID = "airbus"
    @AppStorage("guard.mapMode") private var mapMode = "globe"
    @AppStorage("guard.privacy") private var privacyMode = false
    @AppStorage(GuardGeoEngine.homeSettingKey) private var homeLocation = "auto"
    @AppStorage(OnboardingStore.completedKey) private var firstUseTourCompleted = false
    @Environment(\.accessibilityReduceMotion) private var systemQuiet
    @GuardViewState private var activeDrawer: SanctuaryDrawer? = nil
    @GuardViewState private var presentedDrawer: SanctuaryDrawer? = nil
    @GuardViewState private var drawerPresented = false
    @GuardViewState private var drawerCloseTask: Task<Void, Never>? = nil
    @GuardViewState private var drawerNavDirection: Int = 0
    @GuardViewState private var reviewReturnDrawer: SanctuaryDrawer? = nil
    @GuardViewState private var drawerDragProgress: CGFloat = 0
    @GuardViewState private var settingsTab = 0
    @GuardViewState private var launched = false
    @GuardViewState private var tourStep: FirstUseTourStep? = nil
    @GuardViewState private var tourGlobeDragged = false
    @GuardViewState private var tourFaultPreview = false
    @GuardViewState private var tourSlideProgress: CGFloat = 0
    @GuardViewState private var preflightDismissed = false
    @GuardViewState private var modeFlashTrigger = 0
    @GuardViewState private var pingTrigger = 0
    @GuardViewState private var borderSweepTrigger = 0
    /// Set when protection locks in; the stamp shows for a moment and then clears itself.
    /// The step ribbon stays from the start of a check until it has finished (no gap when the check ends).
    @GuardViewState private var startRibbonHeld = false
    /// Protection just came on from a check: the step ribbon plays to step 3 before the lock-in stamp.
    @GuardViewState private var finishingSteps = false
    @GuardViewState private var holdReleaseProgress: CGFloat = 0
    @GuardViewState private var jetBanking = false
    @GuardViewState private var appsStripHovered = false
    @GuardViewState private var toastRippleTrigger = 0
    @GuardViewState private var glassSweepTrigger = 0
    @GuardViewState private var windowVisible = true
    @StateObject private var popupController = LiquidPopupController()

    var motion: Bool { !quiet && !systemQuiet }
    private var theme: FlightDeckTheme { FlightDeckTheme(rawValue: themeID) ?? .airbus }

    private var isGuarded: Bool { live.phase == "GUARDED" }
    private var isWakeChecking: Bool { ["WAKE_CHECKING", "WAKE_BROWSER_CHECKING"].contains(live.phase) }
    private var isStarting: Bool { live.operation == "arm" || ["CHECKING", "BROWSER_CHECKING", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING"].contains(live.phase) }
    private var isLocked: Bool { live.phase == "ORDINARY_LOCKED" }
    private var emergency: Bool { !live.connected || ["BLOCKED", "COOLDOWN", "ERROR", "UNAVAILABLE", "WAITING_FOR_CORE", "WAITING_FOR_NETWORK", "RESTORING"].contains(live.phase) }
    private var isSleep: Bool { ["SLEEP_HOLD", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING"].contains(live.phase) }
    private var showsPreflight: Bool { !preflightDismissed && (live.preflightReport?.ready == false) }
    private var showsRecoveryPanel: Bool {
        isWakeChecking || (!isStarting && ["BLOCKED", "COOLDOWN", "WAITING_FOR_CORE", "WAITING_FOR_NETWORK", "RESTORING", "ORDINARY_LOCKED", "SLEEP_HOLD", "ERROR"].contains(live.phase))
    }
    /// The one-line notice under the targets strip (start blocked / unsaved edits) needs ~36 pt; without it the globe takes that room.
    private var showsNoticeRibbon: Bool {
        (["PAUSED", "ORDINARY_LOCKED"].contains(live.phase) && live.startBlockReason != nil) || live.dirty
    }
    /// Exact vertical budget for 420×670 window so RecoveryPanel (incl. fault reason) + 46pt MasterSwitch never clip.
    private var stageHeight: CGFloat {
        if showsRecoveryPanel { return live.activeFaultSummary != nil ? 268 : 284 }
        if isStarting || startRibbonHeld { return 344 }
        if showsNoticeRibbon { return 360 }
        return 404
    }

    private var frontNode: ConfigNode? {
        live.node(live.initializedDraft ? live.draft.frontID : (live.snapshot?.frontNodeID ?? ""))
    }
    private var landingNode: ConfigNode? {
        live.node(live.initializedDraft ? live.draft.landingID : (live.snapshot?.landingNodeID ?? ""))
    }
    private var frontDisplayName: String {
        frontNode?.name ?? live.snapshot?.chain?.first ?? "未设前置"
    }
    private var landingDisplayName: String {
        landingNode?.name ?? live.snapshot?.chain?.last ?? "未设落地"
    }
    /// Countries come only from the real IPs of the saved hops; a hop edited but not yet checked has none.
    private var entryGeo: GeoCountryInfo? {
        live.initializedDraft && live.draft.frontID != live.snapshot?.frontNodeID ? nil : live.frontGeo
    }
    private var exitGeo: GeoCountryInfo? {
        live.initializedDraft && live.draft.landingID != live.snapshot?.landingNodeID ? nil : live.exitGeo
    }

    private var fmaModeText: String { live.compactStatusTitle }

    private var fmaModeColor: Color {
        if !live.connected || emergency { return theme.danger }
        if isLocked { return Color.orange }
        if isStarting { return .white }
        if isSleep { return Color(red: 0.49, green: 0.83, blue: 0.99) }
        if isGuarded { return theme.accent }
        return Color.white.opacity(0.45)
    }

    /// Coherent status accent for boarding pass chrome (prevents green accents clashing with frost-blue sleep or orange lock).
    private var passAccentColor: Color {
        if emergency { return theme.danger }
        if isLocked { return Color.orange }
        if isSleep { return Color(red: 0.49, green: 0.83, blue: 0.99) }
        return theme.accent
    }

    private var ecamPillText: String {
        if live.failedChecksCount > 0 { return "\(live.failedChecksCount) 项异常" }
        if isGuarded { return "\(live.passedChecksCount)/\(live.totalChecksCount) 通过" }
        if isStarting { return "\(live.passedChecksCount)/\(live.totalChecksCount)" }
        return "健康自检"
    }

    private var currentPresetIndex: Int? {
        guard !live.presets.isEmpty else { return nil }
        let fID = live.initializedDraft ? live.draft.frontID : (live.snapshot?.frontNodeID ?? "")
        let lID = live.initializedDraft ? live.draft.landingID : (live.snapshot?.landingNodeID ?? "")
        return live.presets.firstIndex { $0.frontID == fID && $0.landingID == lID }
    }

    private var canCyclePresets: Bool {
        live.presets.count > 1 && live.phase == "PAUSED" && !live.editingLocked && live.catalog != nil
    }

    var body: some View {
        // Single unified presentation factor (`0` = fully closed, `1` = fully open) so opening, dragging & closing NEVER jump!
        let effOpen: CGFloat = drawerPresented ? max(0, 1.0 - drawerDragProgress) : 0.0
        let bgScale: CGFloat = 1.0 - 0.036 * effOpen
        let bgOpacity: Double = 1.0 - 0.32 * Double(effOpen)

        ZStack(alignment: .bottom) {
            // Layer 0: Deep Night Avionics Base + Status-Aware Atmospheric Light Field (gives translucent glass real light to refract)
            theme.night.ignoresSafeArea()
            LiquidAtmosphereBackdrop(
                accent: passAccentColor,
                secondary: theme.atmosphere,
                active: isGuarded || isStarting || emergency || isLocked,
                alert: emergency || tourFaultPreview
            )
            .ignoresSafeArea()
            .animation(motion ? GuardTokens.smooth : nil, value: live.phase)
            if emergency || tourFaultPreview {
                // Full-window emergency edge vignette (never clipped at stageHeight or titlebar!)
                RadialGradient(colors: [.clear, theme.danger.opacity(0.28)], center: UnitPoint(x: 0.5, y: 0.36), startRadius: 115, endRadius: 430)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            FilmGrainOverlay(opacity: 0.022).ignoresSafeArea()
            WindowChromeConfigurator().frame(width: 0, height: 0)

            // Layer 1: Flight Deck Main Stage (Recedes smoothly in depth during Vaul Drawer drag!)
            VStack(spacing: 0) {
                // Upper Stage: 3D Orbital Globe / Mapbox Dark Atlas + Top FMA Mode Strip (Golden-ratio 368pt eliminates boarding-pass empty void!)
                FlightDeckRadarCanvas(
                    mapMode: mapMode,
                    phase: tourFaultPreview ? "BLOCKED" : ((tourStep == .routeGlobe || tourStep == .pauseAndFailClosed) ? "GUARDED" : live.phase),
                    isStarting: isStarting,
                    entry: entryGeo,
                    exit: exitGeo,
                    entryName: GuardGeoEngine.stripLeadingFlagEmoji(frontDisplayName),
                    exitName: GuardGeoEngine.stripLeadingFlagEmoji(landingDisplayName),
                    entryNetwork: entryGeo == nil ? nil : live.frontNetwork,
                    exitNetwork: exitGeo == nil ? nil : live.exitNetwork,
                    homeLocation: homeLocation,
                    pingTrigger: pingTrigger,
                    holdReleaseProgress: max(holdReleaseProgress, tourSlideProgress),
                    onTapLocal: {
                        live.showToast(isGuarded ? "受保护应用只能走固定出口" : "启用保护后受保护应用只能走固定出口")
                    },
                    onGlobeDragged: {
                        if tourStep == .routeGlobe { tourGlobeDragged = true }
                    }
                )
                .equatable()
                .tourSpotlightTarget(.routeGlobe)
                .overlay(alignment: .top) {
                    // Top Chrome: dedicated window drag strip + traffic light reserve left + Airbus FMA Strip right
                    ZStack {
                        WindowDragStrip()
                            .frame(height: 44)

                        HStack(spacing: 6) {
                            Color.clear.frame(width: 68, height: 28)
                            Spacer(minLength: 4)
                            AvionicsFMAStrip(
                                modeText: fmaModeText,
                                modeColor: fmaModeColor,
                                isPulsing: isStarting || emergency,
                                isEmergency: emergency,
                                ecamText: ecamPillText,
                                ecamAlert: live.failedChecksCount > 0,
                                fdrAlert: live.hasUnreadFaults,
                                modeFlashTrigger: modeFlashTrigger,
                                onModeTap: { onJetOrModeTap() },
                                onEcamTap: { openDrawer(.health) },
                                onFdrTap: { openDrawer(.activity) },
                                onSettingsTap: { openDrawer(.settings) }
                            )
                            .tourSpotlightTarget(.topStatusBar)
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 9)
                    }
                }
                .frame(height: stageHeight)
                .animation(motion ? GuardTokens.smooth : nil, value: stageHeight)

                // Lower Stage: First-Class Perforated Holographic Boarding Pass
                boardingPassSection
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
                    .padding(.top, -4)
            }
            .ignoresSafeArea(.container, edges: .top)
            .scaleEffect(launched ? bgScale : 0.968)
            .opacity(launched ? bgOpacity : 0)
            .allowsHitTesting(!drawerPresented && presentedDrawer == nil)
            .animation(motion ? .spring(response: 0.42, dampingFraction: 0.88) : nil, value: launched)

            // Layer 1.5: Stage 4 Pre-Flight Readiness Checklist (only when preflightReport reports missing prerequisites)
            if showsPreflight, let report = live.preflightReport {
                PreflightReadinessView(
                    live: live,
                    report: report,
                    mapMode: mapMode,
                    homeLocation: homeLocation,
                    onRecheck: { live.refreshPreflight() },
                    onDismissLater: {
                        withAnimation(motion ? GuardTokens.smooth : nil) { preflightDismissed = true }
                    }
                )
                .transition(.opacity)
                .zIndex(35)
            }

            // Layer 2: Driven Overlay Host (Drawer stays mounted until slide-out completes; Dialog runs 150ms scale-out!)
            if let drawer = presentedDrawer {
                drawerView(for: drawer)
                    .zIndex(40)
            }
        }
        // Layer 1.8: Stage 5 6-Step Interactive HUD Tour using live AnchorPreference exact bounds!
        .overlayPreferenceValue(TourSpotlightAnchorKey.self) { anchors in
            if tourStep != nil && activeDrawer == nil && presentedDrawer == nil && !showsPreflight {
                FirstUseTourOverlay(
                    step: $tourStep,
                    anchors: anchors,
                    isAlreadyGuarded: isGuarded,
                    globeDragged: tourGlobeDragged,
                    faultPreviewActive: tourFaultPreview,
                    onRehearsalSlideProgress: { tourSlideProgress = $0 },
                    onToggleFaultPreview: { toggleTourFaultPreview() },
                    onFinish: {
                        firstUseTourCompleted = true
                        tourFaultPreview = false
                        tourSlideProgress = 0
                    }
                )
                .transition(.opacity)
            }
        }
        // Layer 3: 1:1 `glass-toast.tsx` Dynamic Island Presenter (ARRIVE spring + LEAVE in-place blur/scale dissolve)
        .overlay(alignment: .top) {
            let hasAlert = !live.connectionError.isEmpty || !live.error.isEmpty
            let activeMessage = hasAlert
                ? readableReason(live.connectionError.isEmpty ? live.error : live.connectionError)
                : live.toastMessage
            LiquidToastPresenter(
                message: activeMessage,
                isAlert: hasAlert,
                canDismiss: !hasAlert || live.connectionError.isEmpty,
                topPadding: 52,
                rippleTrigger: toastRippleTrigger,
                rippleTint: hasAlert ? Color.orange : theme.accent,
                onDismiss: {
                    if hasAlert {
                        if live.connectionError.isEmpty { live.error = "" }
                    } else {
                        live.toastMessage = ""
                    }
                },
                onHover: { inside in
                    if !hasAlert { live.holdToast(inside) }
                }
            )
            .zIndex(70)
        }
        .floatingTipLayer()
        .background(WindowOcclusionObserver(isVisible: $windowVisible))
        .overlay(LiquidPopupHostOverlay(controller: popupController))
        .coordinateSpace(name: "liquidPopupSpace")
        .environment(\.liquidPopupController, popupController)
        .environment(\.guardMotion, motion)
        .environment(\.guardWindowVisible, windowVisible)
        .environment(\.flightDeckTheme, theme)
        .environment(\.colorScheme, .dark)
        .frame(width: GuardTokens.podWidth, height: GuardTokens.podHeight)
        .animation(motion ? GuardTokens.smooth : nil, value: themeID)
        .overlay {
            // Ceremonial GlassSweep prismatic refraction wave on GUARDED lock-in & theme changes
            LiquidGlassSweepOverlay(
                trigger: glassSweepTrigger,
                primary: theme.accent,
                secondary: theme.atmosphere
            )
        }
        .onChange(of: themeID) { _, _ in
            if motion { glassSweepTrigger += 1 }
        }
        .onChange(of: live.toastMessage) { prev, next in
            if !next.isEmpty && next != prev { triggerToastGather() }
        }
        .onChange(of: live.error) { prev, next in
            if !next.isEmpty && next != prev { triggerToastGather() }
        }
        .onAppear {
            if let preview = previewTourStep, tourStep == nil {
                tourStep = preview
                launched = true
                return
            }
            guard !launched else { return }
            if motion {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 35_000_000)
                    withAnimation(GuardTokens.smooth) { launched = true }
                }
            } else {
                launched = true
            }
        }
        .task {
            await live.refresh()
            live.refreshPreflight()
            if live.phase == "PAUSED" && live.configurable && live.catalog == nil {
                live.loadCatalog()
            }
            startTourIfFirstUse()
        }
        .onChange(of: showsPreflight) { wasShowing, showing in
            if wasShowing && !showing {
                startTourIfFirstUse()
            }
        }
        .onChange(of: tourStep) { _, newStep in
            if newStep != .pauseAndFailClosed {
                if tourFaultPreview { tourFaultPreview = false }
                if tourSlideProgress != 0 { tourSlideProgress = 0 }
            }
        }
        .onChange(of: live.phase) { oldPhase, newPhase in
            modeFlashTrigger += 1
            // After a check, the stamp waits for the step ribbon to finish (see onChange of isStarting).
            if newPhase == "GUARDED" && oldPhase != "GUARDED" && !isStarting && !startRibbonHeld {
                celebrateLockIn()
            } else if ["BLOCKED", "COOLDOWN", "ERROR"].contains(newPhase) && oldPhase != newPhase {
                GuardSoundEngine.alertPulse()
            }
        }
        .onChange(of: isStarting, initial: true) { wasStarting, starting in
            if starting { startRibbonHeld = true; return }
            guard wasStarting else { return }
            guard live.phase == "GUARDED", motion else {
                withAnimation(motion ? GuardTokens.smooth : nil) { startRibbonHeld = false }
                if live.phase == "GUARDED" { celebrateLockIn() }
                return
            }
            finishingSteps = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(StartProgress.finishDuration * 1_000_000_000))
                withAnimation(GuardTokens.smooth) { finishingSteps = false; startRibbonHeld = false }
                celebrateLockIn()
            }
        }
        .onChange(of: live.confirmStart) { _, show in
            if show {
                live.confirmStart = false
                openDrawer(.confirmArm)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .guardCommandPalette)) { _ in
            guard !showsPreflight else { return }
            if activeDrawer == .commandPalette {
                closeDrawer()
            } else {
                openDrawer(.commandPalette)
            }
        }
        .onChange(of: live.drawerRequest, initial: true) { _, request in
            guard let request else { return }
            live.drawerRequest = nil
            guard !showsPreflight else { return }
            openDrawer(request)
        }
        .onChange(of: live.closeDrawerRequest) { _, _ in
            guard activeDrawer != nil else { return }
            closeDrawer()
        }
        .onChange(of: live.page) { _, newPage in
            switch newPage {
            case .protection:
                if activeDrawer == .route || activeDrawer == .apps || activeDrawer == .activity || activeDrawer == .pickApps || activeDrawer == .savePreset {
                    withAnimation(motion ? GuardTokens.snappy : nil) { activeDrawer = nil }
                } else if case .pickNode = activeDrawer {
                    withAnimation(motion ? GuardTokens.snappy : nil) { activeDrawer = nil }
                }
            case .routes:
                if case .pickNode = activeDrawer { break }
                if activeDrawer != .savePreset {
                    withAnimation(motion ? GuardTokens.snappy : nil) { activeDrawer = .route }
                }
            case .applications:
                if activeDrawer != .pickApps {
                    withAnimation(motion ? GuardTokens.snappy : nil) { activeDrawer = .apps }
                }
            case .activity:
                withAnimation(motion ? GuardTokens.snappy : nil) { activeDrawer = .activity }
            }
        }
        .task(id: "\(live.searchRequest)-\(live.editingLocked)-\(live.catalog != nil)") {
            guard live.searchRequest > 0 else { return }
            if !live.editingLocked && live.catalog != nil {
                live.searchRequest = 0
                morphDrawer(.pickNode(.front))
            } else {
                openDrawer(.route)
            }
        }
        .onChange(of: live.showReview, initial: true) { _, show in
            if show {
                guard !showsPreflight else { return }
                if activeDrawer != .reviewCandidate {
                    if activeDrawer == .settings || activeDrawer == .health || activeDrawer == .activity {
                        live.showToast("出口核验已完成，请前往双跳线路确认保存")
                        return
                    }
                    if activeDrawer == .route || activeDrawer == .apps {
                        reviewReturnDrawer = activeDrawer
                    } else {
                        reviewReturnDrawer = nil
                    }
                    morphDrawer(.reviewCandidate)
                }
            } else if activeDrawer == .reviewCandidate {
                if let ret = reviewReturnDrawer, live.dirty || live.candidateState == "idle" && live.notice != "配置已保存" {
                    reviewReturnDrawer = nil
                    morphDrawer(ret)
                } else {
                    reviewReturnDrawer = nil
                    closeDrawer()
                }
            }
        }
    }

    // MARK: - First-Class Perforated Boarding Pass

    private var boardingPassSection: some View {
        let passShape = BoardingPassShape(cornerRadius: 20, notchY: 88, notchRadius: 7.5)
        return GeometryReader { geo in
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                // Band 1: Route Header (HKG ✈ LAX) — exact 82pt height so semicircular notches align dead-center on PerforationSeam!
                HStack(alignment: .center, spacing: 4) {
                    // Entry Airport (HOP 01) — Interactive Airport Card + Solari 3D Flip
                    Button {
                        jumpToHop(.front)
                    } label: {
                        let frontProto = GuardGeoEngine.shortProtocolLabel(frontNode?.kind)
                        let sameCountryHop = entryGeo != nil && entryGeo?.iso == exitGeo?.iso
                        let frontCode = GuardGeoEngine.smartHopHeadline(iso: entryGeo?.iso, displayName: frontDisplayName, sameCountry: sameCountryHop)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(frontProto.map { "前置 · \($0)" } ?? "前置节点")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.46))
                            SolariFlapCode(code: frontCode, fontSize: frontCode.count >= 6 ? 19 : (frontCode.count >= 4 ? 22 : 27))
                            HStack(spacing: 5) {
                                if let entryGeo { CountryFlagBadge(iso: entryGeo.iso, width: 15, height: 10) }
                                Text(GuardGeoEngine.stripLeadingFlagEmoji(frontDisplayName))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.64))
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 5)
                        .padding(.horizontal, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(AirportCardButtonStyle())
                    .help("前置节点：\(GuardGeoEngine.stripLeadingFlagEmoji(frontDisplayName)) · 点击查看或更换")

                    // Center: approximate distance (Mac's time zone to the exit country) + preset arrows + shield
                    VStack(spacing: 5) {
                        if let o = GuardGeoEngine.localOrigin(), let e = GuardGeoEngine.hopPositions(entry: entryGeo, exit: exitGeo).exit {
                            Text("≈ " + (Int((GuardGeoEngine.distanceKM((o.lon, o.lat), e) / 100).rounded()) * 100).formatted(.number) + " KM")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .tracking(0.6)
                                .foregroundStyle(passAccentColor)
                                .help("按本机时区与出口国家估算的直线距离")
                        }
                        HStack(spacing: 4) {
                            if canCyclePresets {
                                Button { cyclePreset(-1) } label: {
                                    Image(systemName: "chevron.left")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.62))
                                        .frame(width: 22, height: 22)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("切换到上一收藏方案")
                                .help("切换到上一收藏方案")
                            }

                            Button { onJetOrModeTap() } label: {
                                Image(systemName: emergency ? "exclamationmark.shield.fill" : (isLocked ? "lock.shield.fill" : (isSleep ? "moon.zzz.fill" : (isGuarded ? "lock.shield.fill" : "shield.lefthalf.filled"))))
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(passAccentColor)
                                    .shadow(color: passAccentColor.opacity(isGuarded || emergency || isLocked ? 0.56 : 0.24), radius: 6)
                                    .contentTransition(motion ? .symbolEffect(.replace) : .identity)
                                    .scaleEffect(jetBanking ? 1.14 : 1.0)
                                    .frame(width: 33, height: 33)
                                    .background {
                                        ZStack {
                                            Circle().fill(Color.white.opacity(0.075))
                                            Circle().fill(
                                                LinearGradient(
                                                    colors: [Color.white.opacity(0.24), Color.white.opacity(0.02), passAccentColor.opacity(0.10)],
                                                    startPoint: .topLeading,
                                                    endPoint: .bottomTrailing
                                                )
                                            )
                                        }
                                    }
                                    .overlay(
                                        LiquidFresnelRim(
                                            shape: Circle(),
                                            tint: (emergency || isLocked) ? passAccentColor : .white,
                                            intensity: isGuarded || emergency || isLocked ? 1.05 : 0.78,
                                            chromatic: emergency || isLocked,
                                            lineWidth: 0.9
                                        )
                                    )
                                    .shadow(color: passAccentColor.opacity(isGuarded || emergency ? 0.22 : 0.08), radius: 6, y: 2)
                            }
                            .buttonStyle(CockpitKeyPressStyle())
                            .accessibilityLabel(isGuarded ? "立即复检全部防护" : "检查并启动线路保护")
                            .help(isGuarded ? "点击立即复检全部防护" : "点击检查并启动线路保护")

                            if canCyclePresets {
                                Button { cyclePreset(1) } label: {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.62))
                                        .frame(width: 22, height: 22)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("切换到下一收藏方案")
                                .help("切换到下一收藏方案")
                            }
                        }
                    }

                    // Exit Airport (HOP 02) — Interactive Airport Card + Solari 3D Flip
                    Button {
                        jumpToHop(.landing)
                    } label: {
                        let exitProto = GuardGeoEngine.shortProtocolLabel(landingNode?.kind)
                        let sameCountryHop = entryGeo != nil && entryGeo?.iso == exitGeo?.iso
                        let exitCode = GuardGeoEngine.smartHopHeadline(iso: exitGeo?.iso, displayName: landingDisplayName, sameCountry: sameCountryHop)
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(exitProto.map { "落地 · \($0)" } ?? "落地节点")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(passAccentColor)
                            SolariFlapCode(code: exitCode, fontSize: exitCode.count >= 6 ? 19 : (exitCode.count >= 4 ? 22 : 27))
                            HStack(spacing: 5) {
                                if let exitGeo { CountryFlagBadge(iso: exitGeo.iso, width: 15, height: 10) }
                                Text(GuardGeoEngine.stripLeadingFlagEmoji(landingDisplayName))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.64))
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.vertical, 5)
                        .padding(.horizontal, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(AirportCardButtonStyle())
                    .help("落地节点：\(GuardGeoEngine.stripLeadingFlagEmoji(landingDisplayName)) · 点击查看或更换")
                }
                .padding(.horizontal, 14)
                .frame(height: 82)
                .opacity(launched ? 1 : 0)
                .offset(y: launched ? 0 : 7)
                .animation(motion ? GuardTokens.snappy.delay(0.04) : nil, value: launched)

                // Perforated Ticket Seam + Micro Barcode (centered at y = 82 + 6 = 88pt!)
                PerforationSeam(tear: max(holdReleaseProgress, tourSlideProgress))
                    .frame(height: 12)

                VStack(spacing: 0) {
                // Band 2: Telemetry Grid (IPv4 + Exit Solar + UID Lock)
                HStack(alignment: .top, spacing: 8) {
                    FlightDeckIPRow(
                        ip: live.snapshot?.expectedIP,
                        privacyMode: $privacyMode,
                        onCopy: { live.copyExitIP() }
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)

                    TimelineView(.periodic(from: .now, by: 30)) { tl in
                        let duration = live.protectedDurationText(at: tl.date)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("已保护")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.46))
                            Text(duration ?? "--")
                                .font(.system(size: 13, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(duration == nil ? .white.opacity(0.38) : .white.opacity(0.92))
                                .lineLimit(1)
                                .rollingNumber(duration, motion: motion)
                        }
                    }
                    .frame(width: 96, alignment: .leading)

                    Button {
                        openDrawer(.health)
                    } label: {
                        VStack(alignment: .trailing, spacing: 4) {
                            Text("出口锁定")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.46))
                            HStack(spacing: 4) {
                                Image(systemName: isGuarded ? "lock.fill" : (isLocked ? "lock.shield" : "lock.open"))
                                    .font(.system(size: 10, weight: .semibold))
                                LiquidGlassSwapText(
                                    isGuarded ? "已生效" : (isLocked ? "已拦截" : "未生效"),
                                    font: .system(size: 13, weight: .semibold),
                                    color: isGuarded ? theme.accent : (isLocked ? Color.orange : .white.opacity(0.68))
                                )
                            }
                            .foregroundStyle(isGuarded ? theme.accent : (isLocked ? Color.orange : .white.opacity(0.68)))
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(AirportCardButtonStyle())
                    .help("受保护目标只能走固定出口，其余应用保留原\(live.activeProxyName)分流 · 点击查看自检")
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 8)
                .opacity(launched ? 1 : 0)
                .offset(y: launched ? 0 : 7)
                .animation(motion ? GuardTokens.snappy.delay(0.08) : nil, value: launched)

                // Band 3: Airy Unboxed Protected Targets Strip + Full-Capsule Cockpit Awake Key
                VStack(spacing: 0) {
                    HairlineDivider()
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                    HStack(spacing: 10) {
                        Button { openDrawer(.apps) } label: {
                            HStack(spacing: 9) {
                                if live.selectedApplications.isEmpty {
                                    Image(systemName: "app.badge.plus")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.45))
                                        .frame(width: 26, height: 26)
                                } else {
                                    OverlappingAppStack(apps: live.selectedApplications, guarded: isGuarded, chipSize: 23)
                                }
                                VStack(alignment: .leading, spacing: 1.5) {
                                    HStack(spacing: 4) {
                                        Text("\(live.selectedApplications.count) 项受保护")
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .monospacedDigit()
                                            .foregroundStyle(.white.opacity(0.94))
                                        if live.companionTotalCount > 0 {
                                            Text("+\(live.companionTotalCount) 辅助程序")
                                                .font(.system(size: 10, weight: .medium))
                                                .monospacedDigit()
                                                .foregroundStyle(.white.opacity(0.42))
                                        }
                                    }
                                    HStack(spacing: 3) {
                                        let namesPreview = protectedTargetsSubtitle
                                        Text(namesPreview)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.white.opacity(appsStripHovered ? 0.80 : 0.52))
                                            .lineLimit(1)
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(.white.opacity(appsStripHovered ? 0.72 : 0.36))
                                            .offset(x: appsStripHovered && motion ? 2.5 : 0)
                                    }
                                }
                                Spacer(minLength: 2)
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 6)
                            .background(appsStripHovered ? Color.white.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .onHover { inside in
                            withAnimation(motion ? GuardTokens.tap : nil) { appsStripHovered = inside }
                        }
                        .help("管理受保护应用与原生 CLI")

                        CockpitAwakeKey(
                            isOn: live.snapshot?.keepAwake == true,
                            isGuarded: isGuarded,
                            disabled: !live.connected || live.showsBusy
                        ) {
                            live.setKeepAwake(!(live.snapshot?.keepAwake == true))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                }
                .opacity(launched ? 1 : 0)
                .offset(y: launched ? 0 : 7)
                .animation(motion ? GuardTokens.snappy.delay(0.12) : nil, value: launched)
                }
                .tourSpotlightTarget(.privacyAndAwake)
                }
                .tourSpotlightTarget(.routesAndApps)

                // Contextual Ribbon (Takeoff 3-Step / Recovery / Start Block / Unsaved Draft — Zero Overflow!)
                contextualRibbon
                    .padding(.horizontal, 13)
                    .padding(.top, 7)

                Spacer(minLength: 6)

                // Band 4: Master Switch (Slide-to-pause / Takeoff CTA / Locked Unlock)
                HStack(spacing: 8) {
                    FlightDeckMasterSwitch(
                        phase: live.phase,
                        isStarting: isStarting,
                        busy: live.showsBusy,
                        canArm: live.canArm,
                        canPause: live.canPause,
                        connected: live.connected,
                        startTitle: live.startButtonTitle,
                        onArm: {
                            if tourStep == .armProtection {
                                firstUseTourCompleted = true
                                tourFaultPreview = false
                                var noAnim = Transaction()
                                noAnim.disablesAnimations = true
                                withTransaction(noAnim) { tourStep = nil }
                            }
                            live.requestArm()
                        },
                        onPause: { live.perform("pause") },
                        onReconnect: { Task { await live.refresh() } },
                        onReleaseProgress: { holdReleaseProgress = $0 },
                        pausing: live.operation == "pause",
                        finishingSuccess: finishingSteps
                    )
                    if isLocked && live.canPause {
                        Button {
                            GuardHaptics.tap()
                            openDrawer(.confirmPause)
                        } label: {
                            Text("解锁暂停")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 13)
                                .frame(height: 46)
                                .background(Color.white.opacity(0.085), in: Capsule())
                                .overlay(
                                    LiquidFresnelRim(shape: Capsule(), tint: .white, intensity: 0.72, chromatic: false, lineWidth: 0.85)
                                )
                        }
                        .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: .white, wobbleScale: 0.85, pullEnabled: true))
                        .help("解除受保护应用的启动锁定并回到待命状态")
                    } else if isStarting && live.canPause {
                        Button {
                            GuardHaptics.tap()
                            live.perform("pause")
                        } label: {
                            Text(live.operation == "pause" ? "暂停中…" : "取消")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 14)
                                .frame(height: 46)
                                .background(Color.white.opacity(0.085), in: Capsule())
                                .overlay(
                                    LiquidFresnelRim(shape: Capsule(), tint: .white, intensity: 0.72, chromatic: false, lineWidth: 0.85)
                                )
                        }
                        .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: .white, wobbleScale: 0.85, pullEnabled: true))
                        .disabled(live.operation == "pause")
                        .help("中止当前自检或唤醒复检并暂停保护")
                    }
                }
                .tourSpotlightTarget(.masterSwitch)
                .padding(.horizontal, 13)
                .padding(.bottom, 12)
                .opacity(launched ? 1 : 0)
                .offset(y: launched ? 0 : 7)
                .animation(motion ? GuardTokens.snappy.delay(0.16) : nil, value: launched)
            }
            .background {
                ZStack {
                    LiquidVisualEffectBackdrop(material: .hudWindow, blendingMode: .withinWindow)
                    LinearGradient(
                        colors: [theme.passTop.opacity(0.68), theme.passBottom.opacity(0.79)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    // Curved smoked-glass dome sheen catching the overhead globe light
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.12),
                            Color.white.opacity(0.025),
                            .clear,
                            passAccentColor.opacity(isGuarded || emergency || isLocked ? 0.085 : 0.025),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .clipShape(passShape)
            .overlay(
                // Foreground pointer-tracking holographic foil sheen: never drops hover over child buttons
                // and glides seamlessly across RecoveryPanel ("故障处理与恢复") and every sub-panel!
                BoardingPassFoilOverlay(
                    foil: emergency ? theme.danger.opacity(0.18) : (isLocked ? Color.orange.opacity(0.17) : (isSleep ? Color(red: 0.49, green: 0.83, blue: 0.99).opacity(0.17) : theme.foil)),
                    enabled: activeDrawer == nil && tourStep == nil && !showsPreflight
                )
                .clipShape(passShape)
            )
            .overlay(
                // Top Specular Crystal Ridge
                LinearGradient(colors: [.clear, .white.opacity(0.42), .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(height: 1)
                    .padding(.horizontal, 20),
                alignment: .top
            )
            .overlay(
                LiquidFresnelRim(
                    shape: passShape,
                    tint: emergency ? theme.danger : (isLocked ? Color.orange : .white),
                    intensity: emergency || isLocked ? 1.12 : 0.94,
                    chromatic: emergency || isLocked,
                    lineWidth: 0.95
                )
            )
            .overlay(
                BoardingPassBorderSweep(trigger: borderSweepTrigger, notchY: 88)
            )
            .shadow(color: emergency ? theme.danger.opacity(0.20) : .clear, radius: 20, y: 6)
            .shadow(color: .black.opacity(0.58), radius: 24, y: 12)
        }
    }

    private func celebrateLockIn() {
        borderSweepTrigger += 1
        glassSweepTrigger += 1
        pingTrigger += 1
        GuardSoundEngine.lockConfirm()
    }

    /// Outward pure-refraction toast crest ripple (matches `glass-gather.ts` without shifting/shrinking the whole cockpit).
    private func triggerToastGather() {
        guard motion else { return }
        toastRippleTrigger += 1
    }

    private func toggleTourFaultPreview() {
        if tourFaultPreview {
            GuardHaptics.tap()
            GuardSoundEngine.tick()
            withAnimation(motion ? GuardTokens.smooth : nil) { tourFaultPreview = false }
            return
        }
        GuardHaptics.reject()
        GuardSoundEngine.alertPulse()
        withAnimation(motion ? GuardTokens.smooth : nil) { tourFaultPreview = true }
        guard motion else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if tourFaultPreview {
                withAnimation(GuardTokens.smooth) { tourFaultPreview = false }
            }
        }
    }

    private func startTourIfFirstUse() {
        guard !firstUseTourCompleted, !showsPreflight, live.connected,
              live.phase == "PAUSED", activeDrawer == nil, tourStep == nil else { return }
        tourGlobeDragged = false
        tourFaultPreview = false
        withAnimation(motion ? GuardTokens.smooth : nil) { tourStep = .routeGlobe }
    }

    @ViewBuilder
    private var contextualRibbon: some View {
        if showsRecoveryPanel {
            RecoveryPanel(live: live)
                .transition(.opacity.combined(with: .move(edge: .top)))
        } else if isStarting || startRibbonHeld {
            StartProgress(live: live, finished: finishingSteps)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color(red: 0.14, green: 0.148, blue: 0.165).opacity(0.54), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(LiquidFresnelRim(shape: RoundedRectangle(cornerRadius: 12, style: .continuous), tint: .white, intensity: 0.66, chromatic: false, lineWidth: 0.8))
                .transition(.opacity.combined(with: .move(edge: .top)))
        } else if live.phase == "PAUSED" && live.dirty && live.candidateState != "ready" {
            HStack(spacing: 8) {
                Image(systemName: "pencil.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Text("有未保存的线路或目标修改")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                Spacer()
                Button("去检查") { openDrawer(.route) }
                    .buttonStyle(GlassSecondaryButtonStyle(compact: true))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(red: 0.14, green: 0.148, blue: 0.165).opacity(0.56), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(LiquidFresnelRim(shape: RoundedRectangle(cornerRadius: 12, style: .continuous), tint: .white, intensity: 0.66, chromatic: false, lineWidth: 0.8))
        } else if live.connected && !live.dailyReady && LiveStore.hasBundledBackendInstaller {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Text(live.backendInstallError.isEmpty ? (live.phase == "PAUSED" ? "后台版本待更新" : "请先暂停保护再更新后台") : live.backendInstallError)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(live.backendInstallError.isEmpty ? .white.opacity(0.88) : theme.danger)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button(live.installingBackend ? "更新中…" : "更新后台") {
                    GuardHaptics.confirm()
                    GuardSoundEngine.tick()
                    live.installOrUpgradeBackend()
                }
                .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                .disabled(live.installingBackend || live.phase != "PAUSED")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7.5)
            .background(Color(red: 0.14, green: 0.148, blue: 0.165).opacity(0.56), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(LiquidFresnelRim(shape: RoundedRectangle(cornerRadius: 12, style: .continuous), tint: .white, intensity: 0.66, chromatic: false, lineWidth: 0.8))
        } else if ["PAUSED", "ORDINARY_LOCKED"].contains(live.phase), let reason = live.startBlockReason {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                Text(reason)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.84))
                    .lineLimit(2)
                Spacer(minLength: 2)
                if live.candidateState == "ready" {
                    Button("去确认 →") {
                        live.showReview = true
                    }
                    .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7.5)
            .background(Color(red: 0.14, green: 0.148, blue: 0.165).opacity(0.56), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(LiquidFresnelRim(shape: RoundedRectangle(cornerRadius: 12, style: .continuous), tint: .white, intensity: 0.66, chromatic: false, lineWidth: 0.8))
        }
    }

    private var protectedTargetsSubtitle: String {
        let apps = live.selectedApplications
        guard !apps.isEmpty else { return "点击添加受保护应用或 CLI" }
        let desktopCount = apps.filter { !$0.isCLI }.count
        let cliCount = apps.filter(\.isCLI).count
        var labels: [String] = []
        for item in apps {
            let label = item.isCLI ? "\(item.name) CLI" : item.name
            if !labels.contains(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) {
                labels.append(label)
            }
        }
        if labels.count <= 2 {
            return labels.joined(separator: " · ")
        }
        if desktopCount > 0 && cliCount > 0 {
            return "\(desktopCount) 款应用 · \(cliCount) 项 CLI"
        }
        return labels.prefix(2).joined(separator: " · ") + " 等 \(apps.count) 项"
    }

    private func onJetOrModeTap() {
        GuardHaptics.confirm()
        GuardSoundEngine.tick()
        if motion {
            withAnimation(GuardTokens.tactile) { jetBanking = true }
            Task {
                try? await Task.sleep(nanoseconds: 320_000_000)
                withAnimation(GuardTokens.snappy) { jetBanking = false }
            }
        }
        if isGuarded {
            guard !live.busy else { return }
            pingTrigger += 1
            modeFlashTrigger += 1
            live.perform("recheck")
        } else if live.canArm {
            live.requestArm()
        } else {
            openDrawer(.route)
        }
    }

    private func cyclePreset(_ delta: Int) {
        guard let chosen = live.cycleDraftPreset(delta) else { return }
        GuardHaptics.levelChange()
        GuardSoundEngine.flap()
        modeFlashTrigger += 1
        live.showToast("已载入方案「\(chosen.name)」· 请检查确认")
    }

    private func jumpToHop(_ role: RouteRole) {
        if live.phase == "PAUSED" && !live.editingLocked && live.catalog != nil {
            morphDrawer(.pickNode(role))
        } else {
            openDrawer(.route)
        }
    }

    private func isCenteredDialog(_ drawer: SanctuaryDrawer) -> Bool {
        drawer == .confirmArm || drawer == .confirmPause || drawer == .savePreset
    }

    private func navRank(for drawer: SanctuaryDrawer) -> Int {
        switch drawer {
        case .pickNode, .pickApps, .savePreset, .reviewCandidate: return 1
        default: return 0
        }
    }

    private func syncPageForDrawer(_ drawer: SanctuaryDrawer) {
        switch drawer {
        case .route, .pickNode, .savePreset:
            if live.page != .routes { live.page = .routes }
        case .apps, .pickApps:
            if live.page != .applications { live.page = .applications }
        case .activity:
            if live.page != .activity { live.page = .activity }
            live.markFaultsSeen()
        case .health, .settings, .confirmArm, .reviewCandidate, .commandPalette, .confirmPause:
            break
        }
    }

    private func morphDrawer(_ drawer: SanctuaryDrawer) {
        drawerCloseTask?.cancel()
        drawerCloseTask = nil
        let previous = presentedDrawer
        let isFreshOpen = (previous == nil || !drawerPresented)
        let isDialog = isCenteredDialog(drawer)

        if let prev = previous {
            let delta = navRank(for: drawer) - navRank(for: prev)
            drawerNavDirection = delta > 0 ? 1 : (delta < 0 ? -1 : 0)
        } else {
            drawerNavDirection = 0
        }

        if isFreshOpen {
            var noAnim = Transaction()
            noAnim.disablesAnimations = true
            withTransaction(noAnim) {
                drawerDragProgress = 0
                activeDrawer = drawer
                presentedDrawer = drawer
                drawerPresented = false
            }
            syncPageForDrawer(drawer)
            guard motion else {
                drawerPresented = true
                return
            }
            Task { @MainActor in
                await Task.yield()
                guard presentedDrawer == drawer else { return }
                let openAnim: Animation = isDialog
                    ? .interpolatingSpring(mass: 1.0, stiffness: 256.0, damping: 18.5)
                    : .spring(response: 0.36, dampingFraction: 0.86)
                withAnimation(openAnim) {
                    drawerPresented = true
                }
            }
        } else {
            let morphAnim: Animation? = motion
                ? (isDialog ? .interpolatingSpring(mass: 1.0, stiffness: 256.0, damping: 18.5) : GuardTokens.snappy)
                : nil
            withAnimation(morphAnim) {
                drawerDragProgress = 0
                activeDrawer = drawer
                presentedDrawer = drawer
                drawerPresented = true
            }
            syncPageForDrawer(drawer)
        }
    }

    private func openDrawer(_ drawer: SanctuaryDrawer) {
        if activeDrawer == nil {
            GuardHaptics.tap()
            GuardSoundEngine.drawerTick()
        }
        morphDrawer(drawer)
        if (drawer == .route || drawer == .apps || drawer == .pickApps) && live.catalog == nil {
            live.loadCatalog()
        }
    }

    private func closeDrawer() {
        popupController.dismiss()
        guard let closing = presentedDrawer ?? activeDrawer else { return }
        if activeDrawer != nil {
            GuardHaptics.tap()
            GuardSoundEngine.drawerTick()
        }
        drawerCloseTask?.cancel()
        let wasReview = (closing == .reviewCandidate)
        let isDialog = isCenteredDialog(closing)
        activeDrawer = nil

        guard motion else {
            drawerPresented = false
            presentedDrawer = nil
            drawerDragProgress = 0
            if wasReview { live.showReview = false }
            if live.page != .protection { live.page = .protection }
            return
        }

        // Single clean exit animation — zero NSView teardown or LiveStore publish until exit finishes!
        let closeAnim: Animation = isDialog
            ? .timingCurve(0.23, 1.0, 0.32, 1.0, duration: 0.15)
            : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)
        withAnimation(closeAnim) {
            drawerPresented = false
        }
        let teardownDelayNs: UInt64 = isDialog ? 175_000_000 : 260_000_000
        drawerCloseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: teardownDelayNs)
            guard !Task.isCancelled, !drawerPresented else { return }
            var noAnim = Transaction()
            noAnim.disablesAnimations = true
            withTransaction(noAnim) {
                presentedDrawer = nil
                drawerDragProgress = 0
                if wasReview { live.showReview = false }
                if live.page != .protection { live.page = .protection }
            }
        }
    }

    /// TRUE Family Persistent Drawer: ONE single persistent shell whose height morphs elastically in place while inner views cross-slide!
    private func drawerTitle(for drawer: SanctuaryDrawer) -> String {
        switch drawer {
        case .route: return "双跳线路与方案"
        case .pickNode(let role): return "选择\(role.rawValue)节点"
        case .savePreset: return "收藏当前方案"
        case .apps: return "受保护应用与 CLI"
        case .pickApps: return "选择受保护目标"
        case .health: return "防护自检"
        case .activity: return "活动与故障记录"
        case .settings: return "偏好设置"
        case .confirmArm: return "启用前核对"
        case .reviewCandidate: return "确认出口"
        case .commandPalette: return "快捷指令"
        case .confirmPause: return "暂停保护"
        }
    }

    private func drawerBadge(for drawer: SanctuaryDrawer) -> (text: String?, tint: Color) {
        switch drawer {
        case .route:
            return (live.dirty ? "未保存" : nil, .orange)
        case .apps:
            let count = live.initializedDraft ? live.draftApplications.count : live.selectedApplications.count
            return ("\(count) 项", .secondary)
        case .health:
            if live.failedChecksCount > 0 {
                return ("\(live.failedChecksCount) 项异常", .red)
            }
            switch live.phase {
            case "GUARDED":
                return ("\(live.passedChecksCount)/\(live.totalChecksCount)", theme.accent)
            case "PAUSED":
                return ("已暂停", .secondary)
            case "BLOCKED", "COOLDOWN", "ERROR":
                return ("故障阻断", .red)
            case "SLEEP_HOLD":
                return ("已冻结", .orange)
            case "ORDINARY_LOCKED":
                return ("应用已锁定", .orange)
            case "CHECKING", "BROWSER_CHECKING", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING":
                return ("检查中", .orange)
            default:
                return ("未核实", .secondary)
            }
        case .activity:
            // History is neutral; only a fault happening now is coloured.
            let faults = live.snapshot?.faultHistoryCount ?? 0
            return (faults > 0 ? "历史故障 \(faults) 次" : nil, emergency ? .orange : .secondary)
        case .confirmArm:
            return ("\(entryGeo?.iso ?? "--") → \(exitGeo?.iso ?? "--")", theme.accent)
        case .reviewCandidate:
            if live.operation == "configuration-commit" || live.showsBusy {
                return ("正在保存", theme.accent)
            }
            return (live.canCommit ? "待确认" : "已失效", live.canCommit ? theme.accent : .orange)
        case .commandPalette:
            return ("⌘K", .secondary)
        default:
            return (nil, .secondary)
        }
    }

    private func drawerHeight(for drawer: SanctuaryDrawer) -> CGFloat {
        switch drawer {
        case .route, .apps: return 475
        case .pickNode, .pickApps: return 560
        case .savePreset: return 308
        case .health, .activity: return 525
        case .settings: return settingsTab == 2 ? 356 : (settingsTab == 0 ? 545 : 468)
        case .confirmArm: return 252
        case .reviewCandidate: return 388
        case .commandPalette: return 460
        case .confirmPause: return 214
        }
    }

    private func drawerBackAction(for drawer: SanctuaryDrawer) -> (() -> Void)? {
        switch drawer {
        case .pickNode, .savePreset: return { morphDrawer(.route) }
        case .pickApps: return { morphDrawer(.apps) }
        case .reviewCandidate:
            if let ret = reviewReturnDrawer {
                return {
                    live.showReview = false
                    morphDrawer(ret)
                }
            }
            return nil
        default: return nil
        }
    }

    @ViewBuilder
    private func drawerView(for drawer: SanctuaryDrawer) -> some View {
        let badge = drawerBadge(for: drawer)
        // Lightweight confirmations & quick-save float as centered pure-neutral `GlassDialog` modals!
        if isCenteredDialog(drawer) {
            LiquidGlassDialogOverlay(
                title: drawerTitle(for: drawer),
                badgeText: badge.text,
                badgeTint: badge.tint,
                isPresented: drawerPresented,
                onBack: drawerBackAction(for: drawer),
                escapeOnClose: drawer == .savePreset,
                onClose: closeDrawer
            ) {
                switch drawer {
                case .confirmArm:
                    PreFlightConfirmDrawerBody(
                        live: live,
                        entry: entryGeo,
                        exit: exitGeo,
                        frontName: GuardGeoEngine.stripLeadingFlagEmoji(frontDisplayName),
                        landingName: GuardGeoEngine.stripLeadingFlagEmoji(landingDisplayName),
                        onCancel: closeDrawer,
                        onConfirm: {
                            GuardHaptics.confirm()
                            closeDrawer()
                            live.perform("arm")
                        }
                    )
                    .fixedSize(horizontal: false, vertical: true)
                case .confirmPause:
                    VStack(alignment: .leading, spacing: 16) {
                        Text(live.phase == "ORDINARY_LOCKED"
                             ? "解除受保护应用的启动锁定并回到待命状态，之后应用将沿用当前\(live.activeProxyName)分流。"
                             : "暂停后受保护应用恢复沿用原\(live.activeProxyName)分流，不再锁定固定出口。")
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.86))
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 10) {
                            Button("取消", action: closeDrawer)
                                .buttonStyle(GlassSecondaryButtonStyle(fullWidth: true))
                                .keyboardShortcut(.cancelAction)
                            Button("暂停保护") {
                                closeDrawer()
                                live.perform("pause")
                            }
                            .buttonStyle(GlassSecondaryButtonStyle(fullWidth: true, caution: true))
                            .keyboardShortcut(.defaultAction)
                            .disabled(!live.canPause)
                        }
                    }
                    .padding(16)
                    .fixedSize(horizontal: false, vertical: true)
                case .savePreset:
                    SavePresetDrawerBody(live: live, onDone: { morphDrawer(.route) })
                        .fixedSize(horizontal: false, vertical: true)
                default:
                    EmptyView()
                }
            }
        } else {
        FamilyDrawerOverlay(
            title: drawerTitle(for: drawer),
            badgeText: badge.text,
            badgeTint: badge.tint,
            drawerHeight: drawerHeight(for: drawer),
            isPresented: drawerPresented,
            onBack: drawerBackAction(for: drawer),
            trailingActionTitle: drawer == .health && isGuarded ? (live.operation == "recheck" ? "复检中…" : "立即复检") : nil,
            trailingActionDisabled: live.showsBusy,
            onTrailingAction: drawer == .health ? {
                pingTrigger += 1
                live.perform("recheck")
            } : nil,
            useIconClose: [.pickNode(.front), .pickNode(.landing), .pickApps, .confirmArm, .reviewCandidate, .savePreset, .commandPalette, .confirmPause].contains(drawer),
            escapeOnIconClose: ![.confirmArm, .reviewCandidate, .confirmPause].contains(drawer) && drawerBackAction(for: drawer) == nil,
            dragProgress: $drawerDragProgress,
            onClose: closeDrawer
        ) {
            let subTransition: AnyTransition = {
                if !motion || drawerNavDirection == 0 { return .opacity }
                return drawerNavDirection > 0
                    ? .asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .move(edge: .leading).combined(with: .opacity))
                    : .asymmetric(insertion: .move(edge: .leading).combined(with: .opacity), removal: .move(edge: .trailing).combined(with: .opacity))
            }()
            ZStack {
                switch drawer {
                case .route:
                    RoutesView(
                        live: live,
                        onPickNode: { role in morphDrawer(.pickNode(role)) },
                        onSavePreset: { morphDrawer(.savePreset) }
                    )
                    .transition(subTransition)
                case .pickNode(let role):
                    NodeChooser(live: live, role: role, onDone: { morphDrawer(.route) })
                        .transition(subTransition)
                case .savePreset:
                    SavePresetDrawerBody(live: live, onDone: { morphDrawer(.route) })
                        .transition(subTransition)
                case .apps:
                    ApplicationsView(live: live, onAddApps: { morphDrawer(.pickApps) })
                        .transition(subTransition)
                case .pickApps:
                    ApplicationChooser(live: live, onDone: { morphDrawer(.apps) })
                        .transition(subTransition)
                case .health:
                    ScrollView(.vertical, showsIndicators: false) {
                        ChecksPanel(live: live, embeddedInSheet: true)
                            .padding(.horizontal, 14)
                            .padding(.top, 14)
                            .padding(.bottom, 26)
                    }
                    .scrollVerticalFade(top: 8, bottom: 28)
                    .transition(.opacity)
                case .activity:
                    ActivityView(live: live)
                        .transition(.opacity)
                case .settings:
                    UnifiedSettingsBody(
                        live: live,
                        selectedTab: $settingsTab,
                        onReplayTour: {
                            closeDrawer()
                            tourGlobeDragged = false
                            tourFaultPreview = false
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: motion ? 290_000_000 : 10_000_000)
                                withAnimation(motion ? GuardTokens.smooth : nil) { tourStep = .routeGlobe }
                            }
                        }
                    )
                        .transition(.opacity)
                case .confirmArm:
                    PreFlightConfirmDrawerBody(
                        live: live,
                        entry: entryGeo,
                        exit: exitGeo,
                        frontName: GuardGeoEngine.stripLeadingFlagEmoji(frontDisplayName),
                        landingName: GuardGeoEngine.stripLeadingFlagEmoji(landingDisplayName),
                        onCancel: closeDrawer,
                        onConfirm: {
                            GuardHaptics.confirm()
                            closeDrawer()
                            live.perform("arm")
                        }
                    )
                    .transition(.opacity)
                case .reviewCandidate:
                    CandidateReview(live: live)
                        .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
                case .confirmPause:
                    VStack(alignment: .leading, spacing: 14) {
                        Text(live.phase == "ORDINARY_LOCKED"
                             ? "解除受保护应用的启动锁定并回到待命状态，之后应用将沿用当前\(live.activeProxyName)分流。"
                             : "暂停后受保护应用恢复沿用原\(live.activeProxyName)分流，不再锁定固定出口。")
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.86))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        HStack(spacing: 10) {
                            Button("取消", action: closeDrawer)
                                .buttonStyle(GlassSecondaryButtonStyle(fullWidth: true))
                                .keyboardShortcut(.cancelAction)
                            Button("暂停保护") {
                                closeDrawer()
                                live.perform("pause")
                            }
                            .buttonStyle(GlassSecondaryButtonStyle(fullWidth: true, caution: true))
                            .keyboardShortcut(.defaultAction)
                            .disabled(!live.canPause)
                        }
                    }
                    .padding(14)
                    .transition(.opacity)
                case .commandPalette:
                    CommandPaletteDrawerBody(
                        live: live,
                        onOpenDrawer: { target in morphDrawer(target) },
                        onRecheck: {
                            pingTrigger += 1
                            closeDrawer()
                            live.perform("recheck")
                        },
                        onClose: closeDrawer
                    )
                    .transition(.opacity)
                }
            }
            .animation(motion ? GuardTokens.snappy : nil, value: presentedDrawer)
        }
        }
    }
}

extension LiveStore {
    func refreshCurrent() {
        if (page == .routes || page == .applications) && phase == "PAUSED" && configurable { loadCatalog() }
        else { Task { await refresh() } }
    }
}

/// Self-contained cursor-tracking foil sheen rendered as a non-blocking foreground overlay.
/// Uses an AppKit local mouse monitor + pass-through NSView so hover NEVER drops ("断触") when crossing
/// child buttons or cards, illuminates RecoveryPanel ("故障处理与恢复") seamlessly, and never redraws UnifiedGuardView.
private struct BoardingPassFoilOverlay: View {
    let foil: Color
    var enabled: Bool = true
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hoverNorm = CGPoint(x: 0.5, y: 0.15)
    @GuardViewState private var hovered = false

    var body: some View {
        ZStack {
            PassPointerTracker(
                enabled: enabled,
                onMove: { norm in
                    hoverNorm = norm
                    if !hovered { hovered = true }
                },
                onExit: {
                    if hovered { hovered = false }
                }
            )
            RadialGradient(
                colors: [foil, foil.opacity(0.32), .clear],
                center: UnitPoint(x: hoverNorm.x, y: hoverNorm.y),
                startRadius: 4,
                endRadius: 215
            )
            .blendMode(.plusLighter)
            .opacity(enabled && hovered ? 1.0 : 0.0)
            .animation(motion ? .easeOut(duration: 0.16) : nil, value: hovered)
            .allowsHitTesting(false)
        }
        .onChange(of: enabled) { _, isEnabled in
            if !isEnabled && hovered { hovered = false }
        }
    }
}

private struct PassPointerTracker: NSViewRepresentable {
    let enabled: Bool
    let onMove: (CGPoint) -> Void
    let onExit: () -> Void

    func makeNSView(context: Context) -> PassPointerNSView {
        let v = PassPointerNSView()
        v.enabled = enabled
        v.onMove = onMove
        v.onExit = onExit
        return v
    }

    func updateNSView(_ nsView: PassPointerNSView, context: Context) {
        nsView.enabled = enabled
        nsView.onMove = onMove
        nsView.onExit = onExit
        if !enabled { nsView.clearHoverIfNeeded() }
    }

    static func dismantleNSView(_ nsView: PassPointerNSView, coordinator: ()) {
        nsView.teardown()
    }
}

private final class PassPointerNSView: NSView {
    var enabled = true
    var onMove: ((CGPoint) -> Void)?
    var onExit: (() -> Void)?
    private var monitor: Any?
    private var trackingArea: NSTrackingArea?
    private var wasInside = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let win = window {
            win.acceptsMouseMovedEvents = true
            installMonitorIfNeeded()
        } else {
            teardown()
        }
    }

    override func mouseExited(with event: NSEvent) {
        clearHoverIfNeeded()
    }

    func clearHoverIfNeeded() {
        guard wasInside else { return }
        wasInside = false
        onExit?()
    }

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            self?.handlePointerEvent(event)
            return event
        }
    }

    private func handlePointerEvent(_ event: NSEvent) {
        guard enabled, let win = window, event.window === win, bounds.width > 1, bounds.height > 1 else {
            clearHoverIfNeeded()
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            wasInside = true
            let norm = CGPoint(
                x: max(0, min(1, pt.x / bounds.width)),
                y: max(0, min(1, pt.y / bounds.height))
            )
            onMove?(norm)
        } else {
            clearHoverIfNeeded()
        }
    }

    func teardown() {
        if let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
        if let area = trackingArea {
            removeTrackingArea(area)
            trackingArea = nil
        }
        clearHoverIfNeeded()
    }

    deinit {
        if let m = monitor {
            NSEvent.removeMonitor(m)
        }
    }
}

struct StartProgress: View {
    @ObservedObject var live: LiveStore
    /// The backend has confirmed protection: the steps not yet shown play through to 3, then the ribbon leaves.
    var finished = false
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var reached = 0
    @GuardViewState private var played = 0
    var browserStage: Bool { ["BROWSER_CHECKING", "WAKE_BROWSER_CHECKING"].contains(live.phase) }

    /// Time per remaining step once protection is confirmed, and the whole play-through (three steps and a beat).
    static let stepBeat: Double = 0.22
    static let finishDuration: Double = stepBeat * 3 + 0.25

    /// Steps completed: what the backend has reported while checking, then the play-through.
    private var done: Int { finished ? played : max(reached, browserStage ? 1 : 0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                stepItem(1, "建立线路", done: done >= 1, active: !finished && done == 0)
                pipelineSegment(filled: done >= 1, flowing: !finished && done == 0)
                stepItem(2, "隔离检查", done: done >= 2, active: !finished && done == 1)
                pipelineSegment(filled: done >= 2, flowing: !finished && done == 1)
                stepItem(3, "启用保护", done: done >= 3, active: false)
            }
            if browserStage && !finished {
                HStack(spacing: 5) {
                    Circle().fill(theme.accent).frame(width: 4, height: 4)
                    Text("用独立 Chrome 检查 WebRTC 与 DNS，不影响日常浏览器")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.white.opacity(0.62))
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(motion ? GuardTokens.snappy : nil, value: browserStage)
        .animation(motion ? GuardTokens.snappy : nil, value: done)
        .onChange(of: browserStage, initial: true) { _, stage in if stage { reached = max(reached, 1) } }
        .onChange(of: finished, initial: true) { _, isFinished in
            guard isFinished else { return }
            let from = max(reached, browserStage ? 1 : 0)
            played = from
            guard motion else { played = 3; return }
            Task { @MainActor in
                for step in (from + 1)...3 {
                    try? await Task.sleep(nanoseconds: UInt64(Self.stepBeat * 1_000_000_000))
                    played = step
                    GuardHaptics.tap()
                }
            }
        }
    }

    private func pipelineSegment(filled: Bool, flowing: Bool) -> some View {
        ZStack {
            Capsule()
                .fill(Color.white.opacity(0.12))
                .frame(height: 2)
            GeometryReader { geo in
                Capsule()
                    .fill(theme.accent.opacity(0.85))
                    .frame(width: filled ? geo.size.width : 0, height: 2)
                    .frame(maxHeight: .infinity, alignment: .center)
            }
            CometBeam(color: theme.accent, running: flowing && !filled, rest: 0.3, thickness: 2.2)
        }
        .frame(height: 16)
        .clipped()
    }

    func stepItem(_ num: Int, _ label: String, done: Bool, active: Bool) -> some View {
        HStack(spacing: 5) {
            ZStack {
                if active && motion {
                    TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { tl in
                        let p = CGFloat((tl.date.timeIntervalSinceReferenceDate * 0.95).truncatingRemainder(dividingBy: 1.0))
                        Circle()
                            .stroke(theme.accent.opacity(Double(1.0 - p) * 0.65), lineWidth: 1.1)
                            .frame(width: 15 + 7 * p, height: 15 + 7 * p)
                    }
                    .allowsHitTesting(false)
                }
                Circle()
                    .fill(done ? theme.accent.opacity(0.22) : (active ? theme.accent.opacity(0.16) : Color.white.opacity(0.08)))
                    .frame(width: 16, height: 16)
                    .overlay(
                        Circle().strokeBorder(
                            (done || active) ? theme.accent.opacity(0.82) : Color.white.opacity(0.16),
                            lineWidth: active ? 1.1 : 0.8
                        )
                    )
                // The tick draws itself when a step completes.
                AnimatedCheckGlyph(drawn: done)
                    .stroke(theme.accent, style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                    .frame(width: 7.5, height: 7.5)
                if done {
                    EmptyView()
                } else if active {
                    Circle()
                        .fill(theme.accent)
                        .frame(width: 5.5, height: 5.5)
                        .shadow(color: theme.accent.opacity(0.9), radius: 3)
                } else {
                    Text("\(num)")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.42))
                }
            }
            .frame(width: 18, height: 18)

            Text(label)
                .font(.caption2.weight(active ? .semibold : (done ? .medium : .regular)))
                .foregroundStyle(active ? .white.opacity(0.95) : (done ? theme.accent : .white.opacity(0.45)))
                .fixedSize()
        }
    }
}

struct ConfigurationBar: View {
    @ObservedObject var live: LiveStore
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion

    private var stateKey: String {
        if !live.configurable { return "unconfigurable" }
        if live.phase != "PAUSED" { return "locked" }
        if live.candidateState == "checking" { return "checking" }
        if live.candidateState == "ready" { return "ready" }
        return live.dirty ? "dirty" : "clean"
    }

    @ViewBuilder
    private var topEdgeBeam: some View {
        if live.candidateState == "checking" && motion {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { tl in
                let p = CGFloat((tl.date.timeIntervalSinceReferenceDate * 0.92).truncatingRemainder(dividingBy: 1.0))
                GeometryReader { geo in
                    let w = max(geo.size.width, 1)
                    let beamW = w * 0.42
                    let offsetX = -beamW + w * 1.45 * p
                    LinearGradient(
                        colors: [.clear, theme.accent, .white.opacity(0.85), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: beamW, height: 1.6)
                    .offset(x: offsetX)
                }
            }
            .frame(height: 1.6)
            .clipped()
        } else {
            HairlineDivider()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let message = live.snapshot?.candidate?.error, live.candidateState == "error" { NoticeRow(message: readableReason(message)) }
            if live.phase == "PAUSED", live.dirty, let validation = live.validationMessage { NoticeRow(message: validation) }
            HStack(spacing: 8) {
                if !live.configurable {
                    Label(live.connected ? "后台待更新" : "未连接", systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.secondary)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else if live.phase != "PAUSED" {
                    Label("暂停后可修改", systemImage: "lock")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if live.phase == "GUARDED" {
                        ConfirmPauseButton(title: "暂停并编辑") { live.perform("pause") }
                            .disabled(!live.canPause)
                    } else {
                        Button("暂停并编辑") {
                            live.perform("pause")
                        }
                        .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                        .disabled(!live.canPause)
                    }
                } else if live.candidateState == "checking" {
                    LiveSignalBarsGlyph(active: true, emergency: false)
                    Text("正在核验双跳出口…").font(.caption.weight(.medium)).foregroundStyle(.white.opacity(0.86))
                    Spacer()
                    Button("取消") {
                        live.perform("configuration-cancel")
                    }
                    .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                    .disabled(live.showsBusy)
                } else if live.candidateState == "ready" {
                    HStack(spacing: 5) {
                        AnimatedCheckGlyph(drawn: true)
                            .stroke(theme.accent, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                            .frame(width: 9, height: 9)
                        Text("出口待确认")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.accent)
                    }
                    Spacer()
                    Button("重选") {
                        live.perform("configuration-cancel")
                    }
                    .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                    .disabled(live.showsBusy)
                    Button("确认出口…") {
                        GuardHaptics.confirm()
                        live.showReview = true
                    }
                    .buttonStyle(JewelProminentButtonStyle(compact: true))
                    .shadow(color: theme.accent.opacity(0.32), radius: 8, y: 2)
                    .disabled(!live.canCommit)
                } else {
                    if live.showsBusy { LiveSignalBarsGlyph(active: true, emergency: false) }
                    if live.dirty || !live.notice.isEmpty {
                        Text(live.dirty ? (live.notice.isEmpty ? "有未保存修改" : live.notice) : live.notice)
                            .font(.caption)
                            .foregroundStyle(live.dirty ? Color.orange : Color.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if live.dirty {
                        Button("撤销") {
                            live.discardDraft()
                        }
                        .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                        .disabled(live.editingLocked)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    }
                    Button("检查配置") {
                        live.probeDraft()
                    }
                    .buttonStyle(JewelProminentButtonStyle(compact: true))
                    .disabled(!live.canProbe)
                }
            }
            .animation(motion ? GuardTokens.snappy : nil, value: stateKey)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { topEdgeBeam }
    }
}

enum RouteRole: String, Identifiable {
    case front = "前置", landing = "落地"
    var id: String { rawValue }
}

struct RoutesView: View {
    @ObservedObject var live: LiveStore
    var onPickNode: (RouteRole) -> Void
    var onSavePreset: () -> Void
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme
    @GuardViewState private var showWarnings = false
    @GuardViewState private var confirmDeletePresetID: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: GuardTokens.cardGap) {
                    // Unified Dual-Hop Monolith (Entire hop row is clickable when unlocked!)
                    MonolithCard(beamActive: live.phase == "GUARDED", tint: theme.accent) {
                        VStack(spacing: 0) {
                            hopChamber(.front, id: live.draft.frontID, saved: live.snapshot?.chain?.first)

                            HStack(spacing: 10) {
                                HairlineDivider()
                                VerticalAnimatedBeam(active: live.phase == "GUARDED", tint: theme.accent)
                                    .frame(width: 26)
                                HairlineDivider()
                            }
                            .padding(.horizontal, 14)

                            hopChamber(.landing, id: live.draft.landingID, saved: live.snapshot?.chain?.last)

                            HairlineDivider()

                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("当前出口").font(.caption2).foregroundStyle(.secondary)
                                    CopyableIPBadge(ip: live.snapshot?.expectedIP, compact: true, onCopy: { live.copyExitIP() })
                                }
                                Spacer()
                                if live.snapshot?.frontNodeID != nil && live.snapshot?.landingNodeID != nil {
                                    Button {
                                        onSavePreset()
                                    } label: {
                                        Label("收藏方案", systemImage: "star")
                                    }
                                    .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                                    .disabled(live.showsBusy || live.dirty)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                        }
                    }

                    if !live.presets.isEmpty {
                        presetsCard
                    }

                    if let warnings = live.catalog?.warnings, !warnings.isEmpty {
                        GuardCard(padding: 12) {
                            VStack(alignment: .leading, spacing: 0) {
                                Button {
                                    withAnimation(motion ? GuardTokens.snappy : nil) { showWarnings.toggle() }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
                                        Text("订阅读取提示（\(warnings.count)）").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                            .rotationEffect(.degrees(showWarnings ? 90 : 0))
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                if showWarnings {
                                    VStack(alignment: .leading, spacing: 5) {
                                        HairlineDivider().padding(.vertical, 6)
                                        ForEach(warnings, id: \.self) {
                                            Text($0).font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if live.operation == "configuration-catalog" {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("正在读取节点目录…").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 26)
            }
            .scrollVerticalFade(top: 8, bottom: 28)

            ConfigurationBar(live: live)
        }
        .task { if live.catalog == nil { live.loadCatalog() } }
        .onChange(of: live.phase) { _, phase in if phase == "PAUSED" && live.catalog == nil { live.loadCatalog() } }
    }

    @ViewBuilder
    private var presetsCard: some View {
        GuardCard(padding: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "star.fill").font(.caption).foregroundStyle(theme.accent)
                    Text("已收藏方案").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    StatusPill(text: "\(live.presets.count)", tint: .secondary)
                    Spacer()
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                HairlineDivider()
                ForEach(Array(live.presets.enumerated()), id: \.element.id) { idx, preset in
                    presetRow(idx: idx, preset: preset)
                    if preset.id != live.presets.last?.id { HairlineDivider() }
                }
            }
        }
    }

    @ViewBuilder
    private func presetRow(idx: Int, preset: RoutePreset) -> some View {
        let exitG = GuardGeoEngine.locate(ip: preset.expectedIP)
        let isCurrent = live.snapshot?.frontNodeID == preset.frontID && live.snapshot?.landingNodeID == preset.landingID
        let isDraftMatch = live.initializedDraft
            ? (live.draft.frontID == preset.frontID && live.draft.landingID == preset.landingID)
            : isCurrent
        let confirmingDelete = confirmDeletePresetID == preset.id
        SpotlightCell(tint: .white, active: isCurrent) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(preset.name)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.94))
                            .lineLimit(1)
                    if isCurrent {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(theme.accent)
                                .frame(width: 5, height: 5)
                                .shadow(color: theme.accent.opacity(0.7), radius: 2.5)
                            Text("当前")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.92))
                        }
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 2.5)
                        .background(Color.white.opacity(0.10), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.7))
                    }
                    }
                    let chainText = preset.chain.joined(separator: " → ")
                    let normName = preset.name.replacingOccurrences(of: " ", with: "").lowercased()
                    let normChain = chainText.replacingOccurrences(of: " ", with: "").lowercased()
                    let redundantChain = normChain.isEmpty || normName.contains(normChain) || normChain.contains(normName)
                    HStack(spacing: 6) {
                        if !redundantChain {
                            Text(chainText)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.72))
                                .lineLimit(1)
                        }
                        CountryCodeTag(geo: exitG, tint: theme.accent)
                        Text(preset.expectedIP)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if redundantChain && !preset.apps.isEmpty {
                            Text("· \(preset.apps.count) 项应用")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 6)
                if confirmingDelete {
                    Button("取消") {
                        withAnimation(motion ? GuardTokens.tap : nil) { confirmDeletePresetID = nil }
                    }
                    .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                    Button("确认移除") {
                        confirmDeletePresetID = nil
                        live.deletePreset(preset.id)
                    }
                    .buttonStyle(GlassSecondaryButtonStyle(compact: true, destructive: true))
                    .disabled(live.showsBusy)
                } else {
                    if !(isDraftMatch && !live.dirty) {
                        Button("载入") {
                            live.applyPreset(preset)
                        }
                        .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                        .disabled(live.editingLocked || live.catalog == nil)
                    }
                    Button {
                        withAnimation(motion ? GuardTokens.tap : nil) { confirmDeletePresetID = preset.id }
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .disabled(live.showsBusy)
                    .accessibilityLabel("移除收藏方案 \(preset.name)")
                    .help("移除方案")
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
        }
        .staggeredReveal(index: idx)
    }

    private func hopChamber(_ role: RouteRole, id: String, saved: String?) -> some View {
        let node = live.node(id)
        let editable = !live.editingLocked && live.catalog != nil
        let displayName = node?.name ?? (live.initializedDraft ? "未选择节点" : saved ?? "未读取")
        let savedID = role == .front ? live.snapshot?.frontNodeID : live.snapshot?.landingNodeID
        let geo = !live.initializedDraft || id == savedID ? (role == .front ? live.frontGeo : live.exitGeo) : nil

        let guarded = live.phase == "GUARDED"
        let chamberBody = SpotlightCell(tint: .white, active: false) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        StatusPill(
                            text: role == .front ? "前置" : "落地",
                            symbol: role == .front ? "bolt.horizontal.fill" : "globe",
                            tint: .secondary
                        )
                        if let node { StatusPill(text: GuardGeoEngine.shortProtocolLabel(node.kind) ?? node.kind.uppercased(), tint: .secondary) }
                    }
                    HStack(spacing: 6) {
                        if let geo { CountryFlagBadge(iso: geo.iso, width: 16, height: 11) }
                        Text(GuardGeoEngine.stripLeadingFlagEmoji(displayName))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(1)
                    }
                    if let provider = node?.provider, !provider.isEmpty {
                        Text(provider)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                HStack(spacing: 4) {
                    if !editable && guarded {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(theme.accent)
                    }
                    Text(editable ? "更换" : "已锁定")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(editable ? Color.white.opacity(0.90) : Color.white.opacity(0.74))
                    if editable {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, 10.5)
                .padding(.vertical, 5)
                .background(
                    Color.white.opacity(editable ? 0.08 : 0.06),
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        Color.white.opacity(editable ? 0.22 : 0.14),
                        lineWidth: 0.75
                    )
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
        }

        return Group {
            if editable {
                Button {
                    onPickNode(role)
                } label: {
                    chamberBody
                }
                .buttonStyle(.plain)
            } else {
                chamberBody
            }
        }
        .accessibilityLabel("更换" + role.rawValue)
    }
}

/// Inline Family Drawer sub-view for saving the current route preset with live card preview & quick semantic tags.
struct SavePresetDrawerBody: View {
    @ObservedObject var live: LiveStore
    let onDone: () -> Void
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var presetName = ""
    @FocusState private var nameFocused: Bool

    private var entryGeo: GeoCountryInfo? { live.frontGeo }
    private var exitGeo: GeoCountryInfo? { live.exitGeo }
    private var quickTags: [String] {
        [exitGeo.map { "主力\($0.chineseName)" } ?? "主力线路", "AI 专用", "低延迟办公", "备用线路"]
    }

    var body: some View {
        let previewTitle = presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "未命名方案"
            : presetName.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(alignment: .leading, spacing: 12) {
            // Live miniature saved-preset card preview
            GuardCard(padding: 11, cornerRadius: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "star.fill")
                        .font(.caption)
                        .foregroundStyle(theme.accent)
                    VStack(alignment: .leading, spacing: 3.5) {
                        Text(previewTitle)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            CountryCodeTag(geo: entryGeo)
                            Image(systemName: "arrow.right").font(.system(size: 8, weight: .bold)).foregroundStyle(theme.accent)
                            CountryCodeTag(geo: exitGeo, tint: theme.accent)
                            if let ip = live.snapshot?.expectedIP {
                                Text("· \(ip)").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    Spacer(minLength: 4)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                // 1:1 `GlassInput` with Metal budding `(×)` clear droplet & luminous focus ring!
                let hasName = !presetName.isEmpty
                HStack(spacing: 0) {
                    TextField("输入方案名称", text: $presetName)
                        .textFieldStyle(.plain)
                        .tint(theme.accent)
                        .font(.callout)
                        .focused($nameFocused)
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .onSubmit { saveIfValid() }

                    if hasName {
                        Spacer(minLength: LiquidGlassSearchBackdrop.dropletGap)
                            .frame(width: LiquidGlassSearchBackdrop.dropletGap)
                        Button {
                            GuardHaptics.tap()
                            GuardSoundEngine.tick()
                            withAnimation(motion ? GuardTokens.snappy : nil) { presetName = "" }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white.opacity(0.86))
                                .frame(width: 34, height: 34)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空方案名称")
                        .transition(.scale(scale: 0.55).combined(with: .opacity))
                    }
                }
                .animation(motion ? .spring(response: 0.34, dampingFraction: 0.70) : nil, value: hasName)
                .background {
                    if LiquidGlassMetalCore.shared.isAvailable {
                        LiquidGlassSearchBackdrop(
                            hasText: hasName,
                            isFocused: nameFocused,
                            accent: theme.accent,
                            surface: theme.cardInner,
                            reducedMotion: !motion
                        )
                        .padding(.horizontal, -LiquidGlassSearchBackdrop.padX)
                        .padding(.vertical, -LiquidGlassSearchBackdrop.padY)
                        .allowsHitTesting(false)
                    } else {
                        Capsule()
                            .fill(Color.white.opacity(nameFocused ? 0.10 : 0.06))
                            .overlay(LiquidFresnelRim(shape: Capsule(), tint: .white, intensity: nameFocused ? 1.05 : 0.62, chromatic: false, lineWidth: 0.85))
                    }
                }
                .frame(height: 34)

                // Quick 1-tap semantic naming chips with unified LiquidJellyButtonStyle!
                HStack(spacing: 6) {
                    ForEach(quickTags, id: \.self) { tag in
                        let selected = presetName == tag
                        Button {
                            GuardHaptics.tap()
                            GuardSoundEngine.tick()
                            withAnimation(motion ? GuardTokens.tap : nil) { presetName = tag }
                        } label: {
                            Text(tag)
                                .font(.system(size: 10, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? .white.opacity(0.96) : .secondary)
                                .padding(.horizontal, 9.5)
                                .padding(.vertical, 4.5)
                                .background(
                                    Color.white.opacity(selected ? 0.16 : 0.06),
                                    in: Capsule()
                                )
                                .overlay(
                                    LiquidFresnelRim(
                                        shape: Capsule(),
                                        tint: .white,
                                        intensity: selected ? 0.95 : 0.42,
                                        chromatic: false,
                                        lineWidth: 0.75
                                    )
                                )
                        }
                        .buttonStyle(LiquidJellyButtonStyle(cornerRadius: 999, tint: .white, glowIntensity: 0.16, wobbleScale: 0.86))
                    }
                }
            }

            HStack {
                Text("含 \(live.selectedApplications.count) 项受保护目标")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("收藏方案") { saveIfValid() }
                    .buttonStyle(JewelProminentButtonStyle(compact: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .onAppear {
            presetName = live.snapshot?.chain?.joined(separator: " → ") ?? ""
            nameFocused = true
        }
    }

    private func saveIfValid() {
        let trimmed = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        GuardHaptics.confirm()
        live.saveCurrentPreset(named: trimmed)
        onDone()
    }
}

/// Raycast × Flight Deck Command-Palette Node Chooser with Sliding Country Chips & Vector Flags.
struct NodeChooser: View {
    @ObservedObject var live: LiveStore
    let role: RouteRole
    let onDone: () -> Void
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme
    @Namespace private var countryChipNS
    @GuardViewState private var query = ""
    @GuardViewState private var protocolFilter = "all"
    @GuardViewState private var countryFilter = "ALL"
    @GuardViewState private var selected: String?
    @GuardViewState private var showIncompatible = false
    @FocusState private var searchFocused: Bool

    var other: String { role == .front ? live.draft.landingID : live.draft.frontID }
    func supports(_ node: ConfigNode) -> Bool { role == .front ? node.supportsFront : node.supportsLanding }

    private func nodeISO(_ node: ConfigNode) -> String? {
        GuardGeoEngine.detectISO(nodeName: node.name)
    }

    private var availableCountries: [String] {
        var counts: [String: Int] = [:]
        for n in (live.catalog?.nodes ?? []) where supports(n) {
            if let iso = nodeISO(n) { counts[iso, default: 0] += 1 }
        }
        // Deterministic sort: count desc, then ISO asc — prevents random Swift Dictionary hash reshuffling on redraw!
        return counts.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return $0.key < $1.key
        }.prefix(7).map(\.key)
    }

    var filtered: [ConfigNode] {
        (live.catalog?.nodes ?? []).filter { node in
            let matchesQuery = query.isEmpty || (node.name + " " + node.provider + " " + node.kind).localizedCaseInsensitiveContains(query)
            if !matchesQuery { return false }
            if protocolFilter == "hy2" && node.kind.lowercased() != "hysteria2" { return false }
            if protocolFilter == "tcp" && node.kind.lowercased() == "hysteria2" { return false }
            if countryFilter != "ALL" && nodeISO(node) != countryFilter { return false }
            return true
        }
    }
    var eligibleNodes: [ConfigNode] { filtered.filter { supports($0) } }
    var incompatibleNodes: [ConfigNode] { filtered.filter { !supports($0) } }
    var groupedEligible: [(provider: String, nodes: [ConfigNode])] {
        var order: [String] = []
        var map: [String: [ConfigNode]] = [:]
        for n in eligibleNodes {
            if map[n.provider] == nil { order.append(n.provider); map[n.provider] = [] }
            map[n.provider]?.append(n)
        }
        return order.map { ($0, map[$0] ?? []) }
    }
    var selectedNode: ConfigNode? { selected.flatMap { live.node($0) } }
    var valid: Bool { selectedNode.map(supports) == true && filtered.contains(where: { $0.id == selected }) && selected != other && !live.editingLocked }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                FocusedSearchField(
                    placeholder: "搜索节点、国家或订阅源…",
                    text: $query,
                    badgeText: "\(eligibleNodes.count) 可用",
                    isFocused: $searchFocused
                )

                if !availableCountries.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            countryChip(iso: "ALL", title: "全部")
                            ForEach(availableCountries, id: \.self) { iso in
                                countryChip(iso: iso, title: GuardGeoEngine.country(iso: iso).chineseName)
                            }
                        }
                    }
                    .scrollTactileFeedback(.horizontal)
                }

                if role == .front {
                    FluidChoicePill(
                        selection: $protocolFilter,
                        options: [
                            (value: "all", title: "全部"),
                            (value: "tcp", title: "TCP"),
                            (value: "hy2", title: "Hysteria2"),
                        ]
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 11)
            .padding(.bottom, 10)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 11) {
                    if filtered.isEmpty {
                        ActionableEmptyState(
                            symbol: "magnifyingglass",
                            title: "没有匹配的节点",
                            subtitle: query.isEmpty ? "当前国家或协议筛选下暂无可用节点" : "未找到包含「\(query)」的节点",
                            actionTitle: "清空筛选条件",
                            onAction: {
                                withAnimation(motion ? GuardTokens.snappy : nil) {
                                    query = ""
                                    protocolFilter = "all"
                                    countryFilter = "ALL"
                                }
                            }
                        )
                    } else {
                        ForEach(groupedEligible, id: \.provider) { group in
                            GuardCard(padding: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(group.provider)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.top, 4)
                                        .padding(.bottom, 5)
                                    ForEach(group.nodes) { node in
                                        commandNodeRow(node, supported: true)
                                            .flightScrollTransition(enabled: motion)
                                    }
                                }
                            }
                        }
                        if !incompatibleNodes.isEmpty {
                            GuardCard(padding: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Button {
                                        withAnimation(motion ? GuardTokens.snappy : nil) { showIncompatible.toggle() }
                                    } label: {
                                        HStack(spacing: 6) {
                                            Text("不兼容节点（\(incompatibleNodes.count)）")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.tertiary)
                                                .rotationEffect(.degrees(showIncompatible ? 90 : 0))
                                        }
                                        .padding(.horizontal, 4)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    if showIncompatible {
                                        HairlineDivider().padding(.vertical, 5)
                                        ForEach(incompatibleNodes) { node in
                                            commandNodeRow(node, supported: false)
                                        }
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
            .scrollTopFade(8)

            HairlineDivider()

            HStack {
                Text(selectedNode?.name ?? "双击可快速应用")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("设为\(role.rawValue)") { commitIfValid() }
                    .buttonStyle(JewelProminentButtonStyle(compact: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        }
        .onAppear {
            selected = role == .front ? live.draft.frontID : live.draft.landingID
            searchFocused = true
        }
    }

    private func countryChip(iso: String, title: String) -> some View {
        let active = countryFilter == iso
        return Button {
            guard countryFilter != iso else { return }
            GuardHaptics.levelChange()
            GuardSoundEngine.tick()
            withAnimation(motion ? GuardTokens.tactile : nil) { countryFilter = iso }
        } label: {
            HStack(spacing: 4.5) {
                if iso != "ALL" {
                    CountryFlagBadge(iso: iso, width: 13, height: 9)
                }
                Text(title)
                    .font(.system(size: 10.5, weight: active ? .semibold : .medium))
            }
            .foregroundStyle(active ? .white.opacity(0.96) : .secondary)
            .padding(.horizontal, 9.5)
            .padding(.vertical, 4.5)
            .background {
                if active {
                    Capsule()
                        .fill(Color.white.opacity(0.16))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.38), lineWidth: 0.8))
                        .matchedGeometryEffect(id: "country-filter-pill", in: countryChipNS)
                } else {
                    Capsule()
                        .fill(Color.white.opacity(0.055))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.7))
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func commitIfValid() {
        guard let selected, valid else { return }
        if role == .front { live.draft.frontID = selected } else { live.draft.landingID = selected }
        live.notice = ""
        onDone()
    }

    private func commandNodeRow(_ node: ConfigNode, supported: Bool) -> some View {
        let isSelected = selected == node.id
        let isOther = node.id == other
        let isHy2 = node.kind.lowercased() == "hysteria2"
        let iso = nodeISO(node)
        let disabledReason: String? = !supported
            ? (role == .landing ? (node.landingReason ?? node.reason) : node.reason)
            : (isOther ? ("已用于" + (role == .front ? "落地" : "前置")) : nil)
        return NodeChooserRowButton(
            node: node,
            iso: iso,
            supported: supported,
            isOther: isOther,
            isSelected: isSelected,
            isHy2: isHy2,
            disabledReason: disabledReason,
            onSelect: {
                guard supported && !isOther else { return }
                GuardHaptics.levelChange()
                GuardSoundEngine.tick()
                withAnimation(motion ? GuardTokens.tactile : nil) { selected = node.id }
            },
            onDoubleClick: {
                guard supported && !isOther else { return }
                GuardHaptics.confirm()
                GuardSoundEngine.tick()
                selected = node.id
                commitIfValid()
            }
        )
    }
}

/// Isolated row view so row hover updates never trigger full NodeChooser country/group recomputation,
/// and uses an accessible Button so rows can be reached via keyboard Tab focus.
private struct NodeChooserRowButton: View {
    let node: ConfigNode
    let iso: String?
    let supported: Bool
    let isOther: Bool
    let isSelected: Bool
    let isHy2: Bool
    let disabledReason: String?
    let onSelect: () -> Void
    let onDoubleClick: () -> Void

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var isHovered = false
    @GuardViewState private var isPressed = false

    private var selectable: Bool { supported && !isOther }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 9) {
                if selectable {
                    TealCheckCircle(checked: isSelected, disabled: false, isPressed: isPressed, isHovered: isHovered, isCircle: true)
                } else if isOther {
                    Image(systemName: "arrow.left.arrow.right.circle")
                        .font(.caption)
                        .foregroundStyle(.orange.opacity(0.72))
                        .frame(width: 18)
                } else {
                    Image(systemName: "nosign")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(width: 18)
                }
                if let iso {
                    CountryFlagBadge(iso: iso, width: 15, height: 10)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(iso != nil ? GuardGeoEngine.stripLeadingFlagEmoji(node.name) : node.name)
                        .font(.callout.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(selectable ? .primary : .secondary)
                        .lineLimit(1)
                    if let disabledReason, !disabledReason.isEmpty {
                        Text(disabledReason)
                            .font(.caption2)
                            .foregroundStyle(isOther ? .orange : .secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                StatusPill(
                    text: GuardGeoEngine.shortProtocolLabel(node.kind) ?? node.kind.uppercased(),
                    tint: isHy2 ? theme.accent : .secondary,
                    minWidth: 38
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                isSelected ? Color.white.opacity(0.075) : (isHovered && selectable ? Color.white.opacity(0.048) : Color.clear),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(PressTrackingButtonStyle(isPressed: $isPressed))
        .disabled(!selectable)
        .simultaneousGesture(TapGesture(count: 2).onEnded { onDoubleClick() })
        .onHover { inside in
            withAnimation(motion ? GuardTokens.tap : nil) { isHovered = inside }
        }
        .accessibilityLabel("\(GuardGeoEngine.stripLeadingFlagEmoji(node.name))，\(node.kind.uppercased())\(isSelected ? "，已选中" : "")")
    }
}

struct CandidateReview: View {
    @ObservedObject var live: LiveStore
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let candidate = live.snapshot?.candidate, candidate.state == "ready" {
                verifiedBody(candidate)
            } else {
                expiredBody
            }

            if !live.error.isEmpty {
                NoticeRow(message: live.error)
            }

            Spacer(minLength: 4)

            footerBar
        }
        .padding(14)
    }

    @ViewBuilder
    private func verifiedBody(_ candidate: ConfigurationCandidate) -> some View {
        let frontRaw = candidate.chain?.first ?? "未读取"
        let exitRaw = candidate.chain?.last ?? "未读取"
        let entryGeo = GuardGeoEngine.locate(ip: candidate.frontIP)
        let exitGeo = GuardGeoEngine.locate(ip: candidate.expectedIP)
        let candidateIP = candidate.expectedIP ?? "未确认"

        VerifiedExitSealCard(
            geo: exitGeo,
            ip: candidateIP,
            onCopy: {
                guard let ip = candidate.expectedIP, !ip.isEmpty else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(ip, forType: .string)
            }
        )

        GuardCard(padding: 13) {
            VStack(alignment: .leading, spacing: 10) {
                routeTopologyRow(entryGeo: entryGeo, exitGeo: exitGeo, frontName: GuardGeoEngine.stripLeadingFlagEmoji(frontRaw), exitName: GuardGeoEngine.stripLeadingFlagEmoji(exitRaw))
                HairlineDivider()
                ipDiffRow(oldIP: live.snapshot?.expectedIP, newIP: candidate.expectedIP)
                HairlineDivider()
                targetsRow(apps: candidate.apps ?? [])
            }
        }

        if !live.canCommit && !live.busy {
            NoticeRow(message: "检查结果已失效，请返回重新检查。")
        }
    }

    @ViewBuilder
    private func routeTopologyRow(entryGeo: GeoCountryInfo?, exitGeo: GeoCountryInfo?, frontName: String, exitName: String) -> some View {
        HStack(spacing: 8) {
            Text("双跳链路")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 54, alignment: .leading)
            HStack(spacing: 5) {
                if let entryGeo { CountryFlagBadge(iso: entryGeo.iso, width: 13, height: 9) }
                Text(frontName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.90))
                    .lineLimit(1)
            }
            Image(systemName: "arrow.right")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(theme.accent)
            HStack(spacing: 5) {
                if let exitGeo { CountryFlagBadge(iso: exitGeo.iso, width: 13, height: 9) }
                Text(exitName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func ipDiffRow(oldIP: String?, newIP: String?) -> some View {
        let same = (oldIP != nil && oldIP == newIP)
        HStack(spacing: 8) {
            Text("出口比对")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 54, alignment: .leading)
            if same, let ip = newIP {
                Text(ip)
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.88))
                Spacer(minLength: 4)
                StatusPill(text: "出口一致", symbol: "checkmark", tint: theme.accent)
            } else {
                HStack(spacing: 5) {
                    Text(oldIP ?? "未设置")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .strikethrough(oldIP != nil, color: .secondary.opacity(0.6))
                    Image(systemName: "arrow.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.orange)
                    Text(newIP ?? "未确认")
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(theme.accent)
                }
                Spacer(minLength: 4)
                StatusPill(text: "已更新", tint: .orange)
            }
        }
    }

    @ViewBuilder
    private func targetsRow(apps: [ProtectedApplication]) -> some View {
        let companions = apps.reduce(0) { $0 + $1.companionCount }
        HStack(spacing: 8) {
            Text("受保护目标")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 54, alignment: .leading)
            if !apps.isEmpty {
                OverlappingAppStack(apps: apps, guarded: false, chipSize: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(apps.map(\.name).joined(separator: "、"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.90))
                        .lineLimit(1)
                    if companions > 0 {
                        Text("含 \(companions) 个辅助程序")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("未读取").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var expiredBody: some View {
        GuardCard(padding: 16) {
            HStack(spacing: 12) {
                MorphingShieldGlyph(guarded: false, emergency: true, size: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text("出口检查已失效").font(.callout.weight(.semibold))
                    Text("请返回编辑并重新点击「检查配置」获取最新出口。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private var footerBar: some View {
        HStack(spacing: 10) {
            Button("返回编辑") {
                if live.connected {
                    live.perform("configuration-cancel")
                } else {
                    live.showReview = false
                }
            }
            .buttonStyle(GlassSecondaryButtonStyle(fullWidth: true))
            .keyboardShortcut(.cancelAction)
            .disabled(live.showsBusy)

            Button {
                GuardHaptics.confirm()
                live.commitCandidate()
            } label: {
                HStack(spacing: 6) {
                    if live.busy {
                        LiveSignalBarsGlyph(active: true, emergency: false, tint: theme.ctaText)
                    }
                    Text(live.busy ? "正在锁定…" : "确认并保存配置")
                }
            }
            .buttonStyle(JewelProminentButtonStyle(fullWidth: true))
            .keyboardShortcut(.defaultAction)
            .disabled(!live.canCommit)
        }
    }
}

struct ActivityView: View {
    @ObservedObject var live: LiveStore
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var tab = 0
    @GuardViewState private var exporting = false
    @GuardViewState private var highlightedEventID: String? = nil
    @GuardViewState private var expandedFaultIndices: Set<Int> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                FluidChoicePill(
                    selection: $tab,
                    options: [
                        (value: 0, title: "活动"),
                        (value: 1, title: live.persistentFaults.isEmpty ? "故障" : "故障 (\(live.persistentFaults.count))"),
                    ],
                    badgeIndex: (live.isFaultOrRecoveryPhase || live.hasUnreadFaults) ? 1 : nil
                )
                Spacer()
                Button {
                    exportReport()
                } label: {
                    Label(exporting ? "导出中…" : "导出诊断", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                .disabled(!live.connected || exporting)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if tab == 0 {
                activityTimelineTab
            } else {
                faultHistoryTab
            }
        }
    }

    @ViewBuilder
    private var activityTimelineTab: some View {
        let events = Array(live.history.reversed())
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 10) {
                    if !live.history.isEmpty {
                        pulseCard(scrollProxy: proxy, reversedEvents: events)
                    }
                    if ["PAUSED", "ORDINARY_LOCKED"].contains(live.phase), let evidence = live.snapshot?.ordinaryConnectivity {
                        ConnectivityPanel(live: live, evidence: evidence)
                    }
                    if events.isEmpty {
                        ActionableEmptyState(
                            symbol: "clock",
                            title: "暂无活动记录",
                            subtitle: ""
                        )
                    } else {
                        GuardCard(padding: 13) {
                            VStack(spacing: 0) {
                                ForEach(Array(events.enumerated()), id: \.element.id) { idx, event in
                                    timelineRow(event: event, isLast: idx == events.count - 1)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 16)
            }
            .scrollVerticalFade(top: 8, bottom: 16)
        }
    }

    @ViewBuilder
    private func timelineRow(event: LiveEvent, isLast: Bool) -> some View {
        let isHighlighted = highlightedEventID == event.id
        HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 0) {
                Image(systemName: symbol(event.event))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(eventTint(event.event))
                    .frame(width: 16, height: 18)
                if !isLast {
                    Rectangle()
                        .fill(Color.primary.opacity(0.09))
                        .frame(width: 1)
                        .frame(maxHeight: .infinity)
                        .padding(.vertical, 3)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(eventName(event.event))
                        .font(.caption.weight(isHighlighted ? .semibold : .medium))
                        .foregroundStyle(isHighlighted ? theme.accent : .primary)
                    Spacer(minLength: 6)
                    Text(Self.timeFormatter.string(from: Date(timeIntervalSince1970: event.at)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if let reason = event.error ?? event.reason {
                    Text(readableReason(reason))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(.bottom, isLast ? 2 : 12)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            isHighlighted ? theme.accent.opacity(0.12) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isHighlighted ? theme.accent.opacity(0.45) : .clear, lineWidth: 0.8)
        )
        .animation(motion ? GuardTokens.smooth : nil, value: isHighlighted)
        .id(event.id)
        .help(eventName(event.event))
    }

    @ViewBuilder
    private var faultHistoryTab: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 0) {
                if live.persistentFaults.isEmpty {
                    GuardCard(padding: 20) {
                        VStack(spacing: 10) {
                            MorphingShieldGlyph(guarded: true, emergency: false, size: 28)
                            Text("暂无历史故障")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.92))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    }
                    .padding(.top, 10)
                } else {
                    let count = live.persistentFaults.count
                    ForEach(Array(live.persistentFaults.enumerated()), id: \.offset) { idx, fault in
                        let isOpen = expandedFaultIndices.contains(idx)
                        let prevOpen = idx > 0 && expandedFaultIndices.contains(idx - 1)
                        let nextOpen = idx + 1 < count && expandedFaultIndices.contains(idx + 1)
                        FaultPanel(
                            fault: fault,
                            urgent: false,
                            customTitle: faultSummaryTitle(fault),
                            externalExpanded: Binding(
                                get: { expandedFaultIndices.contains(idx) },
                                set: { open in
                                    if open { expandedFaultIndices.insert(idx) }
                                    else { expandedFaultIndices.remove(idx) }
                                }
                            ),
                            roundTop: idx == 0 || isOpen || prevOpen,
                            roundBottom: idx == count - 1 || isOpen || nextOpen,
                            showBottomHairline: idx < count - 1 && !isOpen && !nextOpen,
                            partTopGap: (isOpen && idx > 0) ? 10 : 0,
                            partBottomGap: (isOpen && idx < count - 1) ? 10 : 0
                        )
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 26)
        }
        .scrollVerticalFade(top: 8, bottom: 28)
        .task(id: tab) { if tab == 1 { await live.loadFaultHistory() } }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func pulseCard(scrollProxy: ScrollViewProxy, reversedEvents: [LiveEvent]) -> some View {
        let recent = Array(live.history.suffix(24))
        let items: [InteractivePulseBarItem] = (0..<24).map { i in
            let idx = i - (24 - recent.count)
            guard idx >= 0 else {
                return InteractivePulseBarItem(id: i, title: "", timeText: "", isFailure: false, isPass: false, isEmpty: true, eventIndex: nil)
            }
            let ev = recent[idx]
            let fail = isFailure(ev.event)
            let pass = ev.event.contains("PASSED") || ev.event.contains("RECOVERED") || ev.event.contains("SAVED")
            let tStr = Self.timeFormatter.string(from: Date(timeIntervalSince1970: ev.at))
            let revIdx = reversedEvents.firstIndex(where: { $0.id == ev.id })
            return InteractivePulseBarItem(id: i, title: eventName(ev.event), timeText: tStr, isFailure: fail, isPass: pass, isEmpty: false, eventIndex: revIdx)
        }
        return InteractivePulseChart(items: items, totalCount: recent.count) { revIdx in
            guard revIdx >= 0, revIdx < reversedEvents.count else { return }
            let targetID = reversedEvents[revIdx].id
            withAnimation(motion ? GuardTokens.snappy : nil) {
                highlightedEventID = targetID
                scrollProxy.scrollTo(targetID, anchor: .center)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_700_000_000)
                if highlightedEventID == targetID {
                    withAnimation(motion ? GuardTokens.smooth : nil) { highlightedEventID = nil }
                }
            }
        }
    }


    func faultSummaryTitle(_ fault: FaultSnapshot) -> String {
        let failed = fault.checks.filter { fault.failedChecks.contains($0.id) }
        if let first = failed.first {
            let reason = readableReason(fault.reason)
            if !reason.isEmpty && reason != first.title {
                return "\(first.title) · \(reason)"
            }
            return first.title
        }
        let reason = readableReason(fault.reason)
        return reason.isEmpty ? "保护故障记录" : reason
    }

    func exportReport() {
        exporting = true
        Task {
            defer { exporting = false }
            do {
                let data = try await live.exportDiagnostics()
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "routeguard-diagnostics.json"
                panel.canCreateDirectories = true
                if panel.runModal() == .OK, let url = panel.url {
                    try data.write(to: url, options: .atomic)
                    live.notice = "脱敏诊断已导出"
                    live.showToast("脱敏诊断报告已保存")
                }
            } catch {
                live.error = "导出诊断失败：\(error.localizedDescription)"
            }
        }
    }

    func isFailure(_ event: String) -> Bool { event.contains("FAIL") || event.contains("BLOCKED") || event.contains("TIMEOUT") }
    func eventTint(_ event: String) -> Color {
        if isFailure(event) { return .orange }
        if event.contains("PASSED") || event.contains("SAVED") || event.contains("RECOVERED") || event.contains("REFRESHED") { return theme.accent }
        return .secondary
    }
    func symbol(_ event: String) -> String {
        if isFailure(event) { return "exclamationmark.circle.fill" }
        if event.contains("PASSED") || event.contains("SAVED") || event.contains("RECOVERED") { return "checkmark.circle.fill" }
        return "smallcircle.filled.circle"
    }
}

/// Settings body shown in the main window's settings drawer (opened from the drawer, the menu bar and ⌘,).
/// 100% Obsidian glass controls — ZERO native macOS dropdown `Picker`s!
struct UnifiedSettingsBody: View {
    @ObservedObject var live: LiveStore
    @Binding var selectedTab: Int
    var onReplayTour: (() -> Void)? = nil
    @AppStorage(GuardGeoEngine.homeSettingKey) private var homeLocation = "auto"
    private var homeLocationTitle: String {
        if homeLocation != "auto", let c = GuardGeoEngine.homeCities.first(where: { $0.id == homeLocation }) { return c.name }
        return GuardGeoEngine.localOrigin().map { "按时区 · \($0.city)" } ?? "按系统时区"
    }
    @AppStorage("guard.theme") private var themeID = "airbus"
    @AppStorage("guard.mapMode") private var mapMode = "globe"
    @AppStorage("guard.haptics") private var hapticsEnabled = true
    @AppStorage("guard.sound") private var soundEnabled = true
    @AppStorage("guard.menuBarCountry") private var menuBarCountry = true
    @AppStorage("guard.reduceMotion") private var quiet = false
    @Environment(\.accessibilityReduceMotion) private var systemQuiet
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme
    @GuardViewState private var launchAtLogin = LoginItemManager.isEnabled()
    @GuardViewState private var loginItemError = ""
    @GuardViewState private var pendingTool: MaintenanceTool? = nil
    @GuardViewState private var tabSlideRight = true

    private var idleOptions: [(value: Int, title: String)] {
        [(value: 0, title: "关"), (value: 10, title: "10m"), (value: 15, title: "15m"), (value: 20, title: "20m"), (value: 30, title: "30m"), (value: 60, title: "60m")]
    }
    private var cooldownOptions: [(value: Int, title: String)] {
        [
            (value: 5, title: "5s"),
            (value: 10, title: "10s"),
            (value: 15, title: "15s"),
            (value: 30, title: "30s"),
        ]
    }

    var body: some View {
        VStack(spacing: 0) {
            FluidChoicePill(
                selection: $selectedTab,
                options: [
                    (value: 0, title: "通用"),
                    (value: 1, title: "保护"),
                    (value: 2, title: "关于"),
                ]
            )
            .padding(.top, 10)
            .padding(.bottom, 8)

            ScrollView(.vertical, showsIndicators: false) {
                let tabTransition: AnyTransition = motion
                    ? .asymmetric(
                        insertion: .offset(x: tabSlideRight ? 18 : -18).combined(with: .opacity),
                        removal: .offset(x: tabSlideRight ? -14 : 14).combined(with: .opacity)
                    )
                    : .opacity
                ZStack(alignment: .top) {
                    if selectedTab == 0 {
                        VStack(alignment: .leading, spacing: 11) {
                            GuardCard(padding: 13) {
                            VStack(alignment: .leading, spacing: 11) {
                                VStack(alignment: .leading, spacing: 7) {
                                    Text("界面主题").font(.callout)
                                    ThemeSwatchPicker(selection: $themeID)
                                }
                                HairlineDivider()
                                HStack {
                                    Text("地图视图").font(.callout)
                                    Spacer()
                                    FluidChoicePill(
                                        selection: $mapMode,
                                        options: [
                                            (value: "globe", title: "3D 地球"),
                                            (value: "vector", title: "平面地图"),
                                        ]
                                    )
                                }
                                HairlineDivider()
                                HStack {
                                    Text("本机位置").font(.callout)
                                    Spacer()
                                    LiquidGlassSelectTrigger(
                                        id: "settings.homeLocation",
                                        title: homeLocationTitle,
                                        menuWidth: 192,
                                        maxHeight: 268,
                                        itemsProvider: {
                                            var items = [
                                                LiquidPopupItem(id: "auto", title: "按系统时区", isSelected: homeLocation == "auto")
                                            ]
                                            for (idx, city) in GuardGeoEngine.homeCities.enumerated() {
                                                items.append(LiquidPopupItem(
                                                    id: city.id,
                                                    title: city.name,
                                                    isSelected: homeLocation == city.id,
                                                    isDividerBefore: idx == 0
                                                ))
                                            }
                                            return items
                                        },
                                        onSelect: { chosen in
                                            homeLocation = chosen
                                        }
                                    )
                                }
                                .help("只用于地图上航线的起点，不会离开本机")
                                HairlineDivider()
                                HStack {
                                    Text("触控板触觉反馈").font(.callout)
                                    Spacer()
                                    TealToggleSwitch(isOn: Binding(
                                        get: { hapticsEnabled },
                                        set: { val in
                                            hapticsEnabled = val
                                            if val { GuardHaptics.confirm() }
                                        }
                                    ))
                                }
                                .help("确认启用和滑动暂停时提供触觉反馈")
                                HairlineDivider()
                                HStack {
                                    Text("提示音").font(.callout)
                                    Spacer()
                                    TealToggleSwitch(isOn: Binding(
                                        get: { soundEnabled },
                                        set: { val in
                                            soundEnabled = val
                                            if val { GuardSoundEngine.lockConfirm() }
                                        }
                                    ))
                                }
                                .help("保护锁定和断网时播放提示音")
                                HairlineDivider()
                                HStack {
                                    Text("菜单栏显示国家代码").font(.callout)
                                    Spacer()
                                    TealToggleSwitch(isOn: $menuBarCountry)
                                }
                                HairlineDivider()
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("减少动态效果").font(.callout)
                                        if systemQuiet {
                                            Text("系统已开启减少动态效果").font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    TealToggleSwitch(isOn: $quiet)
                                }
                                HairlineDivider()
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("登录时自动显示菜单栏图标").font(.callout)
                                        if !loginItemError.isEmpty {
                                            Text(loginItemError).font(.caption2).foregroundStyle(.red)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    TealToggleSwitch(isOn: Binding(
                                        get: { launchAtLogin },
                                        set: { value in
                                            do {
                                                try LoginItemManager.setEnabled(value)
                                                launchAtLogin = LoginItemManager.isEnabled()
                                                loginItemError = ""
                                            } catch {
                                                launchAtLogin = LoginItemManager.isEnabled()
                                                loginItemError = "设置失败：\(error.localizedDescription)"
                                            }
                                        }
                                    ))
                                }
                            }
                        }

                        if let onReplayTour {
                            GuardCard(padding: 13) {
                                HStack {
                                    Text("快速上手引导").font(.callout)
                                    Spacer(minLength: 8)
                                    Button("重新查看") { onReplayTour() }
                                        .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                                }
                            }
                        }

                        GuardCard(padding: 13) {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 10) {
                                    Button("紧急恢复网络…") {
                                        withAnimation(motion ? GuardTokens.snappy : nil) { pendingTool = .emergencyRecover }
                                    }
                                    .buttonStyle(GlassSecondaryButtonStyle(compact: true, fullWidth: true))
                                    Button("完整卸载…") {
                                        withAnimation(motion ? GuardTokens.snappy : nil) { pendingTool = .uninstall }
                                    }
                                    .buttonStyle(GlassSecondaryButtonStyle(compact: true, fullWidth: true, destructive: true))
                                }
                                if let tool = pendingTool {
                                    HairlineDivider()
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack(spacing: 6) {
                                            Image(systemName: tool == .uninstall ? "trash.circle.fill" : "exclamationmark.triangle.fill")
                                                .font(.caption)
                                                .foregroundStyle(tool == .uninstall ? theme.danger : .orange)
                                            Text(tool.title)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.white.opacity(0.95))
                                        }
                                        Text(tool.message)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        HStack(spacing: 8) {
                                            Spacer()
                                            Button("取消") {
                                                withAnimation(motion ? GuardTokens.tap : nil) { pendingTool = nil }
                                            }
                                            .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                                            Button(tool.confirm) {
                                                let chosen = tool
                                                pendingTool = nil
                                                runTool(chosen)
                                            }
                                            .buttonStyle(GlassSecondaryButtonStyle(compact: true, destructive: tool == .uninstall, caution: tool != .uninstall))
                                        }
                                    }
                                    .clipped()
                                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                                }
                            }
                            .animation(motion ? .interpolatingSpring(mass: 1.0, stiffness: 520.0, damping: 36.0) : nil, value: pendingTool != nil)
                        }
                        }
                        .id("settings-tab-0")
                        .transition(tabTransition)
                    } else if selectedTab == 1 {
                        VStack(alignment: .leading, spacing: 11) {
                        GuardCard(padding: 13) {
                            VStack(alignment: .leading, spacing: 12) {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text("恢复联网冷却").font(.callout)
                                        Spacer()
                                        FluidChoicePill(
                                            selection: Binding(
                                                get: { live.snapshot?.cooldownSeconds ?? 15 },
                                                set: { live.setCooldownSeconds($0) }
                                            ),
                                            options: cooldownOptions
                                        )
                                        .disabled(!live.connected || live.showsBusy)
                                        .opacity(live.connected ? 1 : 0.55)
                                    }
                                    Text("故障后自动恢复普通联网的等待时长")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                HairlineDivider()
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 6) {
                                        Text("闲置自动退出")
                                            .font(.callout)
                                        Spacer()
                                        Text("不计睡眠时长")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                    FluidChoicePill(
                                        selection: Binding(
                                            get: { live.snapshot?.idleExitMinutes ?? 0 },
                                            set: { live.setIdleExit(minutes: $0) }
                                        ),
                                        options: idleOptions
                                    )
                                    .disabled(!live.connected || live.showsBusy)
                                    .opacity(live.connected ? 1 : 0.55)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                                    if (live.snapshot?.idleExitMinutes ?? 0) > 0 && !InputActivityMonitor.authorized {
                                        HStack(spacing: 8) {
                                            Text("未授权输入监控：请在系统设置中勾选「线路保护」，授权后请重启线路保护生效")
                                                .font(.caption2)
                                                .foregroundStyle(.orange)
                                            Spacer(minLength: 4)
                                            Button("去授权") {
                                                InputActivityMonitor.requestAccess()
                                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                                                    NSWorkspace.shared.open(url)
                                                }
                                            }
                                            .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                                        }
                                    }
                                }
                                .help("以键盘、鼠标的实际操作判断，不计睡眠时长")
                                if let learningError = live.snapshot?.learningError, !learningError.isEmpty {
                                    Text(learningError)
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                                HairlineDivider()
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("保护中防空闲休眠").font(.callout)
                                        Text("不影响合盖，退出保护后释放").font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 8)
                                    TealToggleSwitch(
                                        isOn: Binding(
                                            get: { live.snapshot?.keepAwake ?? false },
                                            set: { live.setKeepAwake($0) }
                                        ),
                                        disabled: !live.connected || live.showsBusy
                                    )
                                }
                                HairlineDivider()
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("允许 Tailscale 组网内网").font(.callout)
                                        Text("仅放行 100.64.0.0/10 互访，严禁 DNS 与出口节点").font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 8)
                                    TealToggleSwitch(
                                        isOn: Binding(
                                            get: { live.snapshot?.allowMeshLan ?? false },
                                            set: { live.setAllowMeshLan($0) }
                                        ),
                                        disabled: !live.connected || live.showsBusy
                                    )
                                }
                            }
                        }
                        ProxyClientSelectorCard(live: live)
                        }
                        .id("settings-tab-1")
                        .transition(tabTransition)
                    } else {
                        PassportAboutView(live: live)
                            .id("settings-tab-2")
                            .transition(tabTransition)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 2)
                .padding(.bottom, 26)
            }
            .scrollVerticalFade(top: 8, bottom: 26)
        }
        .onChange(of: selectedTab) { prev, next in
            tabSlideRight = next >= prev
        }
        .animation(motion ? .spring(response: 0.30, dampingFraction: 0.84) : nil, value: selectedTab)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).font(.caption).foregroundStyle(.primary).multilineTextAlignment(.trailing)
        }
    }

    /// Opening a .command file runs it in Terminal, which asks for the administrator password.
    private func runTool(_ tool: MaintenanceTool) {
        if let url = Bundle.main.resourceURL?.appendingPathComponent("tools/" + tool.script),
           FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        }
    }
}

private struct ProxyClientSelectorCard: View {
    @ObservedObject var live: LiveStore
    @Environment(\.flightDeckTheme) private var theme
    @GuardViewState private var showCustom = false
    @GuardViewState private var customController = ""
    @GuardViewState private var customConfig = ""
    @GuardViewState private var customSecret = ""

    private var canSwitch: Bool { live.connected && live.phase == "PAUSED" && !live.showsBusy }
    private var detectedClients: [ProxyClientCandidate] {
        live.proxyClients.filter { $0.installed || $0.active }
    }
    private var currentTitle: String {
        live.snapshot?.proxyClient?.name ?? detectedClients.first(where: \.active)?.name ?? "未选择"
    }
    private var subtitleText: String {
        if let active = detectedClients.first(where: \.active) {
            return live.phase == "PAUSED" ? active.reason : "\(active.reason) · 暂停后可切换"
        }
        if let cur = live.snapshot?.proxyClient, !cur.tun.isEmpty {
            return live.phase == "PAUSED" ? "已对接（\(cur.tun)）" : "已对接（\(cur.tun)）· 暂停后可切换"
        }
        return "未检测到本机 Mihomo 代理"
    }

    var body: some View {
        GuardCard(padding: 13) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("对接代理核心").font(.callout)
                        Text(subtitleText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    LiquidGlassSelectTrigger(
                        id: "settings.proxyClient",
                        title: currentTitle,
                        dotColor: detectedClients.first(where: \.active)?.ready == true || !(live.snapshot?.proxyClient?.tun.isEmpty ?? true)
                            ? theme.accent : Color.secondary.opacity(0.45),
                        disabled: !live.connected,
                        menuWidth: 238,
                        maxHeight: 260,
                        itemsProvider: {
                            var items: [LiquidPopupItem] = []
                            if detectedClients.isEmpty {
                                items.append(LiquidPopupItem(
                                    id: "__empty",
                                    title: live.loadingProxyClients ? "正在扫描本机 Mihomo 代理…" : "未扫描到已安装的 Mihomo 代理",
                                    isDisabled: true
                                ))
                            } else {
                                for client in detectedClients {
                                    items.append(LiquidPopupItem(
                                        id: "client:\(client.id)",
                                        title: client.name,
                                        subtitle: client.reason,
                                        isSelected: client.active,
                                        isDisabled: !client.active && (!client.ready || !canSwitch),
                                        badgeColor: client.ready ? theme.accent : Color.orange
                                    ))
                                }
                            }
                            items.append(LiquidPopupItem(
                                id: "__custom",
                                title: "自定义 Mihomo 控制端…",
                                isDividerBefore: true,
                                isDisabled: !canSwitch
                            ))
                            items.append(LiquidPopupItem(
                                id: "__rescan",
                                title: live.loadingProxyClients ? "扫描中…" : "重新扫描本机代理",
                                isDisabled: !live.connected || live.loadingProxyClients
                            ))
                            return items
                        },
                        onSelect: { chosen in
                            if chosen == "__custom" {
                                showCustom = true
                                if customController.isEmpty, let cur = live.snapshot?.proxyClient {
                                    customController = cur.controller
                                    customConfig = cur.originalConfig
                                }
                            } else if chosen == "__rescan" {
                                Task { await live.loadProxyClients() }
                            } else if chosen.hasPrefix("client:") {
                                let cid = String(chosen.dropFirst("client:".count))
                                guard let client = detectedClients.first(where: { $0.id == cid }),
                                      !client.active, client.ready, canSwitch else { return }
                                showCustom = false
                                GuardHaptics.confirm()
                                live.selectProxyClient(id: client.id)
                                Task {
                                    try? await Task.sleep(nanoseconds: 400_000_000)
                                    await live.loadProxyClients()
                                    live.loadCatalog()
                                }
                            }
                        }
                    )
                }

                if showCustom {
                    HairlineDivider()
                    VStack(alignment: .leading, spacing: 8) {
                        liquidProxyField(placeholder: "控制接口（Unix Socket 路径或 127.0.0.1:9090）") {
                            TextField("控制接口（Unix Socket 路径或 127.0.0.1:9090）", text: $customController)
                                .textFieldStyle(.plain)
                                .font(.caption.monospaced())
                        }
                        liquidProxyField(placeholder: "Mihomo 配置文件绝对路径（.yaml）") {
                            TextField("Mihomo 配置文件绝对路径（.yaml）", text: $customConfig)
                                .textFieldStyle(.plain)
                                .font(.caption.monospaced())
                        }
                        liquidProxyField(placeholder: "控制接口 Secret（Unix Socket 可留空）") {
                            SecureField("控制接口 Secret（Unix Socket 可留空）", text: $customSecret)
                                .textFieldStyle(.plain)
                                .font(.caption.monospaced())
                        }
                        HStack(spacing: 8) {
                            Spacer()
                            Button("取消") { showCustom = false }
                                .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                            Button("连接并切换") {
                                GuardHaptics.confirm()
                                live.selectProxyClient(
                                    id: "custom",
                                    controller: customController.trimmingCharacters(in: .whitespacesAndNewlines),
                                    originalConfig: customConfig.trimmingCharacters(in: .whitespacesAndNewlines),
                                    secret: customSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                                )
                                Task {
                                    try? await Task.sleep(nanoseconds: 500_000_000)
                                    await live.loadProxyClients()
                                    if live.error.isEmpty {
                                        showCustom = false
                                        live.loadCatalog()
                                    }
                                }
                            }
                            .buttonStyle(JewelProminentButtonStyle(compact: true))
                            .disabled(!canSwitch || customController.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || customConfig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .padding(.top, 2)
                    }
                    .clipped()
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                }
            }
            .animation(.interpolatingSpring(mass: 1.0, stiffness: 520.0, damping: 36.0), value: showCustom)
        }
        .task {
            if live.connected && live.proxyClients.isEmpty {
                await live.loadProxyClients()
            }
        }
    }

    @ViewBuilder
    private func liquidProxyField<F: View>(placeholder: String, @ViewBuilder field: () -> F) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        field()
            .tint(theme.accent)
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 11)
            .padding(.vertical, 7.5)
            .background(Color.white.opacity(0.06), in: shape)
            .overlay(
                LiquidFresnelRim(shape: shape, tint: .white, intensity: 0.58, chromatic: false, lineWidth: 0.78)
            )
            .accessibilityLabel(placeholder)
    }
}

enum MaintenanceTool: Equatable {
    case emergencyRecover, uninstall

    var script: String { self == .uninstall ? "uninstall.command" : "emergency_recover.command" }
    var title: String { self == .uninstall ? "完整卸载线路保护？" : "紧急恢复网络？" }
    var confirm: String { self == .uninstall ? "卸载" : "恢复网络" }
    var message: String {
        self == .uninstall
            ? "停止后台服务、恢复原代理配置、清除自有防火墙与 Santa 规则，并删除安装目录。不会卸载代理软件或 Santa。将在终端中运行，需要输入管理员密码。"
            : "停止线路保护后台，恢复原代理配置，并移除自有防火墙与 Santa 启动锁规则，网络立即恢复为未保护状态。将在终端中运行，需要输入管理员密码。"
    }
}

func checkLabel(_ status: String) -> String {
    ["passed": "通过", "failed": "异常", "pending": "待检测", "inactive": "已暂停", "previous": "上次结果", "stale": "已过期", "unsupported": "未覆盖", "unknown": "未核实"][status] ?? "未核实"
}
func checkColor(_ status: String, accent: Color = .teal) -> Color {
    status == "passed" ? accent : status == "failed" ? .red : status == "stale" ? .orange : .secondary
}
func checkSymbol(_ status: String) -> String { status == "passed" ? "checkmark.circle.fill" : status == "failed" ? "exclamationmark.circle.fill" : status == "inactive" ? "pause.circle" : "circle.dashed" }

struct CheckRow: View {
    let check: HealthCheck
    let state: String
    @GuardViewState private var expanded = false
    @GuardViewState private var hovered = false
    @GuardViewState private var copiedIdx: Int? = nil
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme

    private static let checkTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    var body: some View {
        let statusCol = checkColor(state, accent: theme.accent)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(motion ? GuardTokens.snappy : nil) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    if state == "passed" {
                        ZStack {
                            Circle().fill(theme.accent.opacity(0.16)).frame(width: 15, height: 15)
                            AnimatedCheckGlyph(drawn: true)
                                .stroke(theme.accent, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                                .frame(width: 7.5, height: 7.5)
                        }
                        .frame(width: 16)
                    } else {
                        Image(systemName: checkSymbol(state)).foregroundStyle(statusCol).frame(width: 16)
                    }
                    Text(check.title).font(.caption).foregroundStyle(.primary)
                    Spacer(minLength: 6)
                    if let at = check.checkedAt {
                        Text(Self.checkTimeFormatter.string(from: Date(timeIntervalSince1970: at)))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    Text(checkLabel(state)).font(.caption2.weight(.medium)).foregroundStyle(statusCol).frame(minWidth: 38, alignment: .trailing)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded || state == "failed" ? 90 : 0))
                        .frame(width: 10)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(hovered ? Color.white.opacity(0.06) : Color.clear, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .accessibilityLabel(check.title + "，" + checkLabel(state) + "，查看详情")

            if expanded || state == "failed" {
                VStack(alignment: .leading, spacing: 6) {
                    Text(readableReason(check.detail))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if !check.evidence.isEmpty {
                        VStack(spacing: 4) {
                            ForEach(Array(check.evidence.enumerated()), id: \.offset) { idx, evidence in
                                let isCopied = copiedIdx == idx
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(evidence.value, forType: .string)
                                    withAnimation(motion ? GuardTokens.snappy : nil) { copiedIdx = idx }
                                    Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 1_100_000_000)
                                        if copiedIdx == idx {
                                            withAnimation(motion ? GuardTokens.snappy : nil) { copiedIdx = nil }
                                        }
                                    }
                                } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        Text(evidence.label)
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                        Spacer(minLength: 8)
                                        Text(isCopied ? "已复制" : evidence.value)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(isCopied ? theme.accent : .white.opacity(0.84))
                                            .multilineTextAlignment(.trailing)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("点击复制该条自检证据")
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.65))
                    }
                }
                .padding(.leading, 28)
                .padding(.trailing, 8)
                .padding(.bottom, 4)
                .clipped()
                .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
    }
}

struct RecoveryPanel: View {
    @ObservedObject var live: LiveStore
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    var isSleep: Bool { ["SLEEP_HOLD", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING"].contains(live.phase) }

    var body: some View {
        let frostBlue = Color(red: 0.48, green: 0.78, blue: 1.0)
        let isLocked = live.phase == "ORDINARY_LOCKED"
        let panelAccent: Color = isSleep ? frostBlue : (isLocked ? .orange : theme.danger)

        GuardCard(padding: 10, accent: panelAccent, cornerRadius: 12) {
            VStack(alignment: .leading, spacing: 5.5) {
                HStack(spacing: 6) {
                    Label(
                        isSleep ? (live.networkHold ? "网络变化保护" : "睡眠与唤醒保护") : (isLocked ? "故障已隔离 · 应用已锁定" : "故障处理与恢复"),
                        systemImage: isSleep ? (live.networkHold ? "wifi.exclamationmark" : "snowflake") : (isLocked ? "lock.shield.fill" : "exclamationmark.shield.fill")
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(panelAccent)
                    Spacer()
                    if live.phase == "COOLDOWN", let rem = live.snapshot?.cooldownRemaining {
                        LiquidRollingNumber(
                            text: rem <= 0 ? "等待确认" : String(format: "%02d:%02d", rem / 60, rem % 60),
                            font: .system(size: 10.5, weight: .bold, design: .monospaced),
                            color: theme.danger
                        )
                    }
                }
                if !isSleep, let reason = live.activeFaultSummary, !(isLocked && reason.contains("启动仍锁定")) {
                    Text(reason)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.74))
                        .lineLimit(1)
                }
                if live.phase == "COOLDOWN", let rem = live.snapshot?.cooldownRemaining {
                    let total = Double(max(1, live.snapshot?.cooldownSeconds ?? 15))
                    let ratio = max(0.0, min(1.0, Double(rem) / total))
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.09))
                            Capsule()
                                .fill(LinearGradient(colors: [theme.danger.opacity(0.65), theme.danger], startPoint: .leading, endPoint: .trailing))
                                .frame(width: max(6, geo.size.width * ratio))
                                .animation(motion ? GuardTokens.smooth : nil, value: ratio)
                        }
                    }
                    .frame(height: 3)
                }
                if let state = live.snapshot?.recovery, live.connected {
                    if isSleep {
                        let browserStage = live.phase == "WAKE_BROWSER_CHECKING"
                        step("应用联网", browserStage ? "仅允许受限诊断" : state.networkBlocked ? "已阻断" : "未核实", state.networkBlocked || browserStage)
                        step("保留应用", browserStage ? "窗口仍冻结，自检通过后解冻" : "冻结 \(state.frozenCount) 个进程", state.frozenCount > 0 || browserStage)
                        step("唤醒复检", live.phase == "SLEEP_HOLD" ? (live.networkHold ? "等待网络就绪" : "等待完整唤醒") : "进行中", false)
                    } else {
                        if let error = live.snapshot?.gateError { NoticeRow(message: readableReason(error)) }
                        let netDone = state.networkBlocked || live.networkReleased
                        let netStatus = state.networkBlocked ? "已阻断" : (live.networkReleased ? "已解除" : "未核实")
                        let launchStatus = state.launchLocked ? "已锁定" : "未核实"
                        let exitDone = state.appsExited == true
                        let exitStatus = exitDone ? "已退出" : "待确认"
                        let restoreStatus = live.phase == "WAITING_FOR_NETWORK" ? "待联网"
                            : live.phase == "WAITING_FOR_CORE" ? "待内核"
                            : live.phase == "RESTORING" ? "恢复中"
                            : state.networkRestored ? "已恢复"
                            : live.phase == "COOLDOWN" ? "冷却中" : "等待"
                        HStack(spacing: 5.5) {
                            pipelineStageCell("网络阻断", netStatus, done: netDone, active: !netDone)
                            pipelineStageCell("启动拦截", launchStatus, done: state.launchLocked, active: netDone && !state.launchLocked)
                            pipelineStageCell("应用退出", exitStatus, done: exitDone, active: state.launchLocked && !exitDone)
                            pipelineStageCell("恢复联网", restoreStatus, done: state.networkRestored, active: exitDone && !state.networkRestored)
                        }
                        if !state.remainingPids.isEmpty {
                            Text("剩余进程：" + state.remainingPids.map(String.init).joined(separator: "、"))
                                .font(.caption2).foregroundStyle(.orange).textSelection(.enabled)
                        }
                    }
                } else {
                    NoticeRow(message: "未取得分项处理证据，以后台状态为准")
                }
            }
        }
    }

    func pipelineStageCell(_ title: String, _ status: String, done: Bool, active: Bool) -> some View {
        let tint: Color = done ? theme.accent : (active ? .orange : Color.white.opacity(0.36))
        return VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 4) {
                Circle()
                    .fill(tint)
                    .frame(width: 5.5, height: 5.5)
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(done || active ? .white.opacity(0.92) : .white.opacity(0.48))
                    .lineLimit(1)
            }
            Text(status)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(tint)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 6)
        .background(Color.white.opacity(done || active ? 0.07 : 0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(done || active ? 0.16 : 0.08), lineWidth: 0.7))
    }

    func step(_ title: String, _ value: String, _ done: Bool) -> some View {
        HStack(spacing: 7) {
            if done {
                ZStack {
                    Circle().fill(theme.accent.opacity(0.18)).frame(width: 13, height: 13)
                    AnimatedCheckGlyph(drawn: true)
                        .stroke(theme.accent, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .frame(width: 6.5, height: 6.5)
                }
            } else {
                Circle()
                    .fill(Color.orange.opacity(0.85))
                    .frame(width: 6, height: 6)
                    .frame(width: 13, height: 13)
                    .shadow(color: Color.orange.opacity(0.75), radius: 3)
            }
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary)
        }
        .font(.caption)
    }
}

struct ConnectivityPanel: View {
    @ObservedObject var live: LiveStore
    let evidence: OrdinaryConnectivity
    @GuardViewState private var expanded = false
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme

    var body: some View {
        GuardCard(padding: 13) {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(motion ? GuardTokens.snappy : nil) { expanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "wifi")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(evidence.status == "passed" ? theme.accent : .secondary)
                        Text("普通联网验证").font(.caption.weight(.semibold))
                        Spacer()
                        StatusPill(text: live.connectivityLabel, tint: evidence.status == "failed" || evidence.status == "partial" ? .orange : theme.accent)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if expanded {
                    VStack(alignment: .leading, spacing: 8) {
                        HairlineDivider()
                        ForEach(evidence.samples) { sample in
                            HStack {
                                Image(systemName: sample.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                    .foregroundStyle(sample.ok ? theme.accent : .orange)
                                Text(sample.label)
                                Spacer()
                                Text(sample.summary).font(.caption.monospacedDigit()).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                            .font(.caption)
                        }
                    }
                    .padding(.top, 10)
                    .clipped()
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
                }
            }
        }
        .onChange(of: evidence.status, initial: true) { _, value in
            if value == "failed" || value == "partial" { expanded = true }
        }
    }
}

struct FaultPanel: View {
    let fault: FaultSnapshot
    var urgent: Bool
    var customTitle: String? = nil
    var externalExpanded: Binding<Bool>? = nil
    var roundTop: Bool = true
    var roundBottom: Bool = true
    var showBottomHairline: Bool = false
    var partTopGap: CGFloat = 0
    var partBottomGap: CGFloat = 0
    @GuardViewState private var localExpanded = false
    @GuardViewState private var copiedFault = false
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme
    var failed: [HealthCheck] { fault.checks.filter { fault.failedChecks.contains($0.id) } }
    var exitTimeout: Bool {
        failed.contains { $0.id == "exit" && $0.evidence.contains { $0.value.contains("探测超时") } }
    }

    private static let faultDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    private var expandedBinding: Binding<Bool> {
        externalExpanded ?? $localExpanded
    }

    var body: some View {
        let isExp = expandedBinding.wrappedValue
        LiquidGlassAccordion(
            isExpanded: expandedBinding,
            semanticTint: urgent ? Color.orange : nil,
            roundTop: roundTop,
            roundBottom: roundBottom,
            showBottomHairline: showBottomHairline,
            partTopGap: partTopGap,
            partBottomGap: partBottomGap
        ) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 7, height: 7)
                    .shadow(color: Color.orange.opacity(0.65), radius: 3)
                Text(customTitle ?? "最近故障")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(customTitle != nil ? Color.white.opacity(0.95) : Color.orange)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(Self.faultDateFormatter.string(from: Date(timeIntervalSince1970: fault.at)))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExp ? 90 : 0))
            }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                if !(fault.reason == "出口 IP 改变或探测超时" && failed.contains { $0.id == "exit" }),
                   !failed.contains(where: { readableReason($0.detail) == readableReason(fault.reason) }) {
                    Text(readableReason(fault.reason)).font(.caption).foregroundStyle(.white.opacity(0.86)).textSelection(.enabled)
                }
                ForEach(failed) { check in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(check.title).font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.94))
                        Text(readableReason(check.detail)).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                        ForEach(Array(check.evidence.enumerated()), id: \.offset) { _, row in
                            Text(row.label + "：" + row.value)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.65))
                }
                if exitTimeout { IncidentWiFiView(at: fault.at).id(fault.at) }
                if fault.failedChecks.isEmpty { Text("未取得可定位到单项的失败证据").font(.caption2).foregroundStyle(.secondary) }
                HStack {
                    Spacer()
                    Button {
                        let lines = [customTitle ?? "故障记录", readableReason(fault.reason)] + failed.map { "\($0.title): \(readableReason($0.detail))" }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
                        withAnimation(motion ? GuardTokens.snappy : nil) { copiedFault = true }
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            withAnimation(motion ? GuardTokens.snappy : nil) { copiedFault = false }
                        }
                    } label: {
                        Label(copiedFault ? "已复制摘要" : "复制故障摘要", systemImage: copiedFault ? "checkmark" : "doc.on.doc")
                            .font(.caption2.weight(.medium))
                    }
                    .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 2)
        }
        .onAppear { if externalExpanded == nil { localExpanded = urgent } }
        .onChange(of: fault.at) { _, _ in if externalExpanded == nil { localExpanded = urgent } }
    }
}

private struct IncidentWiFiView: View {
    let at: Double
    @GuardViewState private var reading = false
    @GuardViewState private var result: String?
    var body: some View {
        if let result {
            Text(result).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
        } else {
            Button(reading ? "正在读取 Wi-Fi 记录…" : "查看同期 Wi-Fi 记录") {
                reading = true
                Task {
                    do {
                        let time = Date(timeIntervalSince1970: at)
                        let entries = try await Task.detached { try WiFiIncident.observations(at: time) }.value
                        result = entries.isEmpty ? "同期系统日志中未见无线发送失败或漫游记录。" : entries.joined(separator: "\n")
                    } catch {
                        result = "无法读取同期系统日志。"
                    }
                }
            }
            .buttonStyle(GlassSecondaryButtonStyle(compact: true))
            .disabled(reading)
        }
    }
}

// MARK: - Built-In Pre-Flight Check Drawer (Replaces Jarring macOS Gray Confirmation Dialog!)

struct PreFlightConfirmDrawerBody: View {
    @ObservedObject var live: LiveStore
    let entry: GeoCountryInfo?
    let exit: GeoCountryInfo?
    let frontName: String
    let landingName: String
    let onCancel: () -> Void
    let onConfirm: () -> Void

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var printed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            GuardCard(padding: 12, accent: theme.accent) {
                VStack(alignment: .leading, spacing: 10) {
                    row("线路") {
                        HStack(spacing: 5) {
                            if let entry { CountryFlagBadge(iso: entry.iso, width: 13, height: 9) }
                            Text(frontName).lineLimit(1)
                            Image(systemName: "arrow.right").font(.system(size: 9, weight: .bold)).foregroundStyle(theme.accent)
                            if let exit { CountryFlagBadge(iso: exit.iso, width: 13, height: 9) }
                            Text(landingName).lineLimit(1)
                        }
                    }
                    HairlineDivider()
                    row("受保护目标") {
                        HStack(spacing: 6) {
                            if !live.selectedApplications.isEmpty {
                                OverlappingAppStack(apps: live.selectedApplications, guarded: false, chipSize: 20)
                            }
                            Text(live.companionTotalCount > 0
                                 ? "\(live.selectedApplications.count) 项，另含 \(live.companionTotalCount) 个辅助程序"
                                 : "\(live.selectedApplications.count) 项")
                        }
                    }
                    Text("启用时会重启这些应用，让它们只走固定出口。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            // The pass "prints": it feeds out from the top edge when the check opens.
            .scaleEffect(x: 1, y: printed || !motion ? 1 : 0.04, anchor: .top)
            .opacity(printed || !motion ? 1 : 0)
            .onAppear { withAnimation(motion ? GuardTokens.smooth.delay(0.12) : nil) { printed = true } }

            HStack(spacing: 10) {
                Button("取消", action: onCancel)
                    .buttonStyle(GlassSecondaryButtonStyle(fullWidth: true))
                    .keyboardShortcut(.cancelAction)

                Button {
                    onConfirm()
                } label: {
                    Label("确认并开始自检", systemImage: "shield.lefthalf.filled")
                }
                .buttonStyle(JewelProminentButtonStyle(fullWidth: true))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
    }

    private func row<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 66, alignment: .leading)
            content()
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.92))
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Raycast-Style ⌘K Quick Command Palette

struct CommandPaletteDrawerBody: View {
    @ObservedObject var live: LiveStore
    let onOpenDrawer: (SanctuaryDrawer) -> Void
    let onRecheck: () -> Void
    let onClose: () -> Void

    @AppStorage("guard.theme") private var themeID = "airbus"
    @AppStorage("guard.mapMode") private var mapMode = "globe"
    @AppStorage("guard.privacy") private var privacyMode = false
    @AppStorage("guard.sound") private var soundEnabled = true
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @Namespace private var paletteFocusNS
    @GuardViewState private var query = ""
    @GuardViewState private var selectedIndex = 0
    @FocusState private var searchFocused: Bool

    private struct PaletteCommand: Identifiable {
        let id: String
        let title: String
        var subtitle: String? = nil
        var keywords: String = ""
        let symbol: String
        let badge: String?
        let action: () -> Void
    }

    private var commands: [PaletteCommand] {
        var list: [PaletteCommand] = []
        if live.canArm {
            list.append(PaletteCommand(id: "arm", title: "检查并启用线路保护", keywords: "启用 启动 锁定", symbol: "shield.lefthalf.filled", badge: "启用") {
                onClose(); live.requestArm()
            })
        }
        if live.phase == "GUARDED" {
            list.append(PaletteCommand(id: "recheck", title: "立即复检全部防护", keywords: "复检 自检 出口", symbol: "dot.radiowaves.left.and.right", badge: "复检") {
                onRecheck()
            })
        }
        if live.canPause {
            list.append(PaletteCommand(id: "pause", title: "暂停线路保护", keywords: "暂停 解锁 停止", symbol: "pause.circle", badge: nil) {
                if live.phase == "GUARDED" || live.phase == "ORDINARY_LOCKED" { onOpenDrawer(.confirmPause) } else { onClose(); live.perform("pause") }
            })
        }
        list.append(PaletteCommand(id: "privacy", title: privacyMode ? "关闭隐私遮罩" : "开启隐私遮罩", keywords: "隐私 隐藏 IP", symbol: privacyMode ? "eye" : "eye.slash", badge: "⌥⌘P") {
            privacyMode.toggle(); onClose()
        })
        if live.connected {
            let ka = live.snapshot?.keepAwake == true
            list.append(PaletteCommand(id: "awake", title: ka ? "关闭保护中防休眠" : "开启保护中防休眠", keywords: "休眠 清醒", symbol: ka ? "moon" : "bolt.fill", badge: ka ? "开" : "关") {
                live.setKeepAwake(!ka); onClose()
            })
            let mesh = live.snapshot?.allowMeshLan == true
            list.append(PaletteCommand(id: "mesh-lan", title: mesh ? "关闭 Tailscale 组网内网放行" : "允许 Tailscale 组网内网放行", keywords: "Tailscale 组网 内网 SSH 100.64", symbol: "network", badge: mesh ? "开" : "关") {
                live.setAllowMeshLan(!mesh); onClose()
            })
        }
        list.append(PaletteCommand(id: "map", title: mapMode == "globe" ? "切换至暗夜平面地图" : "切换至 3D 地球视图", keywords: "地图 地球 平面", symbol: mapMode == "globe" ? "map" : "globe.americas", badge: mapMode == "globe" ? "平面" : "3D") {
            let next = (mapMode == "globe" ? "vector" : "globe")
            mapMode = next; live.showToast(next == "vector" ? "已切换至暗夜平面地图" : "已切换至 3D 地球视图"); onClose()
        })
        for t in FlightDeckTheme.allCases where t.rawValue != themeID {
            list.append(PaletteCommand(id: "theme-\(t.rawValue)", title: "切换主题：\(t.displayName)", keywords: "主题 配色 外观", symbol: "paintpalette", badge: t.displayName) {
                themeID = t.rawValue; live.showToast("已切换主题 · \(t.displayName)"); onClose()
            })
        }
        list.append(PaletteCommand(id: "sound", title: soundEnabled ? "关闭提示音" : "开启提示音", keywords: "声音 音效", symbol: soundEnabled ? "speaker.slash" : "speaker.wave.2", badge: soundEnabled ? "开" : "关") {
            soundEnabled.toggle(); if soundEnabled { GuardSoundEngine.lockConfirm() }; onClose()
        })
        for preset in live.presets where live.phase == "PAUSED" && !live.editingLocked {
            list.append(PaletteCommand(id: "preset-\(preset.id)", title: "载入方案：\(preset.name)", subtitle: "\(preset.chain.joined(separator: " → ")) · \(preset.expectedIP)", keywords: "方案 预设", symbol: "star.fill", badge: "方案") {
                live.applyPreset(preset); onOpenDrawer(.route)
            })
        }
        list.append(PaletteCommand(id: "nav-route", title: "双跳线路与方案", keywords: "线路 前置 落地 节点", symbol: "point.topleft.down.to.point.bottomright.curvepath", badge: "⌘2") { onOpenDrawer(.route) })
        list.append(PaletteCommand(id: "nav-apps", title: "受保护应用与 CLI", keywords: "应用 命令行 目标", symbol: "app.badge.checkmark", badge: "⌘3") { onOpenDrawer(.apps) })
        list.append(PaletteCommand(id: "nav-activity", title: "活动与故障记录", keywords: "日志 故障 时间线", symbol: "clock.arrow.circlepath", badge: "⌘4") { onOpenDrawer(.activity) })
        list.append(PaletteCommand(id: "nav-health", title: "防护自检", keywords: "健康 证据 矩阵", symbol: "checklist.checked", badge: nil) { onOpenDrawer(.health) })
        list.append(PaletteCommand(id: "nav-settings", title: "偏好设置", keywords: "设置 主题 代理 关于", symbol: "slider.horizontal.3", badge: "⌘,") { onOpenDrawer(.settings) })
        return list
    }

    private var filtered: [PaletteCommand] {
        guard !query.isEmpty else { return commands }
        return commands.filter { ($0.title + " " + ($0.subtitle ?? "") + " " + $0.keywords).localizedCaseInsensitiveContains(query) }
    }

    private func clampSelection() {
        if filtered.isEmpty {
            selectedIndex = 0
        } else if selectedIndex >= filtered.count {
            selectedIndex = filtered.count - 1
        } else if selectedIndex < 0 {
            selectedIndex = 0
        }
    }

    private func moveSelection(_ delta: Int) {
        guard !filtered.isEmpty else { return }
        let next = (selectedIndex + delta + filtered.count) % filtered.count
        withAnimation(motion ? GuardTokens.tactile : nil) {
            selectedIndex = next
        }
    }

    private func runSelected() {
        guard !filtered.isEmpty else { return }
        GuardHaptics.confirm()
        GuardSoundEngine.tick()
        let idx = min(max(0, selectedIndex), filtered.count - 1)
        filtered[idx].action()
    }

    @ViewBuilder
    private func paletteRow(idx: Int, cmd: PaletteCommand, isSelected: Bool) -> some View {
        Button {
            GuardHaptics.confirm()
            GuardSoundEngine.tick()
            cmd.action()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: cmd.symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isSelected ? .white.opacity(0.96) : .secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.white.opacity(isSelected ? 0.14 : 0.06), in: Circle())
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(cmd.title)
                        .font(.callout.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .white : .primary)
                    if let sub = cmd.subtitle, !sub.isEmpty {
                        Text(sub).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if let badge = cmd.badge {
                    Text(badge)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isSelected ? .white.opacity(0.92) : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(isSelected ? 0.16 : 0.075), in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.8)
                        )
                        .matchedGeometryEffect(id: "palette-focus-pill", in: paletteFocusNS)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .id(cmd.id)
        .buttonStyle(.plain)
        .onHover { inside in
            if inside && selectedIndex != idx {
                withAnimation(motion ? GuardTokens.tactile : nil) {
                    selectedIndex = idx
                }
            }
        }
        .staggeredReveal(index: idx)
        .flightScrollTransition(enabled: motion)
    }

    var body: some View {
        VStack(spacing: 0) {
            FocusedSearchField(
                placeholder: "输入指令、主题、地图或方案名…",
                text: $query,
                isFocused: $searchFocused
            )
            .onSubmit { runSelected() }
            .padding(.horizontal, 14)
            .padding(.top, 11)
            .padding(.bottom, 8)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 4) {
                        if filtered.isEmpty {
                            ActionableEmptyState(
                                symbol: "magnifyingglass",
                                title: "没有匹配的指令",
                                subtitle: "未找到包含「\(query)」的快捷指令",
                                actionTitle: "清空搜索",
                                onAction: {
                                    withAnimation(motion ? GuardTokens.snappy : nil) {
                                        query = ""
                                    }
                                }
                            )
                            .padding(.top, 22)
                        } else {
                            let clampedSel = min(selectedIndex, max(0, filtered.count - 1))
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { idx, cmd in
                                paletteRow(idx: idx, cmd: cmd, isSelected: idx == clampedSel)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                }
                .scrollVerticalFade(top: 8, bottom: 16)
                .onChange(of: selectedIndex) { _, newIdx in
                    if newIdx >= 0 && newIdx < filtered.count {
                        withAnimation(motion ? GuardTokens.tap : nil) {
                            proxy.scrollTo(filtered[newIdx].id, anchor: .center)
                        }
                    }
                }
            }

            HStack(spacing: 12) {
                Text("↑↓ 选择")
                Text("⏎ 执行")
                Spacer()
                Text("ESC 关闭")
            }
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.42))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .overlay(alignment: .top) { HairlineDivider() }
        }
        .onKeyPress(.upArrow) {
            moveSelection(-1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            moveSelection(1)
            return .handled
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
            clampSelection()
        }
        .onAppear {
            selectedIndex = 0
            searchFocused = true
        }
    }
}

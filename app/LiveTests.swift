import Foundation
import SwiftUI

actor TestSender {
    var replies: [LiveSnapshot]; var actions: [String] = []
    init(_ replies: [LiveSnapshot]) { self.replies = replies }
    func call(_ action: String, _ data: Data?) throws -> LiveSnapshot {
        actions.append(action)
        guard !replies.isEmpty else { throw NSError(domain: "test", code: 1) }
        return replies.removeFirst()
    }
    func recorded() -> [String] { actions }
}
@MainActor final class TestOpener {
    var count = 0; var fail = false
    func open(_ url: URL) throws {
        count += 1; precondition(url.path == "/Applications/Google Chrome.app")
        if fail { throw NSError(domain: "test open failure", code: 1) }
    }
}
@main struct DailyFlowTests {
    @MainActor static func main() async throws {
        var assertions = 0
        func check(_ condition: Bool, _ name: String) { precondition(condition, name); assertions += 1 }
        func settled(_ store: LiveStore) async throws {
            for _ in 0..<200 { if !store.busy { return }; try await Task.sleep(nanoseconds: 10_000_000) }
            fatalError("operation did not settle")
        }
        let json = #"{"phase":"PAUSED","backendVersion":2,"recoveryRevision":15,"configurationSupported":true,"configurationRevision":"v1","healthSupported":true,"cooldownSeconds":15,"capabilities":{"protectedBundleIDs":[],"applicationSelection":"signed-bundles","diagnosticBrowserBundleID":"com.google.Chrome","maxApplications":16,"browserPairingRequired":true,"remoteReceiptVerified":false},"browser":{"paired":true,"active":false,"connected":false,"pending":false,"coverage":"local only","scope":"paired"},"frontNodeID":"f","landingNodeID":"l","protectedApps":[{"path":"/Applications/Business.app","name":"Business","bundleID":"com.example.Business","teamID":"T","executable":"/Applications/Business.app/Contents/MacOS/Business","eligible":true}],"catalog":{"revision":"c","nodes":[{"id":"f","name":"Front","kind":"ss","provider":"local","reason":"","eligible":true},{"id":"l","name":"Exit","kind":"socks5","provider":"local","reason":"","eligible":true}],"apps":[{"path":"/Applications/Business.app","name":"Business","bundleID":"com.example.Business","teamID":"T","executable":"/Applications/Business.app/Contents/MacOS/Business","eligible":true}],"warnings":[],"ruleCount":379}}"#
        let base = try JSONDecoder().decode(LiveSnapshot.self, from: Data(json.utf8))
        let s = LiveStore(autoRefresh: false); s.receive(base)
        check(s.dailyReady && s.canArm && s.canProbe, "paired closed Chrome can start")
        check(s.browserConnectionLabel == "已配对 · 待启动", "closed is not disconnected fault")
        s.snapshot?.browser?.paired = false
        check(!s.canArm && s.startBlockReason != nil, "first pairing required")
        s.receive(base); s.snapshot?.startBlocked = "所选前置或落地节点已变化或不可用，请重新检查线路"
        check(!s.canArm && s.startBlockReason == "所选前置或落地节点已变化或不可用，请重新检查线路", "changed node blocks the start before pressing it")
        s.receive(base); s.snapshot?.capabilities = nil
        check(!s.canArm && !s.configurable && s.title == "后台待更新", "no invented capability")
        s.snapshot?.phase = "COOLDOWN"
        check(s.canPause && s.title == "网络已阻断", "older backend still allows safe pause")
        s.receive(base); s.snapshot?.protectedApps?[0].bundleID = "com.google.Chrome"
        check(!s.canArm, "unsupported saved app cannot start")
        s.receive(base); s.draft.apps.insert("/Other.app")
        check(!s.canProbe && !s.canArm && s.dirty, "unknown draft app rejected")
        s.receive(base); check(s.draft.apps.count == 2, "poll preserves unsaved edits")
        s.discardDraft(); check(!s.dirty && s.canProbe, "discard restores configuration")
        let business = "/Applications/Business.app"
        var learned = base
        learned.protectedApps?[0].declaredDomains = ["chatgpt.com"]
        learned.learnedDomains = [business: ["chatgpt.com", "auth.openai.com"]]
        s.receive(learned); s.discardDraft()
        let app = s.selectedApplications[0]
        check(s.automaticDomains(for: app) == ["chatgpt.com", "auth.openai.com"], "automatic domains merge signature and learned hosts once")
        check(!s.dirty, "automatic domains are not a draft edit")
        s.receive(base); s.discardDraft()
        s.draft.frontID = "l"; check(!s.canProbe, "same hop rejected"); s.discardDraft()
        s.draft.frontID = "missing"; check(!s.canProbe, "removed hop rejected"); s.discardDraft()
        var candidate = base
        candidate.candidate = ConfigurationCandidate(state: "ready", token: "t", expectedIP: "1.1.1.1", apps: base.protectedApps, expiresAt: Date().timeIntervalSince1970 + 60)
        s.receive(candidate); check(s.canCommit && !s.canArm, "review gates startup")
        s.snapshot?.candidate?.apps?[0].bundleID = "com.google.Chrome"; check(!s.canCommit, "unsupported candidate rejected")
        s.receive(candidate); s.snapshot?.candidate?.expiresAt = 1; check(!s.canCommit, "expired candidate rejected")
        s.receive(base); s.connected = false
        check(!s.canArm && !s.networkReleased && s.appStatus == "未核实", "disconnect removes assurance")
        s.receive(base); s.snapshot?.phase = "ORDINARY_LOCKED"; s.snapshot?.strictLaunchGateAvailable = true; s.snapshot?.networkReleased = true
        check(s.canArm && s.startButtonTitle == "重新检查并启用", "closed locked Chrome can start checking")
        check(s.appStatus == "启动已锁定" && s.networkStatus == "阻断已解除", "network and app separate")
        s.snapshot?.phase = "WAITING_FOR_CORE"; s.snapshot?.networkReleased = false
        check(s.title == "等待 Clash 启动" && s.networkStatus == "已阻断", "dependency wait is not ordinary connectivity")
        check(!s.canArm && s.canPause && s.appStatus == "启动已锁定", "dependency wait retains app lock and pause control")
        s.snapshot?.phase = "WAITING_FOR_NETWORK"
        check(s.title == "等待网络就绪" && s.networkStatus == "已阻断", "network wait is not a DNS probe failure")
        check(!s.canArm && s.canPause && s.appStatus == "启动已锁定", "network wait does not unlock business apps")
        s.snapshot?.phase = "BROWSER_CHECKING"
        check(!s.canArm && s.canPause && s.networkStatus == "应用联网已阻断", "restricted stage not business access")
        s.snapshot?.phase = "WAKE_BROWSER_CHECKING"; check(s.appStatus == "窗口保持冻结 · 等待复检", "wake is restricted")
        s.snapshot?.phase = "SLEEP_HOLD"; check(s.appStatus.contains("窗口已保留") && s.networkStatus == "已阻断", "sleep keeps windows blocked")
        check(!s.networkHold && s.subtitle.contains("唤醒"), "sleep hold waits for wake")
        s.snapshot?.holdKind = "network"; check(s.networkHold && s.subtitle.contains("网络就绪"), "network hold waits for network")
        s.snapshot?.holdKind = nil
        s.snapshot?.phase = "COOLDOWN"; check(s.cooldownDuration == 15 && s.subtitle.contains("15 秒"), "server owns timer")
        s.snapshot?.cooldownSeconds = nil; check(s.cooldownDuration == nil, "never invent timer")
        s.receive(base); s.discardDraft()
        var second = base.protectedApps![0]; second.path = "/Applications/Second.app"; second.bundleID = "com.example.Second"; second.name = "Second"
        s.catalog?.apps.append(second); s.draft.apps.insert(second.path)
        check(s.canProbe && s.draftApplications.count == 2, "multiple eligible applications can be checked")
        s.draft.apps.removeAll(); check(s.canProbe && s.draftApplications.isEmpty, "empty draft can be saved without inserting Chrome")
        var empty = base; empty.protectedApps = []; s.receive(empty); s.discardDraft()
        check(s.savedDraft.apps.isEmpty && !s.canArm, "empty saved list never defaults to diagnostic Chrome")
        s.receive(base); s.discardDraft(); s.snapshot?.phase = "BROWSER_CHECKING"
        check(s.appStatus == "启动已锁定 · 等待自检", "diagnostic execution does not unlock business apps")
        let ids = CheckGroup.all.flatMap(\.ids)
        check(Set(ids).count == 25 && ids.count == 25 && ids.contains("lan-proxy") && !ids.contains("remote-dns"), "local checks grouped exactly once")
        s.receive(base); s.snapshot?.phase = "GUARDED"
        s.snapshot?.checks = ids.map { HealthCheck(id: $0, title: $0, status: "passed", detail: "proof", evidence: []) }
        check(s.groupSummary(CheckGroup.all[0]) == "7/7 通过", "all seven route checks require evidence")
        s.snapshot?.checks?[0].status = "failed"; check(s.groupSummary(CheckGroup.all[0]) == "1 项异常", "failure wins")
        s.snapshot?.checks?[0].status = "stale"; check(s.groupSummary(CheckGroup.all[0]) == "结果已过期", "stale not passed")
        s.snapshot?.phase = "PAUSED"; check(s.groupSummary(CheckGroup.all[0]) == "已暂停", "paused not green")

        var restricted = base; restricted.phase = "BROWSER_CHECKING"; restricted.browser?.active = true
        let sender = TestSender([restricted, restricted, restricted]); let opener = TestOpener()
        let flow = LiveStore(autoRefresh: false, send: { try await sender.call($0, $1) }, browserOpener: { try opener.open($0) })
        flow.receive(base); flow.perform("arm"); flow.perform("arm"); try await settled(flow)
        check(await sender.recorded() == ["arm"] && opener.count == 0, "duplicate click sends one arm; daemon owns browser entry")
        await flow.refresh(); await flow.refresh()
        check(opener.count == 0 && flow.phase == "BROWSER_CHECKING", "refresh never reopens or releases")
        var locked = base; locked.phase = "ORDINARY_LOCKED"
        let rs = TestSender([restricted]); let ro = TestOpener()
        let recovery = LiveStore(autoRefresh: false, send: { try await rs.call($0, $1) }, browserOpener: { try ro.open($0) })
        recovery.receive(locked); recovery.perform("arm"); try await settled(recovery)
        check(await rs.recorded() == ["arm"] && ro.count == 0, "recovery never sends pause to bypass lock")
        var failed = base; failed.phase = "COOLDOWN"; failed.error = "DNS failed"
        let bs = TestSender([failed]); let bo = TestOpener()
        let bad = LiveStore(autoRefresh: false, send: { try await bs.call($0, $1) }, browserOpener: { try bo.open($0) })
        bad.receive(base); bad.perform("arm"); try await settled(bad)
        check(bo.count == 0 && bad.error == "DNS failed" && bad.phase == "COOLDOWN", "failed check never opens Chrome")
        let es = TestSender([restricted, restricted]); let eo = TestOpener(); eo.fail = true
        let broken = LiveStore(autoRefresh: false, send: { try await es.call($0, $1) }, browserOpener: { try eo.open($0) })
        broken.receive(base); broken.perform("arm"); try await settled(broken); await broken.refresh()
        check(eo.count == 0 && broken.connected && broken.error.isEmpty && broken.networkStatus == "应用联网已阻断", "UI never duplicates the daemon browser entry launch")
        s.receive(base); s.snapshot?.phase = "GUARDED"; s.snapshot?.browser?.completed = true; s.snapshot?.browser?.active = false; s.snapshot?.browser?.connected = false; s.snapshot?.browser?.checkedAt = 1
        check(s.browserConnectionLabel == "本轮启动自检通过", "closed Chrome does not invalidate activation evidence")
        check(s.appStatus == "已验证配置可联网", "business access uses completed activation proof")
        s.snapshot?.browser?.releasing = true; s.snapshot?.phase = "BROWSER_CHECKING"
        check(s.title == "正在恢复 Chrome", "release handshake is visible")

        // Phase 2 & 3 UI contracts: isolated-cdp, presets, idle exit, manual recheck
        var p3 = base
        p3.browser?.mode = "isolated-cdp"; p3.browser?.paired = true; p3.capabilities?.browserPairingRequired = false
        p3.idleExitMinutes = 20
        p3.presets = [RoutePreset(id: "p1", name: "主力美西", frontID: "f", landingID: "l", chain: ["Front", "Exit"], expectedIP: "24.249.30.21", apps: ["/Applications/Business.app"], savedAt: 1)]
        s.receive(p3)
        check(s.browserConnectionLabel == "独立 Chrome · 免配对", "isolated CDP mode shows zero-pairing label")
        s.applyPreset(p3.presets![0])
        check(s.draft.frontID == "f" && s.draft.landingID == "l" && s.draft.apps == Set(["/Applications/Business.app"]), "applying preset loads draft for fresh egress check")
        let ps = TestSender([p3, p3]); let po = TestOpener()
        let p3Store = LiveStore(autoRefresh: false, send: { try await ps.call($0, $1) }, browserOpener: { try po.open($0) })
        p3Store.receive(p3); p3Store.setIdleExit(minutes: 20); try await settled(p3Store)
        var guardedP3 = p3; guardedP3.phase = "GUARDED"
        p3Store.receive(guardedP3); p3Store.perform("recheck"); try await settled(p3Store)
        check(await ps.recorded() == ["set-idle-exit", "recheck"], "Phase 3 IPC actions dispatch cleanly")

        // UID-lock + native CLI + same-developer sibling pairing hints
        var p4 = p3
        p4.capabilities?.applicationSelection = "signed-bundles-and-cli"
        let claudeApp = ProtectedApplication(kind: "app", path: "/Applications/Claude.app", name: "Claude", bundleID: "com.anthropic.claudefordesktop", teamID: "Q6L2SF6YDW", executable: "/Applications/Claude.app/Contents/MacOS/Claude", matchPrefix: nil, eligible: true, reason: "")
        let claudeCLI = ProtectedApplication(kind: "cli", path: "/Users/alice/.local/bin/claude", name: "claude", bundleID: "com.anthropic.claude-code", teamID: "Q6L2SF6YDW", executable: "/Users/alice/.local/share/claude/versions/2.1.330", matchPrefix: "/Users/alice/.local/share/claude/versions/", eligible: true, reason: "")
        p4.protectedApps = [claudeApp]
        p4.catalog = ConfigurationCatalog(revision: "r2", nodes: base.catalog!.nodes, apps: [claudeApp, claudeCLI], warnings: [], ruleCount: 401)
        let cliStore = LiveStore(autoRefresh: false)
        cliStore.receive(p4)
        check(cliStore.dailyReady && cliStore.supports(claudeCLI) && claudeCLI.isCLI, "signed-bundles-and-cli capability supports native CLI targets")
        check(cliStore.suggestedSiblingTargets.map(\.path) == [claudeCLI.path], "selecting desktop app suggests same-TeamID CLI sibling")
        cliStore.draft.apps.insert(claudeCLI.path)
        check(cliStore.suggestedSiblingTargets.isEmpty, "once sibling is selected, pairing hint disappears")

        // Login Item (user LaunchAgent) enable/disable roundtrip
        let tmpAgents = FileManager.default.temporaryDirectory.appendingPathComponent("rg-agents-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpAgents) }
        check(!LoginItemManager.isEnabled(in: tmpAgents), "login item disabled initially")
        try LoginItemManager.setEnabled(true, appPath: "/Users/alice/Applications/线路保护.app", in: tmpAgents)
        check(LoginItemManager.isEnabled(in: tmpAgents), "login item creates LaunchAgent plist")
        let plistData = try Data(contentsOf: LoginItemManager.plistURL(in: tmpAgents))
        let plistObj = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        let progArgs = plistObj?["ProgramArguments"] as? [String] ?? []
        check(plistObj?["Label"] as? String == "local.routeguard.app" && progArgs.contains("--menubar-only"), "LaunchAgent launches silently in menu bar")
        try LoginItemManager.setEnabled(false, in: tmpAgents)
        check(!LoginItemManager.isEnabled(in: tmpAgents), "disabling login item removes LaunchAgent plist")

        // Keep-awake toggle IPC dispatch
        final class ActionBox: @unchecked Sendable { var actions: [String] = [] }
        let kaBox = ActionBox()
        let kaStore = LiveStore(autoRefresh: false, send: { action, _ in
            kaBox.actions.append(action)
            var updated = base
            updated.keepAwake = true
            return updated
        })
        kaStore.receive(base)
        kaStore.setKeepAwake(true)
        try? await Task.sleep(nanoseconds: 50_000_000)
        check(kaBox.actions == ["set-keep-awake"] && kaStore.snapshot?.keepAwake == true, "setKeepAwake dispatches IPC and updates snapshot")

        // Idle input filter: synthetic events are only constructed, never posted.
        func mouse(_ type: CGEventType, dx: Int64, dy: Int64) -> CGEvent {
            let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .left)!
            e.setIntegerValueField(.mouseEventDeltaX, value: dx); e.setIntegerValueField(.mouseEventDeltaY, value: dy); return e
        }
        check(!InputActivityMonitor.isRealInput(type: .mouseMoved, event: mouse(.mouseMoved, dx: 0, dy: 0)), "zero-delta keep-alive move is not input")
        check(InputActivityMonitor.isRealInput(type: .mouseMoved, event: mouse(.mouseMoved, dx: 3, dy: 0)), "real pointer movement is input")
        check(InputActivityMonitor.isRealInput(type: .leftMouseDown, event: mouse(.leftMouseDown, dx: 0, dy: 0)), "click is input")
        let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        check(InputActivityMonitor.isRealInput(type: .keyDown, event: key), "key press is input")
        let still = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0)!
        check(!InputActivityMonitor.isRealInput(type: .scrollWheel, event: still), "empty scroll is not input")
        check(!InputActivityMonitor.isRealInput(type: .null, event: key), "null events are not input")
        // Hop countries come only from real IPs: no address or no entry means unknown, never a guessed default.
        check(GuardGeoEngine.host(of: "203.0.113.9:37001") == "203.0.113.9", "endpoint port stripped")
        check(GuardGeoEngine.host(of: "203.0.113.9") == "203.0.113.9", "bare address kept")
        check(GuardGeoEngine.host(of: "") == nil && GuardGeoEngine.host(of: nil) == nil, "empty endpoint has no host")
        check(GuardGeoEngine.locate(ip: nil) == nil && GuardGeoEngine.locate(ip: "not-an-ip") == nil, "no usable IP is unknown")
        check(GuardGeoEngine.country(iso: "us").iso == "US" && GuardGeoEngine.country(iso: "US").chineseName == "美国", "country name from locale")
        check(GuardGeoEngine.country(iso: "ZZ").lon == nil, "no invented map position")
        s.receive(base)
        check(s.frontGeo == nil && s.exitGeo == nil, "snapshot without real IPs shows no country")
        // Protected duration is shown only while guarded and only from the backend's own start time.
        var guardedSnap = base; guardedSnap.phase = "GUARDED"; guardedSnap.guardedSince = 1_000
        s.receive(guardedSnap)
        func at(_ seconds: Double) -> String? { s.protectedDurationText(at: Date(timeIntervalSince1970: 1_000 + seconds)) }
        check(at(30) == "不到 1 分钟" && at(14 * 60) == "14 分钟", "minutes")
        check(at(2 * 3600 + 14 * 60) == "2 小时 14 分" && at(3 * 86400 + 2 * 3600) == "3 天 2 小时", "hours and days")
        guardedSnap.guardedSince = nil; s.receive(guardedSnap)
        check(at(60) == nil, "older backend without a start time shows none")
        var pausedSnap = base; pausedSnap.guardedSince = 1_000; s.receive(pausedSnap)
        check(at(60) == nil, "not shown when not guarded")
        // Every family of states has its own menu bar shape.
        let shapes = ["GUARDED", "PAUSED", "BLOCKED", "BROWSER_CHECKING", "SLEEP_HOLD"].map { phase -> String in
            var snap = base; snap.phase = phase; s.receive(snap); return s.symbol
        }
        check(Set(shapes).count == shapes.count, "distinct menu bar glyphs")
        // Backend reasons read as Chinese; a trailing detail is kept, unknown text is shown unchanged.
        check(readableReason("PF verification failed") == "防火墙规则校验失败", "exact reason translated")
        check(readableReason("fixed core not ready: timeout") == "固定链路核心未就绪：timeout", "detail kept after translation")
        check(readableReason("something new") == "something new", "unknown reason shown as is")
        // Every check group has a matrix row label.
        check(CheckGroup.all.allSatisfy { !$0.shortTitle.isEmpty } && Set(CheckGroup.all.map(\.shortTitle)).count == CheckGroup.all.count, "matrix row per group")
        // Sun position for the day/night side: solstice declination and noon longitude within ~2°.
        func utc(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }
        let june = GuardGeoEngine.subsolarPoint(at: utc("2026-06-21T12:00:00Z"))
        check(abs(june.lat - 23.44) < 2 && abs(june.lon) < 2, "June solstice noon over Greenwich")
        let december = GuardGeoEngine.subsolarPoint(at: utc("2026-12-21T06:00:00Z"))
        check(abs(december.lat + 23.44) < 2 && abs(december.lon - 90) < 2, "December solstice, 06:00 UTC over 90°E")
        // Flap codes pass through at most three preceding letters and always end on the target.
        check(SolariFlapCode.flapSequence(from: "H", to: "J") == ["I", "J"], "short hop shows the letter between")
        check(SolariFlapCode.flapSequence(from: "A", to: "U") == ["R", "S", "T", "U"], "long hop shows the last three")
        check(SolariFlapCode.flapSequence(from: "U", to: "U") == ["U"] && SolariFlapCode.flapSequence(from: "-", to: "A") == ["A"], "same or adjacent letter flips once")
        // Route origin: a chosen city wins; otherwise the system time zone's city; unknown zones give none.
        let homeDefaults = UserDefaults(suiteName: "routeguard.tests.home")!
        homeDefaults.removePersistentDomain(forName: "routeguard.tests.home")
        let la = TimeZone(identifier: "America/Los_Angeles")!
        check(GuardGeoEngine.localOrigin(timeZone: la, defaults: homeDefaults)?.city == "洛杉矶", "auto follows time zone")
        homeDefaults.set("shanghai", forKey: GuardGeoEngine.homeSettingKey)
        let chosen = GuardGeoEngine.localOrigin(timeZone: la, defaults: homeDefaults)
        check(chosen?.city == "上海", "chosen city wins")
        homeDefaults.set("auto", forKey: GuardGeoEngine.homeSettingKey)
        check(GuardGeoEngine.localOrigin(timeZone: TimeZone(identifier: "Africa/Abidjan")!, defaults: homeDefaults) == nil, "unknown zone has no origin")
        // Two hops in one country are drawn apart; hops in different countries stay on their centres.
        let us = GuardGeoEngine.country(iso: "US"), jp = GuardGeoEngine.country(iso: "JP")
        let spread = GuardGeoEngine.hopPositions(entry: us, exit: us)
        check(spread.front!.lon < spread.exit!.lon, "same-country hops spread apart")
        let apart = GuardGeoEngine.hopPositions(entry: jp, exit: us)
        check(apart.front!.lon == jp.lon && apart.exit!.lon == us.lon, "different countries stay on centres")
        check(GuardGeoEngine.ownerShortName("Cox Communications Inc.") == "Cox", "owner short name")
        // Same-country dual hops promote distinct node callsigns; cross-country stays 2-letter ISO.
        check(GuardGeoEngine.smartHopHeadline(iso: "US", displayName: "🇺🇸 DMIT", sameCountry: true) == "DMIT", "same-country promotes front callsign")
        check(GuardGeoEngine.smartHopHeadline(iso: "US", displayName: "🇺🇸 Cox02", sameCountry: true) == "COX", "same-country promotes exit callsign without digits")
        check(GuardGeoEngine.smartHopHeadline(iso: "US", displayName: "US-DMIT-LAX", sameCountry: true) == "DMIT", "same-country skips redundant ISO prefix")
        check(GuardGeoEngine.smartHopHeadline(iso: "HK", displayName: "🇭🇰 HKG01", sameCountry: false) == "HK", "cross-country keeps 2-letter ISO")
        check(GuardGeoEngine.smartHopHeadline(iso: "SG", displayName: "🇸🇬 新加坡 01", sameCountry: true) == "SG", "non-ASCII name falls back cleanly to ISO")
        // Stage 4 preflight JSON contract & Stage 5 native copy verification.
        let sampleJSON = Data("""
        {"ready":false,"items":[{"id":"xcode_clt","title":"Xcode 命令行工具","reason":"用于编译","passed":true,"detail":"已安装"},{"id":"santa_fda","title":"Santa 权限","reason":"用于拦截","passed":false,"detail":"未开启","actionKind":"open_settings","actionLabel":"打开系统设置","actionValue":"x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles","showsToggleDiagram":true},{"id":"chrome","title":"Chrome","reason":"用于核验","passed":true}]}
        """.utf8)
        let decodedPreflight = try PreflightReport.decode(from: sampleJSON)
        check(!decodedPreflight.ready && decodedPreflight.passedCount == 2 && decodedPreflight.primaryMissing?.id == "santa_fda", "preflight JSON decodes and picks primary missing item")
        check(decodedPreflight.orderedForProgressBar.map(\.id) == ["xcode_clt", "chrome", "santa_fda"], "progress bar orders passed items before missing focus")
        // The real preflight.py output decodes with the app's contract (passed values depend on the machine).
        if let script = ProcessInfo.processInfo.environment["ROUTEGUARD_PREFLIGHT"] {
            let process = Process(); let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); process.arguments = ["-I", script, "--json"]
            process.standardOutput = pipe
            try process.run(); let output = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            let live = try PreflightReport.decode(from: output)
            check(live.items.map(\.id) == ["xcode_clt", "clash_tun", "santa_ext", "santa_fda", "chrome", "daemon"], "preflight.py output decodes with all six items in order")
            check(live.ready == live.items.allSatisfy(\.passed), "preflight.py ready matches its items")
        }
        check(FirstUseTourStep.allCases.count == 6, "first-use tour has 6 steps")
        check(FirstUseTourStep.allCases.filter(\.allowsCutoutPassthrough) == [.routeGlobe, .armProtection], "only globe and final arm button allow underlying cutout passthrough")
        check(FirstUseTourStep.allCases.allSatisfy { !$0.title.contains("起飞") && !$0.title.contains("航程") && !$0.detail.contains("主控台") }, "tour copy stays faithful to RouteGuard native terminology")
        // A quick request leaves other controls still; a slow one dims them after 0.3 s, and only one runs at a time.
        let slow = LiveStore(autoRefresh: false, send: { _, _ in try await Task.sleep(nanoseconds: 600_000_000); return base }, browserOpener: { _ in })
        slow.receive(base)
        slow.perform("set-keep-awake", parameters: ["enabled": true])
        check(slow.busy && !slow.showsBusy && slow.canArm, "request in flight does not dim controls at once")
        slow.perform("arm")
        check(slow.operation == "set-keep-awake", "second request waits while one is in flight")
        try await Task.sleep(nanoseconds: 400_000_000)
        check(slow.showsBusy && !slow.canArm, "slow request dims controls")
        try await settled(slow)
        check(!slow.showsBusy, "controls return when the request ends")
        // An unchanged status reply must not redraw; a changed one must.
        let quiet = LiveStore(autoRefresh: false); quiet.receive(base)
        var redraws = 0
        let redrawWatch = quiet.objectWillChange.sink { redraws += 1 }
        quiet.receive(base)
        check(redraws == 0, "identical status reply publishes nothing")
        var changed = base; changed.phase = "GUARDED"
        quiet.receive(changed)
        check(redraws > 0 && quiet.phase == "GUARDED", "changed status reply still publishes")
        redrawWatch.cancel()
        print("\(assertions) daily UI and action-flow assertions passed")
    }
}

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
@main struct DailyFlowTests {
    @MainActor static func main() async throws {
        var assertions = 0
        func check(_ condition: Bool, _ name: String) {
            if !condition {
                fputs("ASSERTION FAILED: \(name)\n", stderr)
                fflush(stderr)
                exit(1)
            }
            assertions += 1
        }
        func settled(_ store: LiveStore) async throws {
            for _ in 0..<200 { if !store.busy { return }; try await Task.sleep(nanoseconds: 10_000_000) }
            fatalError("operation did not settle")
        }
        let json = #"{"phase":"PAUSED","recoveryRevision":62,"configurationRevision":"v1","cooldownSeconds":15,"capabilities":{"diagnosticBrowserBundleID":"com.google.Chrome","maxApplications":16},"browser":{"chromeAvailable":true,"active":false,"coverage":"local only","scope":"isolated"},"frontNodeID":"f","landingNodeID":"l","protectedApps":[{"path":"/Applications/Business.app","name":"Business","bundleID":"com.example.Business","teamID":"T","executable":"/Applications/Business.app/Contents/MacOS/Business","eligible":true}],"catalog":{"revision":"c","nodes":[{"id":"f","name":"Front","kind":"ss","provider":"local","reason":"","eligible":true},{"id":"l","name":"Exit","kind":"socks5","provider":"local","reason":"","eligible":true}],"apps":[{"path":"/Applications/Business.app","name":"Business","bundleID":"com.example.Business","teamID":"T","executable":"/Applications/Business.app/Contents/MacOS/Business","eligible":true}],"warnings":[],"ruleCount":379}}"#
        let base = try JSONDecoder().decode(LiveSnapshot.self, from: Data(json.utf8))
        let s = LiveStore(autoRefresh: false); s.receive(base)
        check(s.dailyReady && s.canArm && s.canProbe, "installed closed Chrome can start")
        check(s.browserConnectionLabel == "独立 Chrome · 就绪", "closed Chrome is ready, not a fault")
        s.snapshot?.browser?.chromeAvailable = false
        check(!s.canArm && s.startBlockReason == "未找到 Google Chrome，无法执行独立自检", "Chrome is required for the self-check")
        s.receive(base); s.snapshot?.startBlocked = "所选前置或落地节点已变化或不可用，请重新检查线路"
        check(!s.canArm && s.startBlockReason == "所选前置或落地节点已变化或不可用，请重新检查线路", "changed node blocks the start before pressing it")
        s.receive(base); s.snapshot?.recoveryRevision = LiveStore.backendRevision - 1
        check(!s.canArm && !s.configurable && s.title == "后台待更新", "a backend of another revision is not used")
        s.snapshot?.phase = "COOLDOWN"
        check(s.canPause && s.title == "网络已阻断", "a backend of another revision still allows safe pause")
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
        check(!s.canArm && !s.networkReleased, "disconnect removes assurance")
        s.receive(base); s.snapshot?.phase = "ORDINARY_LOCKED"; s.snapshot?.strictLaunchGateAvailable = true; s.snapshot?.networkReleased = true
        check(s.canArm && s.startButtonTitle == "重新检查并启用", "closed locked Chrome can start checking")
        s.snapshot?.phase = "WAITING_FOR_CORE"; s.snapshot?.networkReleased = false
        check(s.title == "等待 Clash 启动", "dependency wait is not ordinary connectivity")
        check(!s.canArm && s.canPause, "dependency wait retains app lock and pause control")
        s.snapshot?.phase = "WAITING_FOR_NETWORK"
        check(s.title == "等待网络就绪", "network wait is not a DNS probe failure")
        check(!s.canArm && s.canPause, "network wait does not unlock business apps")
        s.snapshot?.phase = "BROWSER_CHECKING"
        check(!s.canArm && s.canPause, "restricted stage not business access")
        s.snapshot?.phase = "SLEEP_HOLD"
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
        let ids = CheckGroup.all.flatMap(\.ids)
        check(Set(ids).count == 25 && ids.count == 25 && ids.contains("lan-proxy") && !ids.contains("remote-dns"), "local checks grouped exactly once")
        s.receive(base); s.snapshot?.phase = "GUARDED"
        s.snapshot?.checks = ids.map { HealthCheck(id: $0, title: $0, status: "passed", detail: "proof", evidence: []) }
        check(s.groupSummary(CheckGroup.all[0]) == "7/7 通过", "all seven route checks require evidence")
        s.snapshot?.checks?[0].status = "failed"; check(s.groupSummary(CheckGroup.all[0]) == "1 项异常", "failure wins")
        s.snapshot?.checks?[0].status = "stale"; check(s.groupSummary(CheckGroup.all[0]) == "结果已过期", "stale not passed")
        s.snapshot?.phase = "PAUSED"; check(s.groupSummary(CheckGroup.all[0]) == "已暂停", "paused not green")

        var restricted = base; restricted.phase = "BROWSER_CHECKING"; restricted.browser?.active = true
        let sender = TestSender([restricted, restricted, restricted])
        let flow = LiveStore(autoRefresh: false, send: { try await sender.call($0, $1) })
        flow.receive(base); flow.perform("arm"); flow.perform("arm"); try await settled(flow)
        check(await sender.recorded() == ["arm"], "duplicate click sends one arm")
        await flow.refresh(); await flow.refresh()
        check(flow.phase == "BROWSER_CHECKING", "refresh keeps the check running")
        var locked = base; locked.phase = "ORDINARY_LOCKED"
        let rs = TestSender([restricted])
        let recovery = LiveStore(autoRefresh: false, send: { try await rs.call($0, $1) })
        recovery.receive(locked); recovery.perform("arm"); try await settled(recovery)
        check(await rs.recorded() == ["arm"], "recovery never sends pause to bypass lock")
        var failed = base; failed.phase = "COOLDOWN"; failed.error = "DNS failed"
        let bs = TestSender([failed])
        let bad = LiveStore(autoRefresh: false, send: { try await bs.call($0, $1) })
        bad.receive(base); bad.perform("arm"); try await settled(bad)
        check(bad.error == "DNS failed" && bad.phase == "COOLDOWN", "failed check reports the backend error")
        s.receive(base); s.snapshot?.phase = "GUARDED"; s.snapshot?.browser?.completed = true; s.snapshot?.browser?.active = false; s.snapshot?.browser?.checkedAt = 1
        check(s.browserConnectionLabel == "本轮启动自检通过", "closed Chrome does not invalidate activation evidence")

        // Presets, idle exit, manual recheck
        var p3 = base
        p3.idleExitMinutes = 20
        p3.presets = [RoutePreset(id: "p1", name: "主力美西", frontID: "f", landingID: "l", chain: ["Front", "Exit"], expectedIP: "24.249.30.21", apps: ["/Applications/Business.app"], savedAt: 1)]
        s.receive(p3)
        s.applyPreset(p3.presets![0])
        check(s.draft.frontID == "f" && s.draft.landingID == "l" && s.draft.apps == Set(["/Applications/Business.app"]), "applying preset loads draft for fresh egress check")
        let ps = TestSender([p3, p3])
        let p3Store = LiveStore(autoRefresh: false, send: { try await ps.call($0, $1) })
        p3Store.receive(p3); p3Store.setIdleExit(minutes: 20); try await settled(p3Store)
        var guardedP3 = p3; guardedP3.phase = "GUARDED"
        p3Store.receive(guardedP3); p3Store.perform("recheck"); try await settled(p3Store)
        check(await ps.recorded() == ["set-idle-exit", "recheck"], "Phase 3 IPC actions dispatch cleanly")

        // UID-lock + native CLI + same-developer sibling pairing hints
        var p4 = p3
        let claudeApp = ProtectedApplication(kind: "app", path: "/Applications/Claude.app", name: "Claude", bundleID: "com.anthropic.claudefordesktop", teamID: "Q6L2SF6YDW", executable: "/Applications/Claude.app/Contents/MacOS/Claude", matchPrefix: nil, eligible: true, reason: "")
        let claudeCLI = ProtectedApplication(kind: "cli", path: "/Users/alice/.local/bin/claude", name: "claude", bundleID: "com.anthropic.claude-code", teamID: "Q6L2SF6YDW", executable: "/Users/alice/.local/share/claude/versions/2.1.330", matchPrefix: "/Users/alice/.local/share/claude/versions/", eligible: true, reason: "")
        p4.protectedApps = [claudeApp]
        p4.catalog = ConfigurationCatalog(revision: "r2", nodes: base.catalog!.nodes, apps: [claudeApp, claudeCLI], warnings: [], ruleCount: 401)
        let cliStore = LiveStore(autoRefresh: false)
        cliStore.receive(p4)
        check(cliStore.dailyReady && cliStore.supports(claudeCLI) && claudeCLI.isCLI, "native CLI targets are supported")
        check(cliStore.suggestedSiblingTargets.map(\.path) == [claudeCLI.path], "selecting desktop app suggests same-TeamID CLI sibling")
        cliStore.draft.apps.insert(claudeCLI.path)
        check(cliStore.suggestedSiblingTargets.isEmpty, "once sibling is selected, pairing hint disappears")

        // Self-signed / ad-hoc desktop apps (empty teamID) are supported as hash-locked apps without triggering false sibling hints
        let selfSignedApp = ProtectedApplication(kind: "app", path: "/Applications/T3 Code (Beta).app", name: "T3 Code (Beta)", bundleID: "com.t3tools.t3code", teamID: "", executable: "/Applications/T3 Code (Beta).app/Contents/MacOS/T3 Code (Beta)", matchPrefix: nil, eligible: true, reason: "")
        check(cliStore.supports(selfSignedApp) && selfSignedApp.isHashLockedApp && !selfSignedApp.isCLI, "self-signed desktop apps are supported as hash-locked targets")
        var p4Self = p4
        p4Self.protectedApps = [selfSignedApp]
        p4Self.catalog = ConfigurationCatalog(revision: "r3", nodes: base.catalog!.nodes, apps: [selfSignedApp, claudeCLI], warnings: [], ruleCount: 401)
        let selfStore = LiveStore(autoRefresh: false)
        selfStore.receive(p4Self)
        check(selfStore.suggestedSiblingTargets.isEmpty, "empty teamID never triggers spurious sibling pairing")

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

        // Tailscale / CGNAT mesh LAN toggle IPC dispatch
        let meshBox = ActionBox()
        let meshStore = LiveStore(autoRefresh: false, send: { action, _ in
            meshBox.actions.append(action)
            var updated = base
            updated.allowMeshLan = true
            return updated
        })
        meshStore.receive(base)
        meshStore.setAllowMeshLan(true)
        try? await Task.sleep(nanoseconds: 50_000_000)
        check(meshBox.actions == ["set-allow-mesh-lan"] && meshStore.snapshot?.allowMeshLan == true, "setAllowMeshLan dispatches IPC and updates snapshot")

        // Idle input filter: synthetic events are only constructed, never posted.
        // Headless macOS CI runners without WindowServer return nil from CGEvent constructors; skip cleanly there.
        let eventSource = CGEventSource(stateID: .privateState)
        func mouse(_ type: CGEventType, dx: Int64, dy: Int64) -> CGEvent? {
            guard let e = CGEvent(mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: .zero, mouseButton: .left) else {
                return nil
            }
            e.setIntegerValueField(.mouseEventDeltaX, value: dx)
            e.setIntegerValueField(.mouseEventDeltaY, value: dy)
            return e
        }
        if let zeroMove = mouse(.mouseMoved, dx: 0, dy: 0),
           let realMove = mouse(.mouseMoved, dx: 3, dy: 0),
           let click = mouse(.leftMouseDown, dx: 0, dy: 0),
           let key = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true),
           let still = CGEvent(scrollWheelEvent2Source: eventSource, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0) {
            check(!InputActivityMonitor.isRealInput(type: .mouseMoved, event: zeroMove), "zero-delta keep-alive move is not input")
            check(InputActivityMonitor.isRealInput(type: .mouseMoved, event: realMove), "real pointer movement is input")
            check(InputActivityMonitor.isRealInput(type: .leftMouseDown, event: click), "click is input")
            check(InputActivityMonitor.isRealInput(type: .keyDown, event: key), "key press is input")
            check(!InputActivityMonitor.isRealInput(type: .scrollWheel, event: still), "empty scroll is not input")
            check(!InputActivityMonitor.isRealInput(type: .null, event: key), "null events are not input")
        } else {
            print("Note: skipping synthetic CGEvent checks (headless runner without WindowServer)")
        }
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
        check(readableReason("Application effective execution decision is not BLOCK: 1 file changed") == "应用启动未被拦截：1 file changed", "block mismatch detail kept after translation")
        check(readableReason("monitor-lease-expired").contains("睡眠守护"), "monitor-lease-expired translated")
        check(readableReason("DNS failed") == "线路 DNS 解析失败", "DNS failed translated")
        check(readableReason("something new") == "something new", "unknown reason shown as is")
        check(eventName("APP_UPDATED_ON_STOP_REPREPARED").contains("重新核验"), "new stop-update event translated")
        check(eventName("DOMAIN_REMOVED").contains("已学网域"), "domain-remove event translated")
        check(eventName("PROXY_CLIENT_UPDATED").contains("代理核心"), "proxy-client-updated event translated")

        // Universal Mihomo proxy client summary decoding & paused-only switch dispatch
        let proxyBox = ActionBox()
        let proxyStore = LiveStore(autoRefresh: false, send: { action, _ in
            proxyBox.actions.append(action)
            var updated = base
            updated.proxyClient = ProxyClientSummary(id: "mihomo-party", name: "Clash Party / Mihomo Party", controller: "127.0.0.1:9090", originalConfig: "/Users/alice/config.yaml", tun: "utun88", corePath: nil, hasSecret: true)
            return updated
        })
        proxyStore.receive(base)
        proxyStore.selectProxyClient(id: "mihomo-party")
        try await settled(proxyStore)
        check(proxyBox.actions == ["proxy-select"] && proxyStore.snapshot?.proxyClient?.id == "mihomo-party", "selectProxyClient dispatches proxy-select while paused")
        check(eventName("RECOVERY_WAITING_FOR_NETWORK").contains("等待物理网络就绪"), "recovery wait event translated")

        // Live progress polling works during arm, and domain-remove / domain-clear dispatch cleanly while PAUSED.
        var checkingMut = base; checkingMut.phase = "BROWSER_CHECKING"; checkingMut.browser?.active = true
        var guardedMut = base; guardedMut.phase = "GUARDED"
        let checkingSnap = checkingMut
        let guardedDone = guardedMut
        let progressStore = LiveStore(autoRefresh: false, send: { action, _ in
            if action == "arm" {
                try await Task.sleep(nanoseconds: 150_000_000)
                return guardedDone
            }
            return checkingSnap
        })
        progressStore.receive(base)
        progressStore.perform("arm")
        await progressStore.refresh()
        check(progressStore.phase == "BROWSER_CHECKING", "status progress poll updates UI while arm is in flight")
        try await settled(progressStore)
        check(progressStore.phase == "GUARDED", "arm final reply wins over in-flight progress polls")

        let dmBox = ActionBox()
        let dmStore = LiveStore(autoRefresh: false, send: { action, _ in
            dmBox.actions.append(action)
            return base
        })
        dmStore.receive(base)
        dmStore.removeLearnedDomain(app: business, host: "auth.openai.com")
        try await settled(dmStore)
        dmStore.clearLearnedDomains(app: business)
        try await settled(dmStore)
        check(dmBox.actions == ["domain-remove", "domain-clear"], "domain management IPC actions dispatch cleanly")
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
        check(GuardGeoEngine.smartHopHeadline(iso: "US", displayName: "🇺🇸 落地-Verizon(主用)", sameCountry: true) == "VERIZON", "7-letter carrier callsign is preserved without awkward truncation")

        // Unified compact status titles, honest About status, draft preset cycling, unread faults, and single-source nav
        let uiStore = LiveStore(autoRefresh: false)
        var uiSnap = base
        uiSnap.faultHistoryCount = 3
        uiSnap.phase = "GUARDED"
        uiStore.seenFaultCount = -1
        uiStore.receive(uiSnap)
        check(!uiStore.hasUnreadFaults, "historical faults already present at startup do not leave permanent alert dot while guarded")
        uiSnap.faultHistoryCount = 4
        uiStore.receive(uiSnap)
        check(uiStore.hasUnreadFaults, "new fault increments unread fault indicator")
        uiStore.markFaultsSeen()
        check(!uiStore.hasUnreadFaults, "opening activity/faults marks historical faults read")
        uiSnap.phase = "COOLDOWN"; uiSnap.reason = "DNS failed"; uiStore.receive(uiSnap)
        check(uiStore.compactStatusTitle == "断网冷却" && uiStore.activeFaultSummary == "线路 DNS 解析失败", "cooldown exposes compact title and translated fault reason")
        check(!uiStore.aboutStatusSubtitle.contains("保护已就绪"), "about status never reports ready during cooldown")
        uiSnap.phase = "ORDINARY_LOCKED"; uiStore.receive(uiSnap)
        check(uiStore.compactStatusTitle == "应用已锁定" && uiStore.aboutStatusSubtitle.contains("应用已锁定"), "ordinary locked is never mislabeled as standby or ready")
        uiSnap.phase = "WAITING_FOR_CORE"; uiStore.receive(uiSnap)
        check(uiStore.compactStatusTitle == "等待核心", "waiting for core has distinct compact title")
        uiSnap.phase = "WAITING_FOR_NETWORK"; uiStore.receive(uiSnap)
        check(uiStore.compactStatusTitle == "等待联网", "waiting for network has distinct compact title")
        uiSnap.phase = "RESTORING"; uiStore.receive(uiSnap)
        check(uiStore.compactStatusTitle == "恢复联网中", "restoring has distinct compact title")
        uiSnap.phase = "SLEEP_HOLD"; uiSnap.holdKind = "network"; uiStore.receive(uiSnap)
        check(uiStore.compactStatusTitle == "网络冻结", "network hold distinguishes itself from sleep hold")
        uiSnap.holdKind = nil; uiStore.receive(uiSnap)
        check(uiStore.compactStatusTitle == "休眠冻结", "sleep hold reports sleep freeze")

        var presetSnap = base
        presetSnap.catalog?.nodes.append(ConfigNode(id: "f2", name: "Front2", kind: "ss", provider: "local", reason: "", eligible: true))
        presetSnap.presets = [
            RoutePreset(id: "p1", name: "方案一", frontID: "f", landingID: "l", chain: ["Front", "Exit"], expectedIP: "1.1.1.1", apps: ["/Applications/Business.app"], savedAt: 1),
            RoutePreset(id: "p2", name: "方案二", frontID: "f2", landingID: "l", chain: ["Front2", "Exit"], expectedIP: "2.2.2.2", apps: ["/Applications/Business.app"], savedAt: 2),
        ]
        uiStore.receive(presetSnap)
        let firstCycle = uiStore.cycleDraftPreset(1)
        let secondCycle = uiStore.cycleDraftPreset(1)
        check(firstCycle?.id == "p2" && secondCycle?.id == "p1", "draft preset cycling advances through presets instead of getting stuck on snapshot")
        uiStore.navigateToSection(.routes)
        check(uiStore.drawerRequest == .route, "navigateToSection routes opens route drawer directly")
        let prevClose = uiStore.closeDrawerRequest
        uiStore.navigateToSection(.protection)
        check(uiStore.drawerRequest == nil && uiStore.closeDrawerRequest == prevClose + 1, "navigateToSection protection triggers closeDrawerRequest")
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
        // Self-contained bundled installer AppleScript quoting & error normalization.
        check(LiveStore.shellSingleQuoted("/Applications/线路保护.app/a'b") == "'/Applications/线路保护.app/a'\\''b'", "shell single quoting escapes embedded apostrophes safely")
        let installScript = LiveStore.bundledInstallAppleScript(
            installerPath: "/Applications/线路保护.app/Contents/Resources/tools/install_bundled.py",
            payloadPath: "/Applications/线路保护.app/Contents/Resources/payload/backend.tar",
            uid: 501
        )
        check(installScript.contains("--user-uid 501") && installScript.contains("with administrator privileges"), "bundled installer AppleScript runs privileged python with explicit uid")
        check(LiveStore.parseBackendInstallerError(status: 1, stderr: "execution error: User canceled. (-128)", stdout: "") == nil, "user canceling admin prompt produces no scary error")
        check(LiveStore.parseBackendInstallerError(status: 1, stderr: "0:120: execution error: RuntimeError: Clash Verge 的 TUN 模式未开启 (1)", stdout: "") == "Clash Verge 的 TUN 模式未开启", "installer error parser strips AppleScript wrapper and returns clean Chinese cause")
        // A quick request leaves other controls still; a slow one dims them after 0.3 s, and only one runs at a time.
        let slow = LiveStore(autoRefresh: false, send: { _, _ in try await Task.sleep(nanoseconds: 600_000_000); return base })
        slow.receive(base)
        slow.perform("set-keep-awake", parameters: ["enabled": true])
        check(slow.busy && !slow.showsBusy && slow.canArm, "request in flight does not dim controls at once")
        slow.perform("arm")
        check(slow.operation == "set-keep-awake", "second request waits while one is in flight")
        try await Task.sleep(nanoseconds: 400_000_000)
        check(slow.showsBusy && !slow.canArm, "slow request dims controls")
        try await settled(slow)
        check(!slow.showsBusy, "controls return when the request ends")
        // Pause can interrupt an in-flight arm operation cleanly without being blocked by busy.
        final class ActionLog: @unchecked Sendable {
            private let lock = NSLock()
            var items: [String] = []
            func append(_ value: String) { lock.lock(); items.append(value); lock.unlock() }
        }
        let armLog = ActionLog()
        let interruptible = LiveStore(autoRefresh: false, send: { action, _ in
            armLog.append(action)
            if action == "arm" {
                try await Task.sleep(nanoseconds: 500_000_000)
                var checking = base; checking.phase = "CHECKING"; return checking
            }
            return base
        })
        interruptible.receive(base)
        interruptible.perform("arm")
        check(interruptible.operation == "arm" && interruptible.canPause, "in-flight arm keeps pause enabled for immediate cancel")
        interruptible.perform("pause")
        check(interruptible.operation == "pause" && !interruptible.canPause, "pause supersedes arm and disables duplicate pause")
        try await settled(interruptible)
        check(armLog.items == ["arm", "pause"] && interruptible.phase == "PAUSED", "cancelling in-flight arm settles cleanly into PAUSED")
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
        // Liquid Glass optical engine: spring convergence, press morph optics, and 16-byte Metal uniform layout.
        var spring = LiquidSpring(x: 0)
        var maxX = 0.0
        var stillMoving = true
        for _ in 0..<240 {
            stillMoving = spring.step(to: 1.0, omega: LiquidSpring.pressOmega, zeta: LiquidSpring.pressZeta, dt: 1.0 / 60.0)
            maxX = max(maxX, spring.x)
            if !stillMoving { break }
        }
        check(!stillMoving && spring.x == 1.0 && spring.v == 0.0 && maxX > 1.03, "underdamped liquid press spring overshoots slightly and settles cleanly to zero velocity")
        let restLens = LiquidOpticsMath.morphLens(press: 0.0, center: .zero, restSize: CGSize(width: 22, height: 18), lensSize: CGSize(width: 32, height: 26), frostAtRest: 1.0)
        let activeLens = LiquidOpticsMath.morphLens(press: 1.0, center: .zero, restSize: CGSize(width: 22, height: 18), lensSize: CGSize(width: 32, height: 26), frostAtRest: 1.0)
        check(restLens.frost > 0.95 && activeLens.frost < 0.01 && activeLens.refract > restLens.refract && activeLens.dispersion > restLens.dispersion, "pressed liquid glass morphs from frosted pill to clear refracting & dispersing lens")
        check(MemoryLayout<LiquidLensUniforms>.stride == 256, "Metal LiquidLensUniforms stays strictly 16-byte SIMD4 aligned (16 x float4)")
        let bridgeDepth = LiquidOpticsMath.smoothUnion(0.0, 0.0, softness: 12.0)
        check(abs(bridgeDepth - (-3.0)) < 1e-6, "polynomial smoothUnion metaball creates exact -k/4 liquid neck depth")
        let pulled = LiquidOpticsMath.pullOffset(dx: 120.0, dy: 0.0, reach: 6.5)
        check(pulled.x > 6.0 && pulled.x <= 6.5 && abs(pulled.y) < 1e-6, "gel PULL resistance curve smoothly saturates within reach")
        var hoverY = LiquidSpring(x: 1.0)
        var hoverPeak = 1.0
        for _ in 0..<240 {
            _ = hoverY.step(to: 1.045, omega: LiquidSpring.hoverYOmega, zeta: LiquidSpring.hoverYZeta, dt: 1.0 / 60.0)
            hoverPeak = max(hoverPeak, hoverY.x)
        }
        check(hoverPeak > 1.052 && abs(hoverY.x - 1.045) < 1e-3, "out-of-phase hover droplet spring exhibits expressive overshoot and settles cleanly")
        check(LiquidGlassTabsRepresentable.trackWidth(for: ["常规", "隐私", "主题"], badgeIndex: nil) > 130, "Metal GlassTabs calculates positive deterministic track layout for Chinese titles")
        let popupCtrl = LiquidPopupController()
        var pickedPopupID = ""
        popupCtrl.present(
            id: "test.city",
            anchorRect: CGRect(x: 200, y: 300, width: 96, height: 26),
            items: [
                LiquidPopupItem(id: "auto", title: "按系统时区", isSelected: true),
                LiquidPopupItem(id: "taipei", title: "台北"),
            ]
        ) { pickedPopupID = $0 }
        check(popupCtrl.session?.id == "test.city" && popupCtrl.session?.items.count == 2, "LiquidPopupController opens grow-popup session cleanly")
        popupCtrl.select("taipei")
        check(pickedPopupID == "taipei" && popupCtrl.session == nil, "LiquidPopupController dispatches selection and dismisses cleanly")
        check(GuardTokens.cardRadius == 16 && GuardTokens.innerRadius == 16 && GuardTokens.compactCardRadius == 12, "Single-layer GlassCard geometry uses calibrated concentric 16pt / 12pt radii")
        print("\(assertions) daily UI and action-flow assertions passed")
    }
}

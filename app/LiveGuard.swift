import SwiftUI
import AppKit
import Combine
import Darwin

struct LiveEvent: Decodable, Identifiable, Sendable, Equatable {
    var at: Double
    var event: String
    var reason: String?
    var error: String?
    var id: String { "\(at)-\(event)" }
}
struct LeakEvidence: Decodable, Sendable, Equatable {
    var checkedAt: Double
    var ok: Bool
    var physicalTCPBlocked: Bool
    var physicalDNSBlocked: Bool
    var physicalIPv6Blocked: Bool
}
struct ProtectedApplication: Codable, Identifiable, Sendable, Equatable {
    var kind: String?
    var path: String
    var name: String
    var bundleID: String
    var teamID: String
    var executable: String
    var matchPrefix: String?
    var extraPrefixes: [String]?
    var declaredDomains: [String]?
    var eligible: Bool?
    var reason: String?
    var id: String { path }
    var isCLI: Bool { kind == "cli" }
    var isHashLockedApp: Bool { !isCLI && teamID.isEmpty }
    var companionCount: Int { extraPrefixes?.count ?? 0 }
}
struct InspectTargetReply: Decodable, Sendable {
    var target: ProtectedApplication?
    var error: String?
}
enum LoginItemManager {
    static let label = "local.routeguard.app"
    static func plistURL(in launchAgentsDir: URL? = nil) -> URL {
        let dir = launchAgentsDir ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        return dir.appendingPathComponent("\(label).plist")
    }
    static func isEnabled(in launchAgentsDir: URL? = nil) -> Bool {
        FileManager.default.fileExists(atPath: plistURL(in: launchAgentsDir).path)
    }
    static func setEnabled(_ enabled: Bool, appPath: String? = nil, in launchAgentsDir: URL? = nil) throws {
        let url = plistURL(in: launchAgentsDir)
        let fm = FileManager.default
        if enabled {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let resolvedApp: String = {
                if let appPath, !appPath.isEmpty { return appPath }
                let installed = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/线路保护.app").path
                if fm.fileExists(atPath: installed) { return installed }
                return Bundle.main.bundlePath
            }()
            let dict: [String: Any] = [
                "Label": label,
                "ProgramArguments": ["/usr/bin/open", "-g", "-a", resolvedApp, "--args", "--menubar-only"],
                "RunAtLoad": true,
                "LimitLoadToSessionType": "Aqua",
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            try data.write(to: url, options: .atomic)
        } else if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
    }
}
struct ConfigNode: Decodable, Identifiable, Sendable, Equatable {
    var id, name, kind, provider, reason: String
    var eligible: Bool
    var frontEligible, landingEligible: Bool?
    var landingReason: String?
    var supportsFront: Bool { frontEligible ?? eligible }
    var supportsLanding: Bool { landingEligible ?? eligible }
}
struct ConfigurationCatalog: Decodable, Sendable, Equatable {
    var revision: String
    var nodes: [ConfigNode]
    var apps: [ProtectedApplication]
    var warnings: [String]
    var ruleCount: Int
}
struct ConfigurationCandidate: Decodable, Sendable, Equatable {
    var state: String
    var token: String?
    var expectedIP: String?
    var frontIP: String?
    var landingIP: String?
    var chain: [String]?
    var apps: [ProtectedApplication]?
    var expiresAt: Double?
    var error: String?
}
struct CheckEvidence: Decodable, Sendable, Equatable { var label: String; var value: String }
struct HealthCheck: Decodable, Identifiable, Sendable, Equatable {
    var id: String; var title: String; var status: String
    var checkedAt: Double?; var detail: String; var evidence: [CheckEvidence]
}
struct FaultSnapshot: Decodable, Sendable, Equatable {
    var at: Double; var reason: String; var checks: [HealthCheck]; var failedChecks: [String]
}
struct RecoveryState: Decodable, Sendable, Equatable {
    var phase: String; var networkBlocked: Bool; var appsExited: Bool?; var remainingPids: [Int]
    var launchLocked: Bool; var networkRestored: Bool; var frozenCount: Int
    var networkReleased: Bool?
}
struct ConnectivitySample: Decodable, Identifiable, Sendable, Equatable {
    var service: String; var ok: Bool; var ip: String?; var code: Int; var stage: String
    var timing: [String: Double?]
    var id: String { service }
    var label: String { URL(string: service)?.host ?? service }
    var summary: String {
        if ok { return ip ?? "请求通过" }
        let location = ["dns":"DNS 解析", "connect":"连接建立", "tls":"TLS 握手", "certificate":"证书验证", "response":"响应读取"][stage] ?? "请求"
        return location + (code == 28 ? "超时" : "失败")
    }
}
struct OrdinaryConnectivity: Decodable, Sendable, Equatable {
    var status: String; var checkedAt: Double?; var samples: [ConnectivitySample]
}
struct BrowserEvidence: Decodable, Sendable, Equatable {
    var completed: Bool?
    var chromeAvailable: Bool
    var active: Bool
    var checkedAt: Double?; var coverage: String; var scope: String
}
struct GuardCapabilities: Decodable, Sendable, Equatable {
    var diagnosticBrowserBundleID: String?
    var maxApplications: Int
}
struct RoutePreset: Decodable, Identifiable, Sendable, Equatable {
    var id: String
    var name: String
    var frontID: String
    var landingID: String
    var chain: [String]
    var expectedIP: String
    var apps: [String]
    var savedAt: Double?
}
struct FaultHistoryReply: Decodable, Sendable {
    var faults: [FaultSnapshot]
}
struct LiveSnapshot: Decodable, Sendable, Equatable {
    var diagnosticBrowserPids: [Int]?
    var recoveryRevision: Int?
    var capabilities: GuardCapabilities?
    var browser: BrowserEvidence?
    var phase: String
    var checks: [HealthCheck]?
    var lastFault: FaultSnapshot?
    var recovery: RecoveryState?
    var frontEndpoint: String?
    var landingEndpoint: String?
    var proxyClient: ProxyClientSummary?
    var configurationRevision: String?
    var protectedApps: [ProtectedApplication]?
    var frontNodeID: String?
    var landingNodeID: String?
    var catalog: ConfigurationCatalog?
    var candidate: ConfigurationCandidate?
    var reason: String?
    var startBlocked: String?
    var error: String?
    var gateError: String?
    var strictLaunchGateAvailable: Bool?
    var cooldownRemaining: Int?
    var cooldownSeconds: Int?
    var networkRestored: Bool?
    var networkReleased: Bool?
    var ordinaryConnectivity: OrdinaryConnectivity?
    var expectedIP: String?
    var chain: [String]?
    var protectedPids: [Int]?
    var idleExitMinutes: Int?
    var idleSource: String?
    var holdKind: String?
    var guardedSince: Double?
    var learnedDomains: [String: [String]]?
    var learningError: String?
    var keepAwake: Bool?
    var allowMeshLan: Bool?
    var presets: [RoutePreset]?
    var faultHistoryCount: Int?
    var leaks: LeakEvidence?
    var events: [LiveEvent]?
}
struct ProxyClientSummary: Decodable, Equatable {
    var id: String
    var name: String
    var controller: String
    var originalConfig: String
    var tun: String
    var corePath: String?
    var hasSecret: Bool?
}
struct ProxyClientCandidate: Decodable, Identifiable, Equatable {
    var id: String
    var name: String
    var installed: Bool
    var appPath: String
    var running: Bool
    var tunEnabled: Bool
    var tunDevice: String
    var controller: String
    var originalConfig: String
    var corePath: String
    var ready: Bool
    var reason: String
    var active: Bool
}
struct ProxyClientsReply: Decodable {
    var clients: [ProxyClientCandidate]
    var current: ProxyClientSummary
}
enum GuardSocket {
    static func callRaw(_ action: String, payload suppliedPayload: Data? = nil) throws -> Data {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "Guard", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建本机通信连接"]) }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 125, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        let name = Array("/var/run/local.routeguard/control.sock".utf8CString)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in raw.copyBytes(from: name.map { UInt8(bitPattern: $0) }) }
        let connected = withUnsafePointer(to: &address) { ptr in ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard connected == 0 else { throw NSError(domain: "Guard", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法连接本机保护后台"]) }
        var uid: uid_t = 0; var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == 0 else { throw NSError(domain: "Guard", code: 3, userInfo: [NSLocalizedDescriptionKey: "后台身份未通过验证"]) }
        let payload = suppliedPayload ?? Data(("{\"action\":\"" + action + "\"}\n").utf8)
        let written = payload.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard written == payload.count else { throw NSError(domain: "Guard", code: 4, userInfo: [NSLocalizedDescriptionKey: "发送控制指令到本机后台失败"]) }
        var data = Data(); var buf = [UInt8](repeating: 0, count: 16384)
        while data.count < 4_194_304 {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw NSError(domain: "Guard", code: 5, userInfo: [NSLocalizedDescriptionKey: "后台未在时限内响应；保护状态未核实"]) }
            data.append(contentsOf: buf.prefix(n)); if data.contains(10) { break }
        }
        return data
    }
    private struct ErrorOnlyReply: Decodable { var error: String }
    static func call(_ action: String, payload suppliedPayload: Data? = nil) throws -> LiveSnapshot {
        let data = try callRaw(action, payload: suppliedPayload)
        do {
            return try JSONDecoder().decode(LiveSnapshot.self, from: data)
        } catch {
            if let errReply = try? JSONDecoder().decode(ErrorOnlyReply.self, from: data) {
                let msg: String
                switch errReply.error {
                case "control request failed":
                    msg = "后台正在执行耗时操作，控制请求未在时限内完成，请稍后重试"
                case "control capacity exceeded":
                    msg = "后台控制队列繁忙，请稍后重试"
                default:
                    msg = readableReason(errReply.error)
                }
                throw NSError(domain: "GuardAction", code: 6, userInfo: [NSLocalizedDescriptionKey: msg])
            }
            throw NSError(domain: "GuardDecode", code: 7, userInfo: [NSLocalizedDescriptionKey: "后台返回数据格式异常，正在重新同步状态"])
        }
    }
}

enum GuardSection: String, CaseIterable, Identifiable {
    case protection = "保护", routes = "线路", applications = "应用", activity = "活动"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .protection: return "shield.lefthalf.filled"
        case .routes: return "point.3.connected.trianglepath.dotted"
        case .applications: return "square.stack.3d.up"
        case .activity: return "clock.arrow.circlepath"
        }
    }
}
struct ConfigurationDraft: Equatable {
    var frontID = ""
    var landingID = ""
    var apps: Set<String> = []
}
struct CheckGroup: Identifiable {
    var id: String
    var title: String
    /// Row label in the compact check matrix.
    var shortTitle: String
    var ids: [String]
    static let all = [
        CheckGroup(id: "route", title: "线路与出口", shortTitle: "线路", ids: ["network", "main-core", "core", "tun", "chain", "exit", "dns"]),
        CheckGroup(id: "network", title: "网络隔离", shortTitle: "隔离", ids: ["firewall", "app-route", "lan-proxy", "udp", "ipv6-policy", "tcp-leak", "dns-leak", "ipv6-leak", "dns-tcp-leak"]),
        CheckGroup(id: "launch", title: "应用与启动", shortTitle: "启动", ids: ["launch", "launch-proof", "integrity"]),
        CheckGroup(id: "browser", title: "浏览器启动自检", shortTitle: "浏览器", ids: ["privacy", "browser", "browser-dns", "webrtc"]),
        CheckGroup(id: "service", title: "后台与配置", shortTitle: "后台", ids: ["power", "configuration"])
    ]
}
/// Real user input for idle exit. Counts keys, clicks, scrolls and pointer movement with an
/// actual displacement; zero-delta or null events (remote-desktop keep-alives) do not count.
final class InputActivityMonitor: @unchecked Sendable {
    private(set) var lastRealInput = Date()
    private var tap: CFMachPort?
    static var authorized: Bool { CGPreflightListenEventAccess() }
    static func requestAccess() { _ = CGRequestListenEventAccess() }
    var running: Bool { tap != nil && Self.authorized }
    var idleSeconds: Double { max(0, Date().timeIntervalSince(lastRealInput)) }

    static func isRealInput(type: CGEventType, event: CGEvent) -> Bool {
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return event.getIntegerValueField(.mouseEventDeltaX) != 0 || event.getIntegerValueField(.mouseEventDeltaY) != 0
        case .scrollWheel:
            return event.getIntegerValueField(.scrollWheelEventDeltaAxis1) != 0 || event.getIntegerValueField(.scrollWheelEventDeltaAxis2) != 0
        case .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return true
        default:
            return false
        }
    }

    /// Starts once permission exists; safe to call repeatedly (e.g. after the user grants access).
    func start() {
        guard tap == nil, Self.authorized else { return }
        let types: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
                                    .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let created = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                              eventsOfInterest: mask, callback: { _, type, event, info in
            if let info {
                let monitor = Unmanaged<InputActivityMonitor>.fromOpaque(info).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = monitor.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                } else if InputActivityMonitor.isRealInput(type: type, event: event) {
                    monitor.lastRealInput = Date()
                }
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: context) else { return }
        tap = created
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, created, 0), .commonModes)
        CGEvent.tapEnable(tap: created, enable: true)
    }
}
@MainActor final class LiveStore: ObservableObject {
    typealias Sender = @Sendable (String, Data?) async throws -> LiveSnapshot
    private let send: Sender
    @Published var snapshot: LiveSnapshot?
    @Published var catalog: ConfigurationCatalog?
    @Published var connected = false
    @Published var operation: String? {
        didSet {
            guard (operation == nil) != (oldValue == nil) else { return }
            if pollTicker != nil { schedulePolling() }
            busyRevealTask?.cancel()
            if operation == nil { showsBusy = false; return }
            busyRevealTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled, let self, self.operation != nil else { return }
                self.showsBusy = true
            }
        }
    }
    /// Controls dim only when a request is still running after 0.3 s, so a quick round trip leaves every
    /// other control still. `busy` still serialises requests from the first instant (see `perform`).
    @Published private(set) var showsBusy = false
    private var busyRevealTask: Task<Void, Never>?
    @Published var error = ""
    @Published var connectionError = ""
    @Published var page: GuardSection = .protection
    @Published var draft = ConfigurationDraft()
    @Published var initializedDraft = false
    @Published var showReview = false
    @Published var confirmStart = false
    @Published var notice = ""
    @Published var toastMessage = ""
    @Published var searchRequest = 0
    /// A drawer another surface (menu bar, menus) asked the main window to show; consumed by the main window.
    @Published var drawerRequest: SanctuaryDrawer?
    /// Incremented when another surface asks the main window to close any open drawer (e.g. ⌘1).
    @Published var closeDrawerRequest = 0
    /// Number of historical faults already acknowledged by opening the activity/faults drawer.
    @Published var seenFaultCount: Int = {
        let key = "guard.seenFaultCount"
        return UserDefaults.standard.object(forKey: key) as? Int ?? -1
    }()
    private static let seenFaultCountKey = "guard.seenFaultCount"

    /// Reference-type cache so computed geo/ASN lookups never re-query offline MMDB on every SwiftUI frame.
    private final class GeoLookupCache {
        var frontEndpoint: String?
        var frontGeo: GeoCountryInfo?
        var frontNetwork: (number: Int, organization: String)?
        var exitIP: String?
        var exitGeo: GeoCountryInfo?
        var exitNetwork: (number: Int, organization: String)?
    }
    private let geoCache = GeoLookupCache()
    @Published var history: [LiveEvent] = []
    @Published var persistentFaults: [FaultSnapshot] = []
    @Published var proxyClients: [ProxyClientCandidate] = []
    @Published var loadingProxyClients = false
    /// Prerequisite checklist from the bundled preflight.py, the same check scripts/install.command runs.
    @Published var preflightReport: PreflightReport? = nil
    @Published var installingBackend = false
    @Published var backendInstallError = ""
    var preflightLoader: (@Sendable () async -> PreflightReport?)? = nil

    static var bundledInstallerScriptURL: URL? {
        Bundle.main.url(forResource: "install_bundled", withExtension: "py", subdirectory: "tools")
    }
    static var bundledPayloadURL: URL? {
        Bundle.main.url(forResource: "backend", withExtension: "tar", subdirectory: "payload")
    }
    static var hasBundledBackendInstaller: Bool {
        bundledInstallerScriptURL != nil && bundledPayloadURL != nil
    }
    static var isRunningFromDiskImage: Bool {
        Bundle.main.bundlePath.hasPrefix("/Volumes/")
    }

    static func shellSingleQuoted(_ raw: String) -> String {
        "'\(raw.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    static func appleScriptEscaped(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    static func bundledInstallAppleScript(installerPath: String, payloadPath: String, uid: uid_t) -> String {
        let shell = "/usr/bin/python3 -I \(shellSingleQuoted(installerPath)) --user-uid \(uid) --payload \(shellSingleQuoted(payloadPath))"
        return "do shell script \"\(appleScriptEscaped(shell))\" with administrator privileges with prompt \"线路保护需要管理员权限以安装或更新本机保护后台服务。\""
    }

    static func parseBackendInstallerError(status: Int32, stderr: String, stdout: String) -> String? {
        if stderr.contains("(-128)") || stderr.localizedCaseInsensitiveContains("user canceled") || stderr.contains("用户已取消") {
            return nil
        }
        let combined = [stderr, stdout].joined(separator: "\n")
        let lines = combined
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for line in lines.reversed() {
            var cleaned = line
            if let range = cleaned.range(of: #" \(-?\d+\)$"#, options: .regularExpression) {
                cleaned.removeSubrange(range)
            }
            if let range = cleaned.range(of: #"^\d+:\d+:\s*execution error:\s*"#, options: .regularExpression) {
                cleaned.removeSubrange(range)
            }
            for prefix in ["RuntimeError:", "ValueError:", "SystemExit:"] {
                if cleaned.hasPrefix(prefix) {
                    cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                }
            }
            if !cleaned.isEmpty {
                return cleaned
            }
        }
        return "后台安装失败（退出码 \(status)）"
    }

    /// Runs the bundled root installer via native macOS administrator authorization dialog.
    func installOrUpgradeBackend() {
        guard !installingBackend else { return }
        guard let installerURL = Self.bundledInstallerScriptURL, let payloadURL = Self.bundledPayloadURL else {
            backendInstallError = "当前应用包未内置后台安装组件"
            return
        }
        let wasConnected = connected
        let uid = getuid()
        let script = Self.bundledInstallAppleScript(installerPath: installerURL.path, payloadPath: payloadURL.path, uid: uid)
        installingBackend = true
        backendInstallError = ""
        error = ""

        Task {
            let outcome = await Task.detached { () -> (status: Int32, stdout: String, stderr: String) in
                let process = Process()
                let stdinPipe = Pipe()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-"]
                process.standardInput = stdinPipe
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                do {
                    try process.run()
                } catch {
                    return (-1, "", error.localizedDescription)
                }
                if let data = script.data(using: .utf8) {
                    stdinPipe.fileHandleForWriting.write(data)
                }
                try? stdinPipe.fileHandleForWriting.close()
                let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (
                    process.terminationStatus,
                    String(data: outData, encoding: .utf8) ?? "",
                    String(data: errData, encoding: .utf8) ?? ""
                )
            }.value

            installingBackend = false
            if outcome.status == 0 {
                backendInstallError = ""
                await refresh()
                refreshPreflight()
                showToast(wasConnected ? "后台保护服务已更新" : "后台保护服务已安装")
            } else if let message = Self.parseBackendInstallerError(status: outcome.status, stderr: outcome.stderr, stdout: outcome.stdout) {
                backendInstallError = message
                error = message
            }
        }
    }
    /// Runs Contents/Resources/tools/preflight.py --json. A run that fails is logged and leaves the last
    /// report in place; it never reports the machine as ready.
    static func bundledPreflight() async -> PreflightReport? {
        await Task.detached { () -> PreflightReport? in
            func run(_ tool: String, _ arguments: [String]) -> (status: Int32, output: Data)? {
                let process = Process(); let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: tool); process.arguments = arguments
                process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { return nil }
                let output = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (process.terminationStatus, output)
            }
            // Without the command line tools /usr/bin/python3 is only a stub that opens an install
            // dialog, so preflight.py cannot run: this one item is reported from here.
            guard run("/usr/bin/xcode-select", ["-p"])?.status == 0 else {
                return PreflightReport(ready: false, items: [.init(
                    id: "xcode_clt", title: "Xcode 命令行工具", reason: "后台与睡眠守护由系统 Python 运行，它随命令行工具安装。",
                    passed: false, detail: "未安装", actionKind: .copyCommand, actionLabel: "一键复制安装指令",
                    actionValue: "xcode-select --install", secondaryLabel: nil, secondaryValue: nil,
                    commandPreview: "xcode-select --install", showsToggleDiagram: nil, helpSteps: nil)])
            }
            guard let script = Bundle.main.url(forResource: "preflight", withExtension: "py", subdirectory: "tools") else {
                NSLog("RouteGuard preflight: preflight.py missing from the app bundle"); return nil
            }
            guard let result = run("/usr/bin/python3", ["-I", script.path, "--json"]), result.status == 0 else {
                NSLog("RouteGuard preflight: preflight.py did not run"); return nil
            }
            do { return try PreflightReport.decode(from: result.output) }
            catch { NSLog("RouteGuard preflight: unreadable report: \(error)"); return nil }
        }.value
    }
    func refreshPreflight() {
        guard let loader = preflightLoader else { return }
        Task { @MainActor in
            if let report = await loader() {
                preflightReport = report
            }
        }
    }
    private var polling = false
    private var sequence = 0
    private var observedCandidate: String?
    private var pollTicker: AnyCancellable?
    private var pollInterval: TimeInterval = 0
    private var inputTicker: AnyCancellable?
    private var activationObservers: [AnyCancellable] = []
    private var toastTask: Task<Void, Never>?
    let inputMonitor = InputActivityMonitor()
    init(autoRefresh: Bool = true, send: @escaping Sender = { action, payload in
        try await Task.detached { try GuardSocket.call(action, payload: payload) }.value
    }) {
        self.send = send
        if autoRefresh {
            preflightLoader = { await LiveStore.bundledPreflight() }
            inputMonitor.start()
            inputTicker = Timer.publish(every: 15, tolerance: 1.5, on: .main, in: .common).autoconnect().sink { [weak self] _ in
                self?.reportInputActivity()
            }
            let center = NotificationCenter.default
            activationObservers = [
                NSApplication.didBecomeActiveNotification,
                NSApplication.didResignActiveNotification,
                NSWindow.didBecomeKeyNotification,
                NSWindow.didChangeOcclusionStateNotification,
            ].map {
                center.publisher(for: $0).sink { [weak self] _ in self?.schedulePolling() }
            }
            schedulePolling()
        }
    }
    /// Every second while the window is visible in front or a transition is under way; every 5 s otherwise (the
    /// menu bar icon still follows). Re-evaluated after every poll and whenever the app or window visibility changes,
    /// so the timer itself never wakes more often than the chosen interval.
    private var desiredPollInterval: TimeInterval {
        let hasVisibleWindow = NSApp?.windows.contains {
            $0.isVisible && !$0.isMiniaturized && $0.canBecomeMain && $0.occlusionState.contains(.visible)
        } ?? false
        let foreground = hasVisibleWindow && (NSApp?.isActive ?? false)
        let transitional = busy || ["CHECKING", "BROWSER_CHECKING", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING", "COOLDOWN", "RESTORING", "BLOCKED", "WAITING_FOR_CORE", "WAITING_FOR_NETWORK"].contains(phase)
        return foreground || transitional ? 1 : 5
    }
    private func schedulePolling() {
        let interval = desiredPollInterval
        guard interval != pollInterval else { return }
        let speedingUp = interval < pollInterval
        pollInterval = interval
        pollTicker = Timer.publish(every: interval, tolerance: interval * 0.1, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            Task { [weak self] in
                await self?.refresh()
                self?.schedulePolling()
            }
        }
        if speedingUp { Task { await refresh() } }
    }
    var busy: Bool { operation != nil }
    var phase: String { connected ? snapshot?.phase ?? "UNKNOWN" : "UNAVAILABLE" }
    /// The backend built from the same source as this app; `tests/test_preflight.py` keeps it equal to the daemon's.
    static let backendRevision = 62
    /// Any revision of this backend: enough to pause it safely and to show its state.
    var supported: Bool { connected && snapshot?.recoveryRevision != nil }
    /// App and backend are installed together, so one revision match covers every capability.
    var dailyReady: Bool { supported && snapshot?.recoveryRevision == LiveStore.backendRevision }
    var configurable: Bool { dailyReady }
    func supports(_ app: ProtectedApplication) -> Bool { dailyReady && !app.bundleID.isEmpty && app.bundleID != snapshot?.capabilities?.diagnosticBrowserBundleID && app.eligible != false }
    var savedAppsSupported: Bool { !selectedApplications.isEmpty && selectedApplications.count <= (snapshot?.capabilities?.maxApplications ?? 0) && selectedApplications.allSatisfy { supports($0) } }
    var chromeAvailable: Bool { snapshot?.browser?.chromeAvailable == true }
    var browserConnectionLabel: String {
        guard connected else { return "未核实" }
        guard dailyReady else { return "后台待更新" }
        if snapshot?.browser?.completed == true && phase == "GUARDED" { return "本轮启动自检通过" }
        if snapshot?.browser?.active == true { return "独立 Chrome 自检中" }
        return chromeAvailable ? "独立 Chrome · 就绪" : "未找到 Chrome"
    }
    func groupSummary(_ group: CheckGroup) -> String {
        guard healthAvailable else { return "未核实" }
        if phase == "PAUSED" { return "已暂停" }
        let states = healthChecks.filter { group.ids.contains($0.id) }.map { checkState($0) }
        let failures = states.filter { $0 == "failed" }.count
        if failures > 0 { return "\(failures) 项异常" }
        if states.contains("stale") { return "结果已过期" }
        if states.contains("previous") { return "上次结果" }
        return "\(states.filter { $0 == "passed" }.count)/\(group.ids.count) 通过"
    }
    var startBlockReason: String? {
        if !connected { return "后台未连接" }
        if !dailyReady { return "请先更新日常使用后台" }
        if !savedAppsSupported { return "请在应用页添加并保存受保护应用；Chrome 仅用于检测" }
        if dirty { return "请先保存或撤销配置修改" }
        if candidateActive { return "请先完成或取消线路检查" }
        if let blocked = snapshot?.startBlocked { return blocked }
        if !chromeAvailable { return "未找到 Google Chrome，无法执行独立自检" }
        return nil
    }
    var startButtonTitle: String { phase == "ORDINARY_LOCKED" ? "重新检查并启用" : "检查并启用" }
    var selectedApplications: [ProtectedApplication] { snapshot?.protectedApps ?? [] }
    var companionTotalCount: Int { selectedApplications.reduce(0) { $0 + $1.companionCount } }
    var passedChecksCount: Int { healthChecks.filter { checkState($0) == "passed" }.count }
    var failedChecksCount: Int { healthChecks.filter { checkState($0) == "failed" }.count }
    var totalChecksCount: Int { max(healthChecks.count, 24) }
    func showToast(_ message: String) {
        toastMessage = message
        scheduleToastDismiss(after: 2.4)
    }
    /// While the pointer is on the toast it stays; leaving gives it a moment more.
    func holdToast(_ hold: Bool) {
        if hold { toastTask?.cancel() } else if !toastMessage.isEmpty { scheduleToastDismiss(after: 1.6) }
    }
    private func scheduleToastDismiss(after seconds: Double) {
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            toastMessage = ""
        }
    }
    func copyExitIP() {
        guard let ip = snapshot?.expectedIP, !ip.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ip, forType: .string)
        // Confirmation is shown where the click happened (the copy icon turns into a check), not as a toast.
    }
    /// Countries of the saved hops, cached per endpoint/IP so hover redraws never re-query MMDB.
    var frontGeo: GeoCountryInfo? {
        let ep = snapshot?.frontEndpoint
        if geoCache.frontEndpoint != ep {
            geoCache.frontEndpoint = ep
            let host = GuardGeoEngine.host(of: ep)
            geoCache.frontGeo = GuardGeoEngine.locate(ip: host)
            geoCache.frontNetwork = host.flatMap { OfflineMMDBReader.asn.lookupASN(ipv4: $0) }
        }
        return geoCache.frontGeo
    }
    var exitGeo: GeoCountryInfo? {
        let ip = snapshot?.expectedIP
        if geoCache.exitIP != ip {
            geoCache.exitIP = ip
            geoCache.exitGeo = GuardGeoEngine.locate(ip: ip)
            geoCache.exitNetwork = ip.flatMap { OfflineMMDBReader.asn.lookupASN(ipv4: $0) }
        }
        return geoCache.exitGeo
    }
    /// Network owners of the saved front server and exit (offline ASN.mmdb), cached per endpoint/IP.
    var frontNetwork: (number: Int, organization: String)? {
        _ = frontGeo
        return geoCache.frontNetwork
    }
    var exitNetwork: (number: Int, organization: String)? {
        _ = exitGeo
        return geoCache.exitNetwork
    }
    /// Active proxy client name (falls back cleanly when backend omits summary).
    var activeProxyName: String {
        let name = snapshot?.proxyClient?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "代理客户端" : name
    }
    /// True when the system is actively blocking, cooling down, locked after a fault, or waiting to recover.
    var isFaultOrRecoveryPhase: Bool {
        ["BLOCKED", "COOLDOWN", "ERROR", "WAITING_FOR_CORE", "WAITING_FOR_NETWORK", "RESTORING", "ORDINARY_LOCKED"].contains(phase)
    }
    var isWaitingRecoveryPhase: Bool {
        ["WAITING_FOR_CORE", "WAITING_FOR_NETWORK", "RESTORING"].contains(phase)
    }
    /// Unified concise status title covering all 15 daemon phases for main window FMA pill and menu bar header.
    var compactStatusTitle: String {
        if !connected { return "未连接" }
        if operation == "arm" || ["CHECKING", "BROWSER_CHECKING"].contains(phase) { return "自检中" }
        if ["WAKE_CHECKING", "WAKE_BROWSER_CHECKING"].contains(phase) { return "唤醒复检" }
        switch phase {
        case "GUARDED": return "保护中"
        case "PAUSED": return "待命"
        case "SLEEP_HOLD": return networkHold ? "网络冻结" : "休眠冻结"
        case "ORDINARY_LOCKED": return "应用已锁定"
        case "COOLDOWN": return "断网冷却"
        case "WAITING_FOR_CORE": return "等待核心"
        case "WAITING_FOR_NETWORK": return "等待联网"
        case "RESTORING": return "恢复联网中"
        case "BLOCKED": return "断网阻断"
        case "ERROR": return "保护异常"
        default: return "状态未核实"
        }
    }
    /// Honest status line for PassportAboutView bottom strip (never falsely reports ready during faults/locks).
    var aboutStatusSubtitle: String {
        guard connected else { return "请检查系统 LaunchDaemon 状态" }
        if !dailyReady { return "后台版本待更新" }
        switch phase {
        case "GUARDED": return "保护运行中"
        case "PAUSED": return "保护已就绪"
        case "CHECKING", "BROWSER_CHECKING", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING":
            return "正在执行自检"
        case "SLEEP_HOLD":
            return networkHold ? "网络变化冻结中" : "休眠冻结中"
        case "ORDINARY_LOCKED":
            return "故障后应用已锁定"
        case "COOLDOWN", "BLOCKED", "WAITING_FOR_CORE", "WAITING_FOR_NETWORK", "RESTORING", "ERROR":
            return compactStatusTitle
        default:
            return "状态未核实"
        }
    }
    /// Readable fault reason surfaced on main window and menu bar during fault/recovery/locked phases.
    var activeFaultSummary: String? {
        guard isFaultOrRecoveryPhase else { return nil }
        if let raw = snapshot?.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return readableReason(raw)
        }
        if let raw = snapshot?.error?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return readableReason(raw)
        }
        if let latest = persistentFaults.first?.reason.trimmingCharacters(in: .whitespacesAndNewlines), !latest.isEmpty {
            return readableReason(latest)
        }
        return nil
    }
    /// Orange alert dot on top bar only lights up during an active fault/lock OR when new unread faults occurred.
    var hasUnreadFaults: Bool {
        if isFaultOrRecoveryPhase { return true }
        let count = snapshot?.faultHistoryCount ?? 0
        guard count > 0 else { return false }
        if seenFaultCount < 0 { return false }
        return count > seenFaultCount
    }
    func markFaultsSeen() {
        let count = max(0, snapshot?.faultHistoryCount ?? 0)
        if seenFaultCount != count {
            seenFaultCount = count
            UserDefaults.standard.set(count, forKey: Self.seenFaultCountKey)
        }
    }
    /// Single-source navigation trigger used by menus, keyboard shortcuts, and menu bar popover.
    func navigateToSection(_ section: GuardSection) {
        page = section
        switch section {
        case .protection:
            drawerRequest = nil
            closeDrawerRequest += 1
        case .routes:
            drawerRequest = .route
        case .applications:
            drawerRequest = .apps
        case .activity:
            drawerRequest = .activity
        }
    }
    /// Cycles saved presets based on current draft selection (used consistently by main window and menu bar).
    @discardableResult
    func cycleDraftPreset(_ delta: Int) -> RoutePreset? {
        guard presets.count > 1, phase == "PAUSED", !editingLocked, catalog != nil else { return nil }
        let fID = initializedDraft ? draft.frontID : (snapshot?.frontNodeID ?? "")
        let lID = initializedDraft ? draft.landingID : (snapshot?.landingNodeID ?? "")
        let idx = presets.firstIndex { $0.frontID == fID && $0.landingID == lID } ?? 0
        let next = (idx + delta + presets.count) % presets.count
        let chosen = presets[next]
        applyPreset(chosen)
        return chosen
    }
    /// How long protection has been continuously on, e.g. "14 分钟", "2 小时 14 分", "3 天 2 小时"; nil when not guarded.
    func protectedDurationText(at now: Date = Date()) -> String? {
        guard phase == "GUARDED", let since = snapshot?.guardedSince else { return nil }
        let minutes = max(0, Int(now.timeIntervalSince1970 - since) / 60)
        if minutes < 1 { return "不到 1 分钟" }
        if minutes < 60 { return "\(minutes) 分钟" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours) 小时 \(minutes % 60) 分" }
        return "\(hours / 24) 天 \(hours % 24) 小时"
    }
    var savedDraft: ConfigurationDraft {
        let paths = selectedApplications.map(\.path)
        return ConfigurationDraft(
            frontID: snapshot?.frontNodeID ?? catalog?.nodes.first(where: { $0.name == snapshot?.chain?.first })?.id ?? "",
            landingID: snapshot?.landingNodeID ?? catalog?.nodes.first(where: { $0.name == snapshot?.chain?.last })?.id ?? "",
            apps: Set(paths))
    }
    /// Signature-declared plus learned exclusive hosts; learned ones apply at the next activation.
    func automaticDomains(for app: ProtectedApplication) -> [String] {
        var out: [String] = []
        for host in (app.declaredDomains ?? []) + (snapshot?.learnedDomains?[app.path] ?? []) where !out.contains(host) { out.append(host) }
        return out
    }
    func learnedDomains(for app: ProtectedApplication) -> [String] {
        snapshot?.learnedDomains?[app.path] ?? []
    }
    var dirty: Bool { initializedDraft && draft != savedDraft }
    var candidateState: String { snapshot?.candidate?.state ?? "none" }
    var candidateActive: Bool { ["checking", "ready"].contains(candidateState) }
    var editingLocked: Bool { !configurable || busy || phase != "PAUSED" || candidateActive }
    var canArm: Bool { startBlockReason == nil && !showsBusy && ["PAUSED", "ORDINARY_LOCKED"].contains(phase) }
    var canPause: Bool {
        guard supported, operation != "pause" else { return false }
        if operation == "arm" || operation == "recheck" { return true }
        return !showsBusy && phase != "PAUSED"
    }
    @Published var customTargets: [ProtectedApplication] = []
    var draftApplications: [ProtectedApplication] {
        let savedByPath = Dictionary(selectedApplications.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let all = (catalog?.apps ?? []) + customTargets + selectedApplications
        var seen = Set<String>()
        return all.compactMap { item -> ProtectedApplication? in
            guard draft.apps.contains(item.path), seen.insert(item.path).inserted else { return nil }
            var merged = item
            if (merged.extraPrefixes ?? []).isEmpty, let savedExtras = savedByPath[item.path]?.extraPrefixes, !savedExtras.isEmpty {
                merged.extraPrefixes = savedExtras
            }
            return merged
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    var availableTargets: [ProtectedApplication] {
        let all = (catalog?.apps ?? []) + customTargets
        var seen = Set<String>()
        return all.filter { seen.insert($0.path).inserted }
    }
    var suggestedSiblingTargets: [ProtectedApplication] {
        guard dailyReady else { return [] }
        let chosen = initializedDraft ? draftApplications : selectedApplications
        let chosenPaths = Set(chosen.map(\.path))
        var chosenKindsByTeam: [String: Set<String>] = [:]
        for item in chosen where !item.teamID.isEmpty {
            chosenKindsByTeam[item.teamID, default: []].insert(item.isCLI ? "cli" : "app")
        }
        let maxCount = snapshot?.capabilities?.maxApplications ?? 16
        guard chosenPaths.count < maxCount else { return [] }
        return availableTargets.filter { item in
            !chosenPaths.contains(item.path)
                && supports(item)
                && !item.teamID.isEmpty
                && {
                    guard let kinds = chosenKindsByTeam[item.teamID] else { return false }
                    return !kinds.contains(item.isCLI ? "cli" : "app")
                }()
        }
    }
    func inspectCustomCLI(path: String) async {
        guard !editingLocked else { return }
        error = ""; notice = ""
        do {
            let body = try JSONSerialization.data(withJSONObject: ["action": "configuration-inspect-target", "path": path]) + Data([10])
            let raw = try await Task.detached { try GuardSocket.callRaw("configuration-inspect-target", payload: body) }.value
            let reply = try JSONDecoder().decode(InspectTargetReply.self, from: raw)
            if let message = reply.error, !message.isEmpty {
                error = readableReason(message)
                return
            }
            guard let target = reply.target else {
                error = "未取得 CLI 核验结果"
                return
            }
            if !customTargets.contains(where: { $0.path == target.path }) {
                customTargets.append(target)
            }
            let maxCount = snapshot?.capabilities?.maxApplications ?? 16
            if draft.apps.count >= maxCount && !draft.apps.contains(target.path) {
                error = "最多选择 \(maxCount) 个受保护目标"
                return
            }
            draft.apps.insert(target.path)
            notice = "已添加命令行工具 \(target.name)，点击下方「检查配置」核验生效。"
            showToast("已添加 \(target.name)，请点击检查配置生效")
        } catch {
            self.error = "添加 CLI 失败：\(error.localizedDescription)"
        }
    }
    var missingApps: Set<String> { draft.apps.subtracting(Set(draftApplications.map(\.path))) }
    func node(_ id: String) -> ConfigNode? { catalog?.nodes.first { $0.id == id } }
    var validationMessage: String? {
        guard initializedDraft else { return "正在读取配置" }
        guard let front = node(draft.frontID), let landing = node(draft.landingID) else { return "请选择当前目录中的前置和落地" }
        if !front.supportsFront || !landing.supportsLanding { return "所选节点暂不支持" }
        if draft.frontID == draft.landingID { return "前置与落地不能相同" }
        if draft.apps.count > (snapshot?.capabilities?.maxApplications ?? 0) || draftApplications.contains(where: { !supports($0) }) { return "部分应用不能加入保护，请移除或重新选择" }
        if !missingApps.isEmpty || draftApplications.contains(where: { $0.eligible == false }) { return "部分应用已不可用，请重新选择" }
        return nil
    }
    var canProbe: Bool { !editingLocked && validationMessage == nil }
    var canCommit: Bool {
        guard !busy, configurable, phase == "PAUSED", let c = snapshot?.candidate,
              c.state == "ready", c.token != nil, c.expectedIP != nil,
              let apps = c.apps, apps.count <= (snapshot?.capabilities?.maxApplications ?? 0), apps.allSatisfy({ supports($0) }), let expires = c.expiresAt else { return false }
        return expires > Date().timeIntervalSince1970
    }
    func receive(_ value: LiveSnapshot) {
        // Every assignment to a @Published property redraws the views that read it, equal value or not:
        // an unchanged reply changes nothing, so it must not touch them.
        if connected && connectionError.isEmpty && value == snapshot { return }
        let preserveDraft = dirty
        let previousRevision = snapshot?.configurationRevision
        snapshot = value
        if let c = value.catalog { catalog = c }
        connected = true; connectionError = ""
        if catalog != nil && (!initializedDraft || !preserveDraft) { draft = savedDraft; initializedDraft = true }
        if preserveDraft && previousRevision != value.configurationRevision && operation != "configuration-commit" {
            error = "已保存配置发生变化，请核对或撤销当前修改。"
        }
        let events = history + (value.events ?? [])
        history = Array(Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { _, newest in newest }).values.sorted { $0.at < $1.at }.suffix(200))
        if seenFaultCount < 0, let count = value.faultHistoryCount {
            let initialSeen = ["BLOCKED", "COOLDOWN", "ERROR", "ORDINARY_LOCKED", "WAITING_FOR_CORE", "WAITING_FOR_NETWORK", "RESTORING"].contains(value.phase) ? max(0, count - 1) : count
            seenFaultCount = initialSeen
            UserDefaults.standard.set(initialSeen, forKey: Self.seenFaultCountKey)
        }
        if let c = value.candidate, c.state == "ready", c.token != observedCandidate {
            observedCandidate = c.token; showReview = true
        }
    }
    func refresh() async {
        let allowProgressPoll = (operation == "arm" || operation == "recheck")
        guard !polling, (!busy || allowProgressPoll) else { return }; polling = true
        let generation = sequence
        defer { polling = false }
        do {
            let value = try await send("status", nil)
            guard generation == sequence && (!busy || operation == "arm" || operation == "recheck") else { return }
            receive(value)
        } catch {
            guard generation == sequence && !busy else { return }
            connected = false; connectionError = error.localizedDescription
        }
    }
    func perform(_ action: String, parameters: [String: Any] = [:]) {
        let canInterrupt = action == "pause" && (operation == "arm" || operation == "recheck")
        guard !busy || canInterrupt else { return }
        guard [
            "arm", "pause", "recheck",
            "configuration-catalog", "configuration-probe", "configuration-commit", "configuration-cancel",
            "set-idle-exit", "set-keep-awake", "set-allow-mesh-lan", "set-cooldown-seconds", "preset-save", "preset-delete",
            "domain-remove", "domain-clear", "proxy-select",
        ].contains(action) else { return }
        if action == "arm" && !canArm { error = "请先保存或撤销修改，并确认后台可用。"; return }
        if action == "pause" && !canPause { return }
        if action == "recheck" && phase != "GUARDED" { return }
        if (action == "domain-remove" || action == "domain-clear" || action == "proxy-select") && (phase != "PAUSED" || editingLocked) { return }
        if action == "configuration-probe" && !canProbe { error = validationMessage ?? "当前不能检查配置"; return }
        if action == "configuration-commit" && !canCommit { error = "检查结果已失效，请重新检查。"; return }
        let payload: Data
        do { payload = try JSONSerialization.data(withJSONObject: parameters.merging(["action": action]) { _, new in new }) + Data([10]) }
        catch { self.error = "请求格式无效"; return }
        operation = action; sequence += 1; let startGeneration = sequence; error = ""; notice = ""
        Task {
            defer {
                if sequence == startGeneration {
                    operation = nil
                }
            }
            do {
                let value = try await send(action, payload)
                guard sequence == startGeneration else { return }
                sequence += 1
                operation = nil
                receive(value)
                if let rawErr = value.error, !rawErr.isEmpty {
                    if (action == "set-cooldown-seconds" || action == "set-allow-mesh-lan") && (rawErr.contains("unexpected request parameters") || rawErr.contains("unsupported action")) {
                        error = "本机后台版本待更新，请点击「更新后台」后生效"
                    } else {
                        error = rawErr
                    }
                } else {
                    error = ""
                }
                if value.error == nil {
                    if action == "configuration-commit" {
                        draft = savedDraft; initializedDraft = true; showReview = false; notice = "配置已保存"; showToast("配置已保存")
                    }
                    if action == "configuration-cancel" { showReview = false }
                    if action == "preset-save" { notice = "已收藏当前方案"; showToast("已收藏当前方案") }
                    if action == "preset-delete" { notice = "已删除方案"; showToast("已移除收藏方案") }
                    if action == "recheck" { notice = "手动复检通过"; showToast("即时复检全部通过") }
                    if action == "proxy-select" { notice = "已切换对接代理核心"; showToast("已切换对接代理核心") }
                    if action == "set-keep-awake" {
                        showToast(value.keepAwake == true ? "已开启保护中防休眠" : "已关闭保护中防休眠")
                    }
                    if action == "set-allow-mesh-lan" {
                        showToast(value.allowMeshLan == true ? "已允许 Tailscale 组网内网（100.64.0.0/10）" : "已关闭 Tailscale 组网内网放行")
                    }
                    if action == "set-cooldown-seconds", let sec = value.cooldownSeconds {
                        showToast("故障冷却时长已设为 \(sec) 秒")
                    }
                    if action == "domain-remove" { showToast("已移除该已学网域") }
                    if action == "domain-clear" { showToast("已清空已学网域") }
                }
            } catch {
                guard sequence == startGeneration else { return }
                let ns = error as NSError
                if ns.domain == "Guard" && (ns.code == 1 || ns.code == 2 || ns.code == 3) {
                    connected = false
                }
                self.error = error.localizedDescription
                showReview = false
            }
        }
    }
    func removeLearnedDomain(app: String, host: String) {
        guard !editingLocked, phase == "PAUSED" else { return }
        perform("domain-remove", parameters: ["app": app, "host": host])
    }
    func clearLearnedDomains(app: String? = nil) {
        guard !editingLocked, phase == "PAUSED" else { return }
        var params: [String: Any] = [:]
        if let app { params["app"] = app }
        perform("domain-clear", parameters: params)
    }
    var presets: [RoutePreset] { snapshot?.presets ?? [] }
    func applyPreset(_ preset: RoutePreset) {
        guard !editingLocked else { return }
        draft = ConfigurationDraft(frontID: preset.frontID, landingID: preset.landingID, apps: Set(preset.apps))
        initializedDraft = true
        notice = "已载入方案「\(preset.name)」，请检查配置并确认出口"
    }
    func saveCurrentPreset(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, connected else { return }
        perform("preset-save", parameters: ["name": trimmed])
    }
    func deletePreset(_ id: String) {
        guard connected else { return }
        perform("preset-delete", parameters: ["id": id])
    }
    func setIdleExit(minutes: Int) {
        guard connected else { return }
        perform("set-idle-exit", parameters: ["minutes": minutes])
    }
    /// Every 15 s while guarded: real-input idle seconds, or an explicit "no monitor" report.
    func reportInputActivity() {
        guard phase == "GUARDED" else { return }
        inputMonitor.start()
        let monitor = inputMonitor.running
        let body: [String: Any] = ["action": "input-activity", "monitor": monitor, "idleSeconds": monitor ? inputMonitor.idleSeconds : NSNull()]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) + Data([10]) else { return }
        Task { if let value = try? await send("input-activity", payload) { receive(value) } }
    }
    func setKeepAwake(_ enabled: Bool) {
        guard connected else { return }
        perform("set-keep-awake", parameters: ["enabled": enabled])
    }
    func setAllowMeshLan(_ enabled: Bool) {
        guard connected else { return }
        perform("set-allow-mesh-lan", parameters: ["enabled": enabled])
    }
    func setCooldownSeconds(_ seconds: Int) {
        guard connected else { return }
        perform("set-cooldown-seconds", parameters: ["seconds": seconds])
    }
    func loadFaultHistory() async {
        guard connected else { return }
        do {
            let data = try await Task.detached { try GuardSocket.callRaw("fault-history") }.value
            let reply = try JSONDecoder().decode(FaultHistoryReply.self, from: data)
            persistentFaults = reply.faults.reversed()
        } catch {
            self.error = "读取历史故障失败：\(error.localizedDescription)"
        }
    }
    func loadProxyClients() async {
        guard connected else { return }
        loadingProxyClients = true
        defer { loadingProxyClients = false }
        do {
            let data = try await Task.detached { try GuardSocket.callRaw("proxy-clients") }.value
            let reply = try JSONDecoder().decode(ProxyClientsReply.self, from: data)
            proxyClients = reply.clients
        } catch {
            self.error = "扫描代理核心失败：\(error.localizedDescription)"
        }
    }
    func selectProxyClient(id: String, controller: String? = nil, originalConfig: String? = nil, secret: String? = nil) {
        guard connected, phase == "PAUSED", !showsBusy else { return }
        var params: [String: Any] = ["clientID": id]
        if let controller, !controller.isEmpty { params["controller"] = controller }
        if let originalConfig, !originalConfig.isEmpty { params["originalConfig"] = originalConfig }
        if let secret, !secret.isEmpty { params["secret"] = secret }
        perform("proxy-select", parameters: params)
    }
    func exportDiagnostics() async throws -> Data {
        let raw = try await Task.detached { try GuardSocket.callRaw("export-diagnostics") }.value
        let obj = try JSONSerialization.jsonObject(with: raw)
        return try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    }
    func loadCatalog() {
        guard configurable, phase == "PAUSED", !busy, !candidateActive else { return }
        perform("configuration-catalog")
    }
    func discardDraft() { guard !editingLocked else { return }; draft = savedDraft; error = ""; notice = "" }
    func probeDraft() {
        guard let catalog else { return }
        perform("configuration-probe", parameters: ["selection": ["revision": catalog.revision, "frontID": draft.frontID, "landingID": draft.landingID, "apps": draft.apps.sorted()]])
    }
    func commitCandidate() {
        guard let c = snapshot?.candidate, let token = c.token, let ip = c.expectedIP else { return }
        perform("configuration-commit", parameters: ["token": token, "expectedIP": ip])
    }
    func requestArm() { if canArm { confirmStart = true } }
    var title: String {
        if ["BLOCKED", "COOLDOWN", "ERROR", "UNAVAILABLE"].contains(phase) { return phaseTitle }
        if connected && !dailyReady { return "后台待更新" }
        if operation == "arm" { return "正在检查保护条件" }
        if operation == "pause" { return "正在暂停保护" }
        return phaseTitle
    }
    private var phaseTitle: String {
        switch phase {
        case "PAUSED": return "保护已暂停"
        case "GUARDED": return "保护中"
        case "CHECKING": return "正在检查保护条件"
        case "BROWSER_CHECKING": return "浏览器启动自检"
        case "WAKE_BROWSER_CHECKING": return "唤醒浏览器自检"
        case "WAKE_CHECKING": return "唤醒复检中"
        case "COOLDOWN": return "网络已阻断"
        case "WAITING_FOR_CORE": return "等待 Clash 启动"
        case "WAITING_FOR_NETWORK": return "等待网络就绪"
        case "RESTORING": return "正在恢复联网"
        case "ERROR": return "保护需要处理"
        case "ORDINARY_LOCKED": return networkReleased ? "网络阻断已解除" : "联网恢复未核实"
        case "SLEEP_HOLD": return networkHold ? "网络变化保护中" : "睡眠保护中"
        case "BLOCKED": return "网络已阻断"
        default: return "保护状态未核实"
        }
    }
    var tint: Color {
        if ["ERROR", "BLOCKED"].contains(phase) { return .red }
        if ["COOLDOWN", "WAITING_FOR_CORE", "WAITING_FOR_NETWORK", "SLEEP_HOLD", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING", "BROWSER_CHECKING", "ORDINARY_LOCKED"].contains(phase) { return .orange }
        if operation == "arm" || operation == "pause" { return .secondary }
        return phase == "GUARDED" ? .teal : .secondary
    }
    /// Menu bar glyph: each family of states has its own shape, so state never depends on colour alone.
    var symbol: String {
        switch phase {
        case "BLOCKED", "COOLDOWN", "ERROR", "WAITING_FOR_CORE", "WAITING_FOR_NETWORK", "RESTORING": return "xmark.shield"
        case "UNAVAILABLE", "UNKNOWN": return "exclamationmark.shield"
        case _ where operation == "arm": return "shield.lefthalf.filled"
        case "CHECKING", "BROWSER_CHECKING", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING": return "shield.lefthalf.filled"
        case "GUARDED": return "checkmark.shield"
        case "SLEEP_HOLD": return "moon.zzz"
        case "ORDINARY_LOCKED": return "lock.shield"
        case "PAUSED": return "shield.slash"
        default: return "exclamationmark.shield"
        }
    }
    var networkReleased: Bool { connected && (snapshot?.networkReleased ?? snapshot?.networkRestored ?? false) }
    var networkHold: Bool { phase == "SLEEP_HOLD" && snapshot?.holdKind == "network" }
    var connectivityLabel: String {
        guard connected else { return "联网未核实" }
        switch snapshot?.ordinaryConnectivity?.status {
        case "checking": return "正在验证联网"
        case "passed": return "本次联网验证通过"
        case "partial": return "部分请求失败"
        case "failed": return "联网验证失败"
        default: return "联网未核实"
        }
    }
    var cooldownDuration: Int? {
        guard connected, let seconds = snapshot?.cooldownSeconds, seconds > 0 else { return nil }
        return seconds
    }
    var subtitle: String {
        if !connected { return "无法确认当前保护状态" }
        if operation == "arm" || operation == "pause" { return "等待后台确认" }
        switch phase {
        case "PAUSED": return "沿用当前\(activeProxyName)，应用可自由联网"
        case "GUARDED": return "固定出口 · 所选应用"
        case "BROWSER_CHECKING": return "自检通过后恢复应用联网"
        case "WAKE_BROWSER_CHECKING": return "保留窗口，浏览器复检通过后恢复访问"
        case "COOLDOWN": return cooldownDuration.map { "应用退出并锁定后等待 \($0) 秒恢复联网" } ?? "等待后台确认恢复时长"
        case "ORDINARY_LOCKED": return "应用仍锁定，重新检查后才能启动"
        case "RESTORING": return "正在恢复\(activeProxyName)配置，应用仍锁定"
        case "WAITING_FOR_CORE": return "倒计时已结束；核心就绪前保持断网和应用锁"
        case "WAITING_FOR_NETWORK": return "等待地址、路由和系统 DNS 配置；保持断网和应用锁"
        case "SLEEP_HOLD": return networkHold ? "保留应用，网络就绪后复检" : "保留应用，完整唤醒后复检"
        case "WAKE_CHECKING": return "复检通过后恢复应用"
        default: return readableReason(snapshot?.reason ?? "正在核验保护条件")
        }
    }
    var healthAvailable: Bool { connected }
    func checkState(_ check: HealthCheck) -> String {
        if !connected { return "unknown" }
        if phase == "PAUSED" && check.status != "unsupported" { return "inactive" }
        return check.status
    }
    var healthChecks: [HealthCheck] {
        snapshot?.checks ?? [("main-core","代理客户端响应"),("core","固定链路核心"),("tun","TUN 与系统路由"),("chain","前置 → 落地绑定"),("exit","最终出口 IP"),("dns","线路 DNS 解析"),("dns-leak","直连 DNS 探针"),("ipv6-leak","直连 IPv6 探针"),("udp","应用 UDP 防护"),("launch","启动拦截组件"),("firewall","防火墙"),("power","后台与睡眠保护"),("webrtc","浏览器 WebRTC 验收")].map {
            HealthCheck(id: $0.0, title: $0.1, status: "unknown", detail: "当前后台尚未提供分项证据", evidence: [])
        }
    }
}
/// Backend reasons are English identifiers; users see Chinese. Exact matches first, then reasons that carry a
/// trailing detail ("fixed core not ready: …"), whose detail is kept after the translation. Unknown text is shown as is.
func readableReason(_ reason: String) -> String {
    let exact: [String: String] = [
        "PF disabled or rules missing": "防火墙已关闭或规则缺失",
        "power helper unavailable": "独立睡眠保护不可用",
        "power helper unavailable or changed": "独立睡眠保护不可用或已被修改",
        "power helper unavailable or ambiguous": "独立睡眠保护不可用或状态不明",
        "power/lease helper unavailable": "独立睡眠保护不可用",
        "global IPv6 protection changed": "IPv6 防护配置被修改",
        "chain changed": "前置与落地绑定被修改",
        "protection rules changed": "应用优先路由规则被修改",
        "protected app flow not on fixed path": "应用连接未经过固定线路",
        "受保护应用 UDP denial rule changed": "应用 UDP 拒绝规则被修改",
        "受保护应用 privacy policy changed": "浏览器策略相对启用基准发生变化",
        "TUN route missing": "系统路由未指向受保护 TUN",
        "fixed core unavailable": "固定链路核心不可用",
        "fixed core failed": "固定链路核心运行失败",
        "TUN disabled or changed": "TUN 已关闭或发生变化",
        "TUN missing": "TUN 不可用",
        "baseline TUN differs": "TUN 与启用时不一致",
        "SERVICE_RESTART": "后台已重新启动",
        "not guarded": "当前未在保护中",
        "wake leak canary escaped": "唤醒检查发现绕行连接",
        "physical egress canary escaped": "检查发现绕过固定线路的直连",
        "probe DNS gateway unavailable": "检查用 DNS 网关不可用",
        "unique production core not found": "找不到唯一的 Clash 核心进程",
        "invalid connections response": "Clash 连接列表读取失败",
        "invalid connections list": "Clash 连接列表读取失败",
        "configuration changed during restore": "恢复过程中配置被修改",
        "original rules not restored": "原有规则未能恢复",
        "cannot identify current boot session": "无法识别本次开机会话",
        "PF verification failed": "防火墙规则校验失败",
        "PF fence not cleared": "防火墙隔离规则未清除",
        "PF anchor not empty": "防火墙规则组未清空",
        "unowned anchor is not empty": "防火墙中有不属于本软件的规则",
        "nonempty earlier PF anchor requires review": "防火墙中有旧规则，需要先检查",
        "missing PF ownership token": "缺少防火墙规则归属记录",
        "unsupported PF main rules; nothing overwritten": "不支持当前防火墙主规则，未做任何修改",
        "launch rules not prepared": "启动拦截规则未准备好",
        "launch gate rules differ": "启动拦截规则与启用时不一致",
        "owned launch rules remain": "启动拦截规则仍未清除",
        "unable to read Santa rule database": "无法读取 Santa 规则数据库",
        "external Santa static rules present": "Santa 中存在其他静态规则",
        "external Santa rules present; refusing to override them": "Santa 中存在其他规则，未覆盖",
        "Santa must be in Monitor mode; other policy is not modified": "Santa 需要处于监控模式，其他策略未修改",
        "execution denial test timed out": "启动拦截测试超时",
        "execution denial canary missing": "启动拦截测试程序缺失",
        "execution canary publication differs": "启动拦截测试程序与预期不一致",
        "unsafe runtime directory": "运行目录权限不安全",
        "unsafe runtime canary": "运行时测试程序不安全",
        "unsafe installed execution canary": "已安装的测试程序不安全",
        "runtime canary symlink refused": "测试程序路径是符号链接，已拒绝",
        "Application effective execution decision is not BLOCK": "应用启动未被拦截",
        "Application updated; pause and prepare the inspected binaries again": "应用已更新，请暂停后重新检查配置",
        "Protected application proxy connections did not drain": "受保护应用的旧连接未能关闭",
        "Service-domain connections opened before activation did not drain": "启用前建立的服务连接未能关闭",
        "CDP WebSocket upgrade rejected": "独立 Chrome 调试连接被拒绝",
        "CDP WebSocket accept mismatch": "独立 Chrome 调试连接校验失败",
        "monitor-lease-expired": "后台响应超时（睡眠守护已触发断网保护）",
        "sleep": "系统休眠触发保护",
        "DNS failed": "线路 DNS 解析失败",
        "protected DNS failed": "加密线路 DNS 请求失败",
        "no public A record; IPv6 fallback prohibited": "目标缺少公网 IPv4 记录（已禁止回退 IPv6）",
        "受保护应用 respawned; restoration refused": "恢复前检测到受保护应用重新启动，已拒绝放行",
        "受保护应用 running immediately before restore": "恢复前检测到受保护应用仍在运行，已拒绝放行",
    ]
    if let text = exact[reason] { return text }
    let withDetail: [(prefix: String, text: String)] = [
        ("fixed core not ready: ", "固定链路核心未就绪"),
        ("core API status ", "Clash 核心接口返回异常状态"),
        ("uid-dropped leak probe failed: ", "绕行检测失败"),
        ("execution was not denied by the kernel", "应用启动未被系统拦截"),
        ("kernel termination has no fresh Santa DENY event", "未收到 Santa 的拦截记录"),
        ("Application effective execution decision is not BLOCK: ", "应用启动未被拦截"),
    ]
    for item in withDetail where reason.hasPrefix(item.prefix) {
        let detail = reason.dropFirst(item.prefix.count).trimmingCharacters(in: .whitespaces)
        return detail.isEmpty ? item.text : item.text + "：" + detail
    }
    return reason
}
func eventName(_ name: String) -> String {
    [
        "BROWSER_RESTRICTED_CHECK_STARTED":"独立 Chrome 启动自检",
        "NETWORK_RELEASED_CONFIGURATION_PENDING":"网络已放行，正在恢复配置",
        "ORIGINAL_CONFIGURATION_RESTORED":"代理配置已恢复",
        "RESTORE_FAILED_NETWORK_REBLOCKED":"恢复失败，已重新阻断",
        "ORDINARY_RELEASED_APPS_LOCKED":"阻断已解除，应用仍锁定",
        "ORDINARY_CONNECTIVITY_CHECKED":"普通联网验证已完成",
        "PAUSED_NETWORK_RELEASED":"保护已暂停，阻断已解除",
        "CONFIGURATION_SAVED":"配置已保存",
        "CONFIGURATION_CHECK_STARTED":"开始检查配置",
        "CONFIGURATION_CHECK_PASSED":"出口检查通过，等待确认",
        "CONFIGURATION_CHECK_FAILED":"配置检查未通过",
        "BLOCKED_LAUNCH_CONFIRMED":"已拒绝启动，保留恢复计时",
        "SERVICE_STARTED":"后台已启动",
        "ALL_CHECKS_PASSED":"保护已启用",
        "WAKE_RECHECK_STARTED":"开始唤醒复检",
        "WAKE_RECHECK_PASSED":"唤醒复检通过",
        "WAKE_BROWSER_CHECK_SKIPPED":"唤醒后跳过浏览器自检",
        "SLEEP_HELD_APPS_FROZEN":"睡眠保护，保留应用窗口",
        "NETWORK_HELD_APPS_FROZEN":"网络变化，已冻结应用等待复检",
        "HOLD_NETWORK_POLICY_UPDATED":"冻结期间已更新网络策略",
        "INTERFACE_FOLLOWED":"物理出口接口已同步切换",
        "INTERFACE_MOVED":"检测到默认出口接口变更",
        "EXIT_PROBE_TIMEOUT_REVERIFY":"出口探测超时，正在二次复核",
        "LEAK_PROBE_REVERIFIED":"绕行探针超时复核通过",
        "RECOVERY_WAITING_FOR_NETWORK":"冷却完成，等待物理网络就绪",
        "RECOVERY_NETWORK_POLICY_UPDATED":"恢复等待期间已更新网络策略",
        "RECOVERY_NETWORK_READY":"物理网络已就绪",
        "RECOVERY_WAITING_FOR_CORE":"等待代理客户端核心启动",
        "RECOVERY_CORE_READY":"代理客户端核心已就绪",
        "RECOVERY_PREREQUISITE_FAILED":"恢复前置条件校验失败",
        "RECOVERY_STOPPED_NO_RETRY":"恢复已停止，等待人工介入",
        "TRIP_PF_BLOCK_FAILED":"紧急阻断防火墙规则写入失败",
        "EVENT_KEPT_IN_PHASE":"已记录事件并维持当前阶段",
        "FAILURE_UNVERIFIED":"故障后安全态待核验",
        "BLOCKED_THEN_LOCKED_AND_CLOSED":"已断网并退出应用",
        "ORDINARY_RESTORED_APPS_LOCKED":"联网恢复，应用仍锁定",
        "PAUSED_AND_RESTORED":"保护已暂停",
        "ACTION_FAILED":"操作未完成",
        "ARMING":"开始启动检查",
        "FIXED_CORE_READY":"固定链路已就绪",
        "TRANSIENT_PROBE_TIMEOUT_FROZEN":"出口单次超时，已冻结复核",
        "TRANSIENT_PROBE_RECOVERED":"冻结复核通过，已恢复应用",
        "DNS_REFRESH_FAILED":"DNS 刷新未完成，下一轮出口检测判定",
        "BROWSER_CHECK_REVERIFY":"Chrome 自检未完成，正在复核",
        "CONFIGURATION_REBASED":"已按最新代理配置更新分流规则",
        "MANUAL_RECHECK_PASSED":"手动复检通过",
        "COOLDOWN_SECONDS_UPDATED":"已更新冷却时长",
        "IDLE_EXIT_UPDATED":"已更新闲置自动退出",
        "KEEP_AWAKE_UPDATED":"已更新保护中防休眠设置",
        "ALLOW_MESH_LAN_UPDATED":"已更新 Tailscale 组网内网放行设置",
        "COMPANION_RULES_REFRESHED":"已刷新辅助程序规则",
        "APP_UPDATED_ON_STOP_REPREPARED":"检测到应用退出时更新，已重新核验并更新拦截规则",
        "DOMAIN_REMOVED":"已移除单条已学网域",
        "DOMAINS_CLEARED":"已清空已学网域",
        "PROXY_CLIENT_UPDATED":"已切换对接代理核心",
        "PRESET_SAVED":"已收藏保护方案",
        "PRESET_DELETED":"已移除收藏方案",
        "ORIGINAL_CONFIGURATION_SKIPPED_CORE_STOPPED":"代理核心已停止，已直接解除保护",
        "ARM_CANCELLED_BY_PAUSE":"已取消启用并暂停保护",
        "RECHECK_CANCELLED_BY_PAUSE":"已取消复检并暂停保护",
    ][name] ?? name
}

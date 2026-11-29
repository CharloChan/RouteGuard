import SwiftUI
import AppKit

// Disambiguate the property wrapper from the newer SDK State macro (CommandLineTools Swift 6.4).
typealias GuardViewState<Value> = SwiftUI.State<Value>

private struct GuardMotionKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var guardMotion: Bool { get { self[GuardMotionKey.self] } set { self[GuardMotionKey.self] = newValue } }
}

enum GuardTokens {
    static let podWidth: CGFloat = 420
    static let podHeight: CGFloat = 670
    static let outerPad: CGFloat = 16
    static let cardGap: CGFloat = 12
    static let cardRadius: CGFloat = 18
    static let innerRadius: CGFloat = 15
    // Luminous Emerald-Teal Jewel Palette (clear, vibrant, never muddy hospital teal)
    static let jewelTealTop = Color(red: 0.08, green: 0.72, blue: 0.62)
    static let jewelTealBottom = Color(red: 0.04, green: 0.50, blue: 0.45)
    static let luminousMint = Color(red: 0.28, green: 0.92, blue: 0.80)
    // Linear / Raycast calibrated OLED Surface Ladder
    static let obsidianFloor = Color(red: 0.028, green: 0.032, blue: 0.044)
    static let obsidianInner = Color(red: 0.064, green: 0.072, blue: 0.094)
    static let drawerSurface = Color(red: 0.058, green: 0.066, blue: 0.088)
    // The app's motion vocabulary. Every UI animation uses one of these four; only one-shot ceremonies
    // (lock-in sweep, flap flips, copy/hover sheens) keep their own timing.
    /// Hover and highlight colour changes.
    static let tap = Animation.easeOut(duration: 0.14)
    /// Presses and small toggles.
    static let tactile = Animation.spring(response: 0.19, dampingFraction: 0.76)
    /// Content and drawer changes.
    static let snappy = Animation.spring(response: 0.26, dampingFraction: 0.84)
    /// Larger layout changes (stage height, panels).
    static let smooth = Animation.spring(response: 0.36, dampingFraction: 0.86)
}

/// Native macOS Force Touch trackpad micro-haptics aligned with Apple macOS HIG & hardware timing.
/// Uses `.default` performanceTime so pulses queue cleanly without colliding with physical click-up,
/// plus lightweight per-channel throttling so continuous scrubs and scrolls feel crisp, never buzzy.
@MainActor
enum GuardHaptics {
    private static var enabled: Bool {
        if UserDefaults.standard.object(forKey: "guard.haptics") == nil { return true }
        return UserDefaults.standard.bool(forKey: "guard.haptics")
    }
    private static var lastFired: [String: TimeInterval] = [:]

    private static func fire(_ pattern: NSHapticFeedbackManager.FeedbackPattern, channel: String, minGap: TimeInterval = 0.04) {
        guard enabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let prev = lastFired[channel], now - prev < minGap { return }
        lastFired[channel] = now
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .default)
    }

    /// Fires on button press-down (while finger is firmly contacting trackpad glass, avoiding mouseUp drop).
    static func pressDown() { fire(.levelChange, channel: "press", minGap: 0.045) }
    /// Crisp discrete tap for switches, pills, and navigation steps.
    static func tap() { fire(.levelChange, channel: "tap", minGap: 0.045) }
    /// Discrete state or detent step (toggles, segmented controls, preset flips, map mode, drawer threshold, slider notches).
    static func levelChange() { fire(.levelChange, channel: "level", minGap: 0.038) }
    /// Reaching a spatial boundary or snap point (slider end detent, spotlight bounce).
    static func alignment() { fire(.alignment, channel: "align", minGap: 0.032) }
    /// Precision instrument hover scrubber (25-cell telemetry matrix, activity pulse bars, 3D globe beacons).
    static func scrubDetent() { fire(.alignment, channel: "scrub", minGap: 0.036) }
    /// 3D globe 30-degree longitude compass bezel ratchet while dragging.
    static func compassDetent() { fire(.alignment, channel: "compass", minGap: 0.052) }
    /// Discrete tactile notch while scrolling lists (activity timeline, nodes, apps, health).
    static func scrollDetent() { fire(.alignment, channel: "scroll", minGap: 0.072) }
    /// Physical rubber-band edge bump when hitting top/bottom/side boundary of a scrollable view.
    static func scrollBoundary() { fire(.levelChange, channel: "scrollEdge", minGap: 0.16) }
    /// Intentional commit / action confirmation (arm, copy, save, pause release).
    static func confirm() { fire(.generic, channel: "confirm", minGap: 0.045) }
    /// Subtle double micro-tap paired with a rejected/blocked shake.
    static func reject() {
        fire(.generic, channel: "reject", minGap: 0.08)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 70_000_000)
            guard enabled else { return }
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        }
    }
}

/// Pure-Swift zero-asset, zero-idle-CPU psychoacoustic micro-sound engine (Klack × Teenage Engineering precision instrument feel).
@MainActor
enum GuardSoundEngine {
    private static var enabled: Bool {
        if UserDefaults.standard.object(forKey: "guard.sound") == nil { return true }
        return UserDefaults.standard.bool(forKey: "guard.sound")
    }

    private static var dataCache: [String: Data] = [:]
    private static var variantIndex: [String: Int] = [:]
    private static var lastPlayed: [String: TimeInterval] = [:]
    private static var activeSounds: [NSSound] = []

    // Tier 1: Ultra-light precision instrument micro-ticks (3-variant round-robin ±2.5% pitch jitter prevents fatigue)
    static func tick() { playVariant(baseKey: "tick", variants: 3, volume: 0.11, minGap: 0.028) { synthTick(pitchScale: $0) } }
    static func toggle(on: Bool) { play(key: on ? "toggle_on" : "toggle_off", volume: 0.13, minGap: 0.03) { synthToggle(on: on) } }
    static func flap() { playVariant(baseKey: "flap", variants: 3, volume: 0.12, minGap: 0.028) { synthFlap(pitchScale: $0) } }
    static func copyConfirm() { play(key: "copy", volume: 0.14, minGap: 0.05) { synthCopyConfirm() } }

    // Tier 2: Spatial transitions, mechanical unlatch & rejection cues
    static func drawerTick() { play(key: "drawer", volume: 0.12, minGap: 0.06) { synthDrawerTick() } }
    static func reject() { play(key: "reject", volume: 0.16, minGap: 0.09) { synthReject() } }
    static func unlatch() { play(key: "unlatch", volume: 0.20, minGap: 0.08) { synthUnlatch() } }

    // Tier 3: Core protection state ceremonies (lock-in & emergency cut)
    static func lockConfirm() { play(key: "lock", volume: 0.24, minGap: 0.15) { synthLockConfirm() } }
    static func alertPulse() { play(key: "alert", volume: 0.26, minGap: 0.20) { synthAlertPulse() } }

    private static func playVariant(baseKey: String, variants: Int, volume: Float, minGap: TimeInterval, builder: (Double) -> Data) {
        let idx = variantIndex[baseKey, default: 0]
        variantIndex[baseKey] = (idx + 1) % max(1, variants)
        let offsets: [Double] = [1.0, 1.024, 0.976]
        let scale = offsets[idx % offsets.count]
        play(key: "\(baseKey)_\(idx)", throttleKey: baseKey, volume: volume, minGap: minGap) { builder(scale) }
    }

    private static func play(key: String, throttleKey: String? = nil, volume: Float, minGap: TimeInterval, builder: () -> Data) {
        guard enabled else { return }
        let tKey = throttleKey ?? key
        let now = ProcessInfo.processInfo.systemUptime
        if let prev = lastPlayed[tKey], now - prev < minGap { return }
        lastPlayed[tKey] = now

        let data = dataCache[key] ?? {
            let d = builder()
            dataCache[key] = d
            return d
        }()
        guard let snd = NSSound(data: data) else { return }
        snd.volume = volume
        activeSounds.removeAll { !$0.isPlaying }
        if activeSounds.count >= 6 { activeSounds.removeFirst() }
        activeSounds.append(snd)
        snd.play()
    }

    private static func makeWAV(samples: [Float], sampleRate: Int = 44_100) -> Data {
        let count = samples.count
        let dataSize = UInt32(count * 2)
        var d = Data(capacity: 44 + Int(dataSize))
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: "RIFF".utf8); u32(36 + dataSize)
        d.append(contentsOf: "WAVE".utf8); d.append(contentsOf: "fmt ".utf8)
        u32(16); u16(1); u16(1); u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append(contentsOf: "data".utf8); u32(dataSize)
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            var pcm = Int16(clamped * 32767.0).littleEndian
            d.append(Data(bytes: &pcm, count: 2))
        }
        return d
    }

    /// Deterministic lightweight white-noise generator for crisp filtered mechanical transients (zero RNG state cost).
    private static func noise(_ seed: Int) -> Double {
        var x = UInt32(bitPattern: Int32(truncatingIfNeeded: seed &* 1_103_515_245 &+ 12_345))
        x ^= x >> 16
        x &*= 0x7feb352d
        x ^= x >> 15
        return (Double(x & 0xFFFF) / 32767.5) - 1.0
    }

    // Tier 1: Watch-crown micro-tick (2.5ms filtered transient + 16ms damped woody/metallic body chirp)
    private static func synthTick(pitchScale: Double) -> Data {
        let sr = 44_100.0, dur = 0.024
        let n = Int(sr * dur)
        var out = [Float](repeating: 0, count: n)
        var lp = 0.0
        for i in 0..<n {
            let t = Double(i) / sr
            let attack = min(1.0, t * 2200.0)
            let snapEnv = exp(-t * 420.0)
            let rawN = noise(i + Int(pitchScale * 97))
            lp = lp * 0.58 + rawN * 0.42 // soft low-pass keeps transient crisp without harshness
            let snap = lp * snapEnv * 0.45
            let freq = (360.0 - 210.0 * min(1.0, t / 0.012)) * pitchScale
            let body = sin(2.0 * .pi * freq * t) * exp(-t * 175.0) * 0.52
            out[i] = Float((snap + body) * attack)
        }
        return makeWAV(samples: out)
    }

    // Tier 1: Tactile toggle switch (ascending latch on, warm descending settle off)
    private static func synthToggle(on: Bool) -> Data {
        let sr = 44_100.0, dur = 0.036
        let n = Int(sr * dur)
        var out = [Float](repeating: 0, count: n)
        var lp = 0.0
        for i in 0..<n {
            let t = Double(i) / sr
            let attack = min(1.0, t * 1800.0)
            lp = lp * 0.62 + noise(i + (on ? 17 : 73)) * 0.38
            let click = lp * exp(-t * 360.0) * 0.36
            let f0 = on ? 420.0 : 520.0
            let f1 = on ? 680.0 : 280.0
            let prog = min(1.0, t / 0.022)
            let freq = f0 + (f1 - f0) * prog
            let body = sin(2.0 * .pi * freq * t) * exp(-t * 125.0) * 0.50
            out[i] = Float((click + body) * attack)
        }
        return makeWAV(samples: out)
    }

    // Tier 1: Solari split-flap dry card click (synced with SolariFlapCode privacy / preset flips)
    private static func synthFlap(pitchScale: Double) -> Data {
        let sr = 44_100.0, dur = 0.032
        let n = Int(sr * dur)
        var out = [Float](repeating: 0, count: n)
        var lp = 0.0, hp = 0.0, prev = 0.0
        for i in 0..<n {
            let t = Double(i) / sr
            let raw = noise(i + Int(pitchScale * 313))
            lp = lp * 0.52 + raw * 0.48
            hp = lp - prev * 0.72
            prev = lp
            let env1 = exp(-t * 260.0) * min(1.0, t * 2400.0)
            let env2 = t > 0.008 ? exp(-(t - 0.008) * 320.0) * min(1.0, (t - 0.008) * 2000.0) : 0.0
            let clack = hp * (env1 * 0.46 + env2 * 0.28)
            let thud = sin(2.0 * .pi * 240.0 * pitchScale * t) * exp(-t * 160.0) * 0.34
            out[i] = Float(clack + thud)
        }
        return makeWAV(samples: out)
    }

    // Tier 1: Clean airy double-glint for copy / save confirmations
    private static func synthCopyConfirm() -> Data {
        let sr = 44_100.0, dur = 0.095
        let n = Int(sr * dur)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sr
            var v = 0.0
            if t < 0.05 {
                let e1 = exp(-t * 75.0) * min(1.0, t * 700.0)
                v += sin(2.0 * .pi * 880.0 * t) * e1 * 0.36
            }
            if t >= 0.026 {
                let t2 = t - 0.026
                let e2 = exp(-t2 * 52.0) * min(1.0, t2 * 700.0)
                v += sin(2.0 * .pi * 1174.66 * t2) * e2 * 0.42
            }
            out[i] = Float(v)
        }
        return makeWAV(samples: out)
    }

    // Tier 2: Damped air-slide micro-thud for drawers, ⌘K, and globe/flat-map transition
    private static func synthDrawerTick() -> Data {
        let sr = 44_100.0, dur = 0.044
        let n = Int(sr * dur)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sr
            let attack = min(1.0, t * 800.0)
            let freq = 195.0 - 80.0 * min(1.0, t / 0.032)
            let env = exp(-t * 95.0) * attack
            out[i] = Float(sin(2.0 * .pi * freq * t) * env * 0.56)
        }
        return makeWAV(samples: out)
    }

    // Tier 2: Restrained muted low double-thud for rejected actions / spotlight pulse
    private static func synthReject() -> Data {
        let sr = 44_100.0, dur = 0.115
        let n = Int(sr * dur)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sr
            let e1 = t < 0.042 ? exp(-t * 95.0) * min(1.0, t * 900.0) : 0.0
            let e2 = t >= 0.052 ? exp(-(t - 0.052) * 85.0) * min(1.0, (t - 0.052) * 900.0) : 0.0
            let tone = sin(2.0 * .pi * 165.0 * t) * 0.55 + sin(2.0 * .pi * 248.0 * t) * 0.18
            out[i] = Float(tone * (e1 + e2))
        }
        return makeWAV(samples: out)
    }

    // Tier 2: Mechanical unlatch release for SlideToPause commit
    private static func synthUnlatch() -> Data {
        let sr = 44_100.0, dur = 0.13
        let n = Int(sr * dur)
        var out = [Float](repeating: 0, count: n)
        var lp = 0.0
        for i in 0..<n {
            let t = Double(i) / sr
            lp = lp * 0.55 + noise(i + 41) * 0.45
            let latch = lp * exp(-t * 340.0) * min(1.0, t * 2000.0) * 0.34
            let f = 510.0 - 185.0 * min(1.0, t / 0.075)
            let body = sin(2.0 * .pi * f * t) * exp(-t * 34.0) * min(1.0, t * 500.0) * 0.48
            out[i] = Float(latch + body)
        }
        return makeWAV(samples: out)
    }

    // Tier 3: Warm two-note precision lock harmonic chime (G5 -> C6 + subtle harmonic sheen & micro-latch onset)
    private static func synthLockConfirm() -> Data {
        let sr = 44_100.0, dur = 0.27
        let n = Int(sr * dur)
        var out = [Float](repeating: 0, count: n)
        var lp = 0.0
        for i in 0..<n {
            let t = Double(i) / sr
            var v = 0.0
            lp = lp * 0.6 + noise(i + 9) * 0.4
            v += lp * exp(-t * 420.0) * min(1.0, t * 2400.0) * 0.16
            if t < 0.15 {
                let e1 = exp(-t * 25.0) * min(1.0, t * 320.0)
                v += (sin(2 * .pi * 784.0 * t) * 0.38 + sin(2 * .pi * 1568.0 * t) * 0.08) * e1
            }
            if t >= 0.062 {
                let t2 = t - 0.062
                let e2 = exp(-t2 * 18.0) * min(1.0, t2 * 320.0)
                v += (sin(2 * .pi * 1046.5 * t2) * 0.44 + sin(2 * .pi * 2093.0 * t2) * 0.07) * e2
            }
            out[i] = Float(v)
        }
        return makeWAV(samples: out)
    }

    // Tier 3: Restrained low muted double-tone alert with warm sub-body
    private static func synthAlertPulse() -> Data {
        let sr = 44_100.0, dur = 0.24
        let n = Int(sr * dur)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sr
            let e1 = t < 0.09 ? exp(-t * 32.0) * min(1.0, t * 260.0) : 0
            let e2 = t >= 0.11 ? exp(-(t - 0.11) * 28.0) * min(1.0, (t - 0.11) * 260.0) : 0
            let sig = sin(2 * .pi * 320.0 * t) * 0.38 + sin(2 * .pi * 160.0 * t) * 0.22
            out[i] = Float(sig * (e1 + e2))
        }
        return makeWAV(samples: out)
    }
}

// MARK: - Flight Deck v3 Palette Themes

enum FlightDeckTheme: String, CaseIterable, Identifiable {
    case airbus = "airbus"
    case firstclass = "firstclass"
    case transpacific = "transpacific"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .airbus: return "极夜白瓷"
        case .firstclass: return "曜石黑金"
        case .transpacific: return "深海湛蓝"
        }
    }

    var night: Color {
        switch self {
        case .airbus: return Color(red: 0.027, green: 0.035, blue: 0.059)
        case .firstclass: return Color(red: 0.035, green: 0.031, blue: 0.027)
        case .transpacific: return Color(red: 0.024, green: 0.043, blue: 0.086)
        }
    }
    var ocean: Color {
        switch self {
        case .airbus: return Color(red: 0.031, green: 0.043, blue: 0.071)
        case .firstclass: return Color(red: 0.043, green: 0.039, blue: 0.035)
        case .transpacific: return Color(red: 0.027, green: 0.051, blue: 0.106)
        }
    }
    var land: Color {
        switch self {
        case .airbus: return Color(red: 0.086, green: 0.114, blue: 0.169)
        case .firstclass: return Color(red: 0.114, green: 0.102, blue: 0.086)
        case .transpacific: return Color(red: 0.075, green: 0.129, blue: 0.227)
        }
    }
    var landStroke: Color {
        switch self {
        case .airbus: return Color(red: 0.71, green: 0.82, blue: 0.96).opacity(0.16)
        case .firstclass: return Color(red: 0.94, green: 0.84, blue: 0.67).opacity(0.18)
        case .transpacific: return Color(red: 0.51, green: 0.74, blue: 1.0).opacity(0.20)
        }
    }
    var passTop: Color {
        switch self {
        case .airbus: return Color(red: 0.063, green: 0.071, blue: 0.098)
        case .firstclass: return Color(red: 0.075, green: 0.071, blue: 0.063)
        case .transpacific: return Color(red: 0.051, green: 0.078, blue: 0.141)
        }
    }
    var passBottom: Color {
        switch self {
        case .airbus: return Color(red: 0.047, green: 0.055, blue: 0.078)
        case .firstclass: return Color(red: 0.055, green: 0.051, blue: 0.043)
        case .transpacific: return Color(red: 0.035, green: 0.059, blue: 0.110)
        }
    }
    var accent: Color {
        switch self {
        case .airbus: return Color(red: 0.118, green: 0.878, blue: 0.667)
        case .firstclass: return Color(red: 0.902, green: 0.765, blue: 0.529)
        case .transpacific: return Color(red: 0.231, green: 0.910, blue: 0.769)
        }
    }
    var atmosphere: Color {
        switch self {
        case .airbus: return Color(red: 0.298, green: 0.604, blue: 1.0)
        case .firstclass: return Color(red: 0.902, green: 0.765, blue: 0.529)
        case .transpacific: return Color(red: 0.231, green: 0.510, blue: 0.965)
        }
    }
    var signal: Color {
        switch self {
        case .airbus: return Color(red: 0.961, green: 0.651, blue: 0.137)
        case .firstclass: return Color(red: 0.220, green: 0.851, blue: 0.663)
        case .transpacific: return Color(red: 0.376, green: 0.647, blue: 0.980)
        }
    }
    var danger: Color { Color(red: 1.0, green: 0.271, blue: 0.329) }
    var foil: Color {
        switch self {
        case .airbus: return Color(red: 0.75, green: 0.90, blue: 1.0).opacity(0.13)
        case .firstclass: return Color(red: 0.96, green: 0.84, blue: 0.63).opacity(0.15)
        case .transpacific: return Color(red: 0.43, green: 0.75, blue: 1.0).opacity(0.15)
        }
    }
    var ctaGradient: [Color] {
        switch self {
        case .airbus: return [Color(red: 0.97, green: 0.98, blue: 1.0), Color(red: 0.90, green: 0.93, blue: 0.97)]
        case .firstclass: return [Color(red: 0.933, green: 0.824, blue: 0.635), Color(red: 0.784, green: 0.616, blue: 0.369)]
        case .transpacific: return [Color(red: 0.231, green: 0.510, blue: 0.965), Color(red: 0.145, green: 0.388, blue: 0.922)]
        }
    }
    var ctaText: Color {
        switch self {
        case .airbus: return Color(red: 0.031, green: 0.039, blue: 0.059)
        case .firstclass: return Color(red: 0.082, green: 0.067, blue: 0.039)
        case .transpacific: return .white
        }
    }
}

private struct FlightDeckThemeKey: EnvironmentKey { static let defaultValue = FlightDeckTheme.airbus }
extension EnvironmentValues {
    var flightDeckTheme: FlightDeckTheme {
        get { self[FlightDeckThemeKey.self] }
        set { self[FlightDeckThemeKey.self] = newValue }
    }
}

// MARK: - 100% Offline Geo & Country.mmdb Reader (Zero Network Calls, Zero IP Leaks)

/// A country looked up from a real IPv4 in the local Country.mmdb. Country level only: no city, no time zone.
struct GeoCountryInfo: Equatable, Sendable {
    let iso: String
    let chineseName: String
    /// Approximate country centre for drawing; nil for countries the map has no position for.
    let lon: Double?
    let lat: Double?
}

/// Pure-Swift MaxMind DB v2 reader for Clash Verge's local Country.mmdb (100% offline).
final class OfflineMMDBReader: @unchecked Sendable {
    /// Country of an address (Clash Verge's Country.mmdb).
    static let shared = OfflineMMDBReader(fileName: "Country.mmdb")
    /// Network owner of an address (Clash Verge's ASN.mmdb), e.g. "Cox Communications Inc." AS22773.
    static let asn = OfflineMMDBReader(fileName: "ASN.mmdb")

    private let data: Data?
    private let nodeCount: Int
    private let recordSize: Int
    private let nodeByteSize: Int
    private let treeSize: Int
    private let dataSectionStart: Int
    private let ipVersion: Int
    private var ipv4StartNode: Int = 0
    private var cache: [String: String] = [:]
    private let lock = NSLock()

    private init(fileName: String) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent("Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/" + fileName),
            home.appendingPathComponent(".config/mihomo/" + fileName),
            home.appendingPathComponent(".config/clash/" + fileName),
        ]
        guard let url = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let raw = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            self.data = nil
            self.nodeCount = 0; self.recordSize = 0; self.nodeByteSize = 0
            self.treeSize = 0; self.dataSectionStart = 0; self.ipVersion = 4
            return
        }
        let marker = Data([0xAB, 0xCD, 0xEF]) + Data("MaxMind.com".utf8)
        let searchStart = max(0, raw.count - 131_072)
        guard let markerRange = raw.range(of: marker, options: .backwards, in: searchStart..<raw.count) else {
            self.data = nil
            self.nodeCount = 0; self.recordSize = 0; self.nodeByteSize = 0
            self.treeSize = 0; self.dataSectionStart = 0; self.ipVersion = 4
            return
        }
        let metaOffset = markerRange.upperBound
        let (metaVal, _) = Self.decodeValue(raw, offset: metaOffset, dataBase: metaOffset)
        guard case .map(let meta) = metaVal,
              let nc = meta["node_count"]?.intValue,
              let rs = meta["record_size"]?.intValue,
              nc > 0, (rs == 24 || rs == 28 || rs == 32) else {
            self.data = nil
            self.nodeCount = 0; self.recordSize = 0; self.nodeByteSize = 0
            self.treeSize = 0; self.dataSectionStart = 0; self.ipVersion = 4
            return
        }
        self.data = raw
        self.nodeCount = nc
        self.recordSize = rs
        self.nodeByteSize = (rs * 2) / 8
        self.treeSize = nc * self.nodeByteSize
        self.dataSectionStart = self.treeSize + 16
        self.ipVersion = meta["ip_version"]?.intValue ?? 6

        if self.ipVersion == 6 {
            var node = 0
            for _ in 0..<96 {
                guard node < nc else { break }
                node = readRecord(raw, node: node, bit: 0)
            }
            self.ipv4StartNode = node
        }
    }

    func lookupISO(ipv4: String) -> String? {
        cached(ipv4) { root in
            for key in ["country", "registered_country"] {
                if case .map(let country) = root[key], case .string(let iso) = country["iso_code"], !iso.isEmpty { return iso.uppercased() }
            }
            return nil
        }
    }

    /// Owner of the address block, e.g. (22773, "Cox Communications Inc.").
    func lookupASN(ipv4: String) -> (number: Int, organization: String)? {
        let text = cached(ipv4) { root in
            guard case .string(let org) = root["autonomous_system_organization"], !org.isEmpty else { return nil }
            return "\(root["autonomous_system_number"]?.intValue ?? 0)\t" + org
        }
        guard let parts = text?.split(separator: "\t", maxSplits: 1), parts.count == 2 else { return nil }
        return (Int(parts[0]) ?? 0, String(parts[1]))
    }

    /// Looks up the record for an IPv4 and caches what `extract` returns (lookups happen on every globe frame).
    private func cached(_ ipv4: String, _ extract: ([String: MMDBValue]) -> String?) -> String? {
        let trimmed = ipv4.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        if let hit = cache[trimmed] { lock.unlock(); return hit.isEmpty ? nil : hit }
        lock.unlock()
        let result = record(ipv4: trimmed).flatMap(extract)
        lock.lock()
        if cache.count > 256 { cache.removeAll(keepingCapacity: true) }
        cache[trimmed] = result ?? ""
        lock.unlock()
        return result
    }

    private func record(ipv4: String) -> [String: MMDBValue]? {
        guard let raw = data, nodeCount > 0 else { return nil }
        let parts = ipv4.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return nil }
        let addr = (UInt32(parts[0]) << 24) | (UInt32(parts[1]) << 16) | (UInt32(parts[2]) << 8) | UInt32(parts[3])

        var node = ipVersion == 6 ? ipv4StartNode : 0
        for i in 0..<32 {
            if node >= nodeCount { break }
            let bit = Int((addr >> (31 - i)) & 1)
            node = readRecord(raw, node: node, bit: bit)
        }
        guard node > nodeCount else { return nil }
        let offset = (node - nodeCount) - 16 + dataSectionStart
        guard offset >= dataSectionStart, offset < raw.count else { return nil }
        let (val, _) = Self.decodeValue(raw, offset: offset, dataBase: dataSectionStart)
        guard case .map(let root) = val else { return nil }
        return root
    }

    private func readRecord(_ raw: Data, node: Int, bit: Int) -> Int {
        let base = node * nodeByteSize
        guard base + nodeByteSize <= raw.count else { return nodeCount }
        switch recordSize {
        case 24:
            let off = base + (bit == 0 ? 0 : 3)
            return (Int(raw[off]) << 16) | (Int(raw[off + 1]) << 8) | Int(raw[off + 2])
        case 28:
            let mid = Int(raw[base + 3])
            if bit == 0 {
                return ((mid & 0xF0) << 20) | (Int(raw[base]) << 16) | (Int(raw[base + 1]) << 8) | Int(raw[base + 2])
            } else {
                return ((mid & 0x0F) << 24) | (Int(raw[base + 4]) << 16) | (Int(raw[base + 5]) << 8) | Int(raw[base + 6])
            }
        case 32:
            let off = base + (bit == 0 ? 0 : 4)
            return (Int(raw[off]) << 24) | (Int(raw[off + 1]) << 16) | (Int(raw[off + 2]) << 8) | Int(raw[off + 3])
        default:
            return nodeCount
        }
    }

    private enum MMDBValue {
        case map([String: MMDBValue])
        case array([MMDBValue])
        case string(String)
        case uint(UInt64)
        case other
        var intValue: Int? { if case .uint(let u) = self { return Int(u) }; return nil }
    }

    private static func decodeValue(_ raw: Data, offset: Int, dataBase: Int, depth: Int = 0) -> (MMDBValue, Int) {
        guard depth < 10, offset >= 0, offset < raw.count else { return (.other, offset) }
        let ctrl = raw[offset]
        var cursor = offset + 1
        var typeNum = Int(ctrl >> 5)
        if typeNum == 1 {
            // Pointer
            let pSize = Int((ctrl >> 3) & 0x03)
            let baseVal = Int(ctrl & 0x07)
            var ptr = 0
            switch pSize {
            case 0:
                guard cursor < raw.count else { return (.other, cursor) }
                ptr = (baseVal << 8) + Int(raw[cursor]); cursor += 1
            case 1:
                guard cursor + 1 < raw.count else { return (.other, cursor) }
                ptr = ((baseVal << 16) + (Int(raw[cursor]) << 8) + Int(raw[cursor + 1])) + 2048; cursor += 2
            case 2:
                guard cursor + 2 < raw.count else { return (.other, cursor) }
                ptr = ((baseVal << 24) + (Int(raw[cursor]) << 16) + (Int(raw[cursor + 1]) << 8) + Int(raw[cursor + 2])) + 526_336; cursor += 3
            default:
                guard cursor + 3 < raw.count else { return (.other, cursor) }
                ptr = (Int(raw[cursor]) << 24) + (Int(raw[cursor + 1]) << 16) + (Int(raw[cursor + 2]) << 8) + Int(raw[cursor + 3]); cursor += 4
            }
            let (val, _) = decodeValue(raw, offset: dataBase + ptr, dataBase: dataBase, depth: depth + 1)
            return (val, cursor)
        }
        if typeNum == 0 {
            guard cursor < raw.count else { return (.other, cursor) }
            typeNum = Int(raw[cursor]) + 7
            cursor += 1
        }
        var size = Int(ctrl & 0x1F)
        if size == 29 {
            guard cursor < raw.count else { return (.other, cursor) }
            size = 29 + Int(raw[cursor]); cursor += 1
        } else if size == 30 {
            guard cursor + 1 < raw.count else { return (.other, cursor) }
            size = 285 + (Int(raw[cursor]) << 8) + Int(raw[cursor + 1]); cursor += 2
        } else if size == 31 {
            guard cursor + 2 < raw.count else { return (.other, cursor) }
            size = 65_821 + (Int(raw[cursor]) << 16) + (Int(raw[cursor + 1]) << 8) + Int(raw[cursor + 2]); cursor += 3
        }

        switch typeNum {
        case 2: // UTF-8 string
            guard cursor + size <= raw.count else { return (.other, raw.count) }
            let str = String(decoding: raw[cursor..<(cursor + size)], as: UTF8.self)
            return (.string(str), cursor + size)
        case 5, 6, 9, 10: // Unsigned ints
            guard cursor + size <= raw.count else { return (.other, raw.count) }
            var acc: UInt64 = 0
            for i in 0..<size { acc = (acc << 8) | UInt64(raw[cursor + i]) }
            return (.uint(acc), cursor + size)
        case 7: // Map
            var dict: [String: MMDBValue] = [:]
            for _ in 0..<size {
                let (kVal, nextC) = decodeValue(raw, offset: cursor, dataBase: dataBase, depth: depth + 1)
                let (vVal, afterC) = decodeValue(raw, offset: nextC, dataBase: dataBase, depth: depth + 1)
                cursor = afterC
                if case .string(let key) = kVal { dict[key] = vVal }
            }
            return (.map(dict), cursor)
        case 11: // Array
            var items: [MMDBValue] = []
            for _ in 0..<size {
                let (item, nextC) = decodeValue(raw, offset: cursor, dataBase: dataBase, depth: depth + 1)
                cursor = nextC
                items.append(item)
            }
            return (.array(items), cursor)
        case 14: // Bool (payload is in size)
            return (.other, cursor)
        default:
            return (.other, min(raw.count, cursor + size))
        }
    }
}

/// Offline country lookup. Hop countries shown as facts come only from real IPv4s via the local Country.mmdb;
/// node-name keywords are used only to label a node by what its own name says (node chooser filters).
enum GuardGeoEngine {
    /// Approximate country centres used only to place a pin on the map (country level, never a city).
    private static let centres: [String: (lon: Double, lat: Double)] = [
        "US": (-98.5, 39.5), "CA": (-106.3, 56.1), "MX": (-102.5, 23.6), "BR": (-51.9, -14.2), "AR": (-63.6, -38.4), "CL": (-71.5, -35.7),
        "GB": (-2.0, 54.0), "IE": (-8.0, 53.4), "FR": (2.2, 46.2), "DE": (10.4, 51.2), "NL": (5.3, 52.1), "BE": (4.5, 50.5), "CH": (8.2, 46.8),
        "IT": (12.6, 41.9), "ES": (-3.7, 40.5), "PT": (-8.2, 39.4), "SE": (18.6, 60.1), "NO": (8.5, 60.5), "FI": (25.7, 61.9), "DK": (9.5, 56.3),
        "PL": (19.1, 51.9), "AT": (14.6, 47.5), "CZ": (15.5, 49.8), "RU": (37.6, 55.7), "UA": (31.2, 48.4), "TR": (35.2, 39.0), "IL": (34.9, 31.0),
        "AE": (54.0, 23.4), "SA": (45.1, 23.9), "IN": (78.9, 20.6), "PK": (69.3, 30.4), "CN": (104.2, 35.9), "HK": (114.1, 22.3), "MO": (113.5, 22.2),
        "TW": (121.0, 23.7), "JP": (138.3, 36.2), "KR": (127.8, 35.9), "SG": (103.8, 1.35), "MY": (101.9, 4.2), "TH": (100.9, 15.9), "VN": (108.3, 14.1),
        "PH": (121.8, 12.9), "ID": (113.9, -0.8), "AU": (133.8, -25.3), "NZ": (174.9, -40.9), "ZA": (22.9, -30.6), "EG": (30.8, 26.8), "NG": (8.7, 9.1),
        "KZ": (66.9, 48.0), "MN": (103.8, 46.9), "KH": (104.9, 12.6), "BD": (90.4, 23.7), "LU": (6.1, 49.8), "RO": (24.9, 45.9), "HU": (19.5, 47.2),
        "GR": (21.8, 39.1), "BG": (25.5, 42.7), "RS": (21.0, 44.0), "LT": (23.9, 55.2), "LV": (24.6, 56.9), "EE": (25.0, 58.6), "IS": (-19.0, 64.9),
    ]

    static func country(iso: String) -> GeoCountryInfo {
        let code = iso.uppercased()
        let name = Locale(identifier: "zh_Hans").localizedString(forRegionCode: code) ?? code
        let c = centres[code]
        return GeoCountryInfo(iso: code, chineseName: name, lon: c?.lon, lat: c?.lat)
    }

    /// Country of a real IPv4, or nil when there is no address, no Country.mmdb, or no entry for it.
    static func locate(ip: String?) -> GeoCountryInfo? {
        guard let ip, let iso = OfflineMMDBReader.shared.lookupISO(ipv4: ip) else { return nil }
        return country(iso: iso)
    }

    /// "1.2.3.4:443" -> "1.2.3.4"; a bare address is returned unchanged.
    static func host(of endpoint: String?) -> String? {
        guard let raw = endpoint?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        let parts = raw.split(separator: ":")
        return parts.count == 2 ? String(parts[0]) : raw
    }

    private static let nameKeywords: [(iso: String, keys: [String])] = [
        ("HK", ["🇭🇰", "香港", "hong kong", "hongkong", "hkg", "hk"]),
        ("US", ["🇺🇸", "美国", "美國", "united states", "america", "us", "usa", "美西", "美东", "los angeles", "洛杉矶", "san jose", "圣何塞", "硅谷", "seattle", "西雅图", "new york", "纽约", "dallas", "达拉斯", "chicago", "芝加哥", "lax", "sjc"]),
        ("JP", ["🇯🇵", "日本", "japan", "tokyo", "osaka", "jp", "jpn", "tyo", "nrt"]),
        ("SG", ["🇸🇬", "新加坡", "狮城", "singapore", "sg", "sgp", "sin"]),
        ("TW", ["🇹🇼", "台湾", "台灣", "taiwan", "taipei", "tw", "tpe"]),
        ("GB", ["🇬🇧", "英国", "英國", "london", "uk", "gb", "lhr", "ldn"]),
        ("KR", ["🇰🇷", "韩国", "韓國", "korea", "seoul", "kr", "icn"]),
        ("DE", ["🇩🇪", "德国", "德國", "germany", "frankfurt", "de", "fra"]),
        ("FR", ["🇫🇷", "法国", "法國", "france", "paris", "fr", "cdg"]),
        ("NL", ["🇳🇱", "荷兰", "荷蘭", "netherlands", "amsterdam", "nl", "ams"]),
        ("CA", ["🇨🇦", "加拿大", "canada", "vancouver", "toronto", "ca", "yvr"]),
        ("AU", ["🇦🇺", "澳洲", "澳大利亚", "australia", "sydney", "au", "syd"]),
        ("CH", ["🇨🇭", "瑞士", "switzerland", "zurich", "ch", "zrh"]),
        ("SE", ["🇸🇪", "瑞典", "sweden", "stockholm", "se", "arn"]),
        ("IE", ["🇮🇪", "爱尔兰", "ireland", "dublin", "ie", "dub"]),
        ("IN", ["🇮🇳", "印度", "india", "mumbai", "in"]),
        ("MY", ["🇲🇾", "马来西亚", "malaysia", "my", "kul"]),
        ("TH", ["🇹🇭", "泰国", "thailand", "bangkok", "th", "bkk"]),
        ("PH", ["🇵🇭", "菲律宾", "philippines", "manila", "ph"]),
        ("VN", ["🇻🇳", "越南", "vietnam", "vn"]),
        ("TR", ["🇹🇷", "土耳其", "turkey", "istanbul", "tr"]),
        ("AE", ["🇦🇪", "阿联酋", "迪拜", "dubai", "ae", "dxb"]),
        ("BR", ["🇧🇷", "巴西", "brazil", "br"]),
        ("RU", ["🇷🇺", "俄罗斯", "russia", "moscow", "ru"]),
        ("IT", ["🇮🇹", "意大利", "italy", "milan", "it"]),
        ("ES", ["🇪🇸", "西班牙", "spain", "madrid", "es"]),
        ("ID", ["🇮🇩", "印尼", "indonesia", "jakarta", "id"]),
        ("NZ", ["🇳🇿", "新西兰", "new zealand", "auckland", "nz"]),
        ("MO", ["🇲🇴", "澳门", "澳門", "macau", "mo"]),
    ]

    /// Returns explicit ISO code ONLY when the node name genuinely contains a country/city indicator (returns nil for untagged local nodes!).
    static func detectISO(nodeName: String?) -> String? {
        guard let nodeName, !nodeName.isEmpty else { return nil }
        let lower = nodeName.lowercased()
        let tokens = Set(lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        func matchesKey(_ key: String) -> Bool {
            if key.count <= 3 && key.allSatisfy(\.isASCII) { return tokens.contains(key) }
            return lower.contains(key)
        }
        for entry in nameKeywords {
            if entry.keys.contains(where: matchesKey) { return entry.iso }
        }
        return nil
    }

    /// Strips leading regional-indicator flag emoji (e.g. "🇭🇰 香港 A01" -> "香港 A01") when displaying our crisp vector flag badge.
    static func stripLeadingFlagEmoji(_ name: String) -> String {
        var scalars = name.unicodeScalars[...]
        while let first = scalars.first {
            let v = first.value
            let isRegionalIndicator = (0x1F1E6...0x1F1FF).contains(v)
            let isSpaceOrSep = first == " " || first == "\u{FE0F}" || first == "\u{200D}"
            if isRegionalIndicator || isSpaceOrSep {
                scalars = scalars.dropFirst()
            } else {
                break
            }
        }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? name : cleaned
    }

    /// Clean aviation-style protocol abbreviation (never ugly truncated "HYST" or "PROX").
    static func shortProtocolLabel(_ kind: String?) -> String? {
        guard let raw = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return nil }
        switch raw {
        case "hysteria2", "hy2": return "HY2"
        case "hysteria": return "HY1"
        case "shadowsocks", "ss": return "SS"
        case "shadowsocksr", "ssr": return "SSR"
        case "vless": return "VLESS"
        case "vmess": return "VMESS"
        case "trojan": return "TROJAN"
        case "socks5", "socks": return "SOCKS5"
        case "tuic": return "TUIC"
        case "wireguard", "wg": return "WG"
        case "http", "https": return raw.uppercased()
        default: return String(raw.prefix(6)).uppercased()
        }
    }

    /// Smart aviation-style hop headline: displays the 2-letter ISO country code when hops cross countries
    /// (e.g. HK -> JP), and promotes a concise uppercase node callsign (e.g. DMIT -> COX) when both hops
    /// sit in the same country so the boarding pass never collapses into a duplicate "US -> US".
    static func smartHopHeadline(iso: String?, displayName: String, sameCountry: Bool) -> String {
        let fallback = iso ?? "--"
        guard sameCountry else { return fallback }
        let cleaned = stripLeadingFlagEmoji(displayName)
        let countryUpper = (iso ?? "").uppercased()
        let tokens = cleaned
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let meaningful = tokens.compactMap { token -> String? in
            let letters = String(token.unicodeScalars.filter { CharacterSet.letters.contains($0) && $0.isASCII }).uppercased()
            return letters.count >= 2 ? letters : nil
        }
        if let best = meaningful.first(where: { $0 != countryUpper && $0 != "USA" }) ?? meaningful.first {
            return String(best.prefix(5))
        }
        return fallback
    }

    struct HomeCity: Identifiable, Equatable {
        let id: String
        let name: String
        let lon: Double
        let lat: Double
    }

    /// Cities offered for "本机位置", plus the city used for each common system time zone.
    static let homeCities: [HomeCity] = [
        .init(id: "shanghai", name: "上海", lon: 121.5, lat: 31.2), .init(id: "beijing", name: "北京", lon: 116.4, lat: 39.9),
        .init(id: "guangzhou", name: "广州", lon: 113.3, lat: 23.1), .init(id: "shenzhen", name: "深圳", lon: 114.1, lat: 22.5),
        .init(id: "chengdu", name: "成都", lon: 104.1, lat: 30.7), .init(id: "hongkong", name: "香港", lon: 114.2, lat: 22.3),
        .init(id: "taipei", name: "台北", lon: 121.5, lat: 25.0), .init(id: "tokyo", name: "东京", lon: 139.7, lat: 35.7),
        .init(id: "seoul", name: "首尔", lon: 127.0, lat: 37.6), .init(id: "singapore", name: "新加坡", lon: 103.8, lat: 1.35),
        .init(id: "london", name: "伦敦", lon: -0.1, lat: 51.5), .init(id: "losangeles", name: "洛杉矶", lon: -118.2, lat: 34.1),
        .init(id: "newyork", name: "纽约", lon: -74.0, lat: 40.7),
    ]
    private static let zoneCityIDs: [String: String] = [
        "Asia/Shanghai": "shanghai", "Asia/Chongqing": "chengdu", "Asia/Hong_Kong": "hongkong", "Asia/Macau": "hongkong",
        "Asia/Taipei": "taipei", "Asia/Tokyo": "tokyo", "Asia/Seoul": "seoul", "Asia/Singapore": "singapore",
        "Europe/London": "london", "America/Los_Angeles": "losangeles", "America/New_York": "newyork",
    ]
    /// UserDefaults key for "本机位置": "auto" (by system time zone) or a city id.
    static let homeSettingKey = "guard.homeLocation"

    /// Where the route starts: the city the user chose, or the city of the system time zone. Never a network lookup.
    static func localOrigin(timeZone: TimeZone = .current, defaults: UserDefaults = .standard) -> (lon: Double, lat: Double, city: String)? {
        let choice = defaults.string(forKey: homeSettingKey) ?? "auto"
        if choice != "auto", let c = homeCities.first(where: { $0.id == choice }) { return (c.lon, c.lat, c.name) }
        guard let id = zoneCityIDs[timeZone.identifier], let c = homeCities.first(where: { $0.id == id }) else { return nil }
        return (c.lon, c.lat, c.name)
    }

    /// Map positions for the two hops. Hops in different countries sit on their country centres; two hops in
    /// the same country are spread a few degrees apart around its centre so the hop between them is visible
    /// (the database is country level: the spread is schematic, and the pins say the city is unknown).
    static func hopPositions(entry: GeoCountryInfo?, exit: GeoCountryInfo?) -> (front: (lon: Double, lat: Double)?, exit: (lon: Double, lat: Double)?) {
        func pos(_ g: GeoCountryInfo?) -> (lon: Double, lat: Double)? { g.flatMap { g in g.lon.flatMap { lo in g.lat.map { (lo, $0) } } } }
        guard let a = pos(entry), let b = pos(exit), entry?.iso == exit?.iso else { return (pos(entry), pos(exit)) }
        return ((a.lon - 7, a.lat + 1.5), (b.lon + 7, b.lat - 1.5))
    }

    /// "DMIT", "Cox": the first word of the network owner, for a pin label.
    static func ownerShortName(_ organization: String) -> String {
        let first = organization.split(separator: " ").first.map(String.init) ?? organization
        return String(first.prefix(10))
    }

    /// Great-circle distance in km between two lon/lat points.
    static func distanceKM(_ a: (lon: Double, lat: Double), _ b: (lon: Double, lat: Double)) -> Double {
        let p1 = a.lat * .pi / 180, p2 = b.lat * .pi / 180
        let dLat = p2 - p1, dLon = (b.lon - a.lon) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(p1) * cos(p2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * 6371 * asin(min(1, sqrt(h)))
    }

    /// Point on Earth where the sun is overhead at `date` (lon, lat in degrees). Low-precision model
    /// (declination from day of year, longitude from UTC time): good to about a degree, enough to place the terminator.
    static func subsolarPoint(at date: Date) -> (lon: Double, lat: Double) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let day = Double(cal.ordinality(of: .day, in: .year, for: date) ?? 1)
        let c = cal.dateComponents([.hour, .minute, .second], from: date)
        let hours = Double(c.hour ?? 0) + Double(c.minute ?? 0) / 60 + Double(c.second ?? 0) / 3600
        let decl = -23.44 * cos(2 * .pi / 365 * (day + 10))
        var lon = -15 * (hours - 12)
        if lon < -180 { lon += 360 }
        if lon > 180 { lon -= 360 }
        return (lon, decl)
    }

    /// Central angle between two country centres in radians, used only to size the drawn arc.
    static func arcAngle(from a: GeoCountryInfo, to b: GeoCountryInfo) -> Double {
        guard let la1 = a.lat, let lo1 = a.lon, let la2 = b.lat, let lo2 = b.lon else { return 0 }
        let p1 = la1 * .pi / 180, p2 = la2 * .pi / 180
        let dLat = p2 - p1, dLon = (lo2 - lo1) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(p1) * cos(p2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * asin(min(1, sqrt(h)))
    }

    /// Camera target: the midpoint of the whole route (origin and both hops), or nil when nothing has a position.
    static func globeTarget(entry: GeoCountryInfo?, exit: GeoCountryInfo?) -> (lon: Double, lat: Double)? {
        let hops = hopPositions(entry: entry, exit: exit)
        var pts = [hops.front, hops.exit].compactMap { $0 }.map { ($0.lon, $0.lat) }
        // With an origin, centre between it and the exit (weighted 2:3 toward the exit, where the hops are)
        // so the long first leg is in view and the last hop is not squeezed against the limb.
        if let o = localOrigin(), let end = hops.exit ?? hops.front {
            pts = [(o.lon, o.lat), (o.lon, o.lat), (end.lon, end.lat), (end.lon, end.lat), (end.lon, end.lat)]
        }
        guard !pts.isEmpty else { return nil }
        var x = 0.0, y = 0.0, z = 0.0
        for (lo, la) in pts {
            let l = lo * .pi / 180, p = la * .pi / 180
            x += cos(p) * cos(l); y += cos(p) * sin(l); z += sin(p)
        }
        let midLon = atan2(y, x) * 180 / .pi
        let midLat = max(8, min(42, atan2(z, sqrt(x * x + y * y)) * 180 / .pi))
        return (midLon, midLat)
    }
}

/// Flag + ISO code of a measured country, or a neutral "--" when the location is unknown.
struct CountryCodeTag: View {
    let geo: GeoCountryInfo?
    var fontSize: CGFloat = 9.5
    var flagWidth: CGFloat = 12
    var tint: Color = .white.opacity(0.76)

    var body: some View {
        HStack(spacing: 4) {
            if let geo { CountryFlagBadge(iso: geo.iso, width: flagWidth, height: flagWidth * 0.7) }
            Text(geo?.iso ?? "--")
                .font(.system(size: fontSize, weight: .bold, design: .monospaced))
                .foregroundStyle(geo == nil ? .white.opacity(0.38) : tint)
        }
        .help(geo.map { "\($0.chineseName)（按 IP 查询）" } ?? "位置未知")
    }
}

extension View {
    /// The one press feel for every button style: sink to 97 % (98 % for small pills and menu items),
    /// dim a touch, spring back on release.
    func pressFeedback(_ pressed: Bool, enabled: Bool = true, small: Bool = false) -> some View {
        let down = pressed && enabled
        return scaleEffect(down ? (small ? 0.98 : 0.97) : 1)
            .brightness(down ? -0.04 : 0)
            .animation(GuardTokens.tactile, value: down)
            .onChange(of: down) { _, isDown in
                if isDown { GuardHaptics.pressDown() }
            }
    }

    /// Adds crisp Force Touch scroll notches & rubber-band edge bumps to any ScrollView (zero idle CPU, macOS 15+).
    @ViewBuilder
    func scrollTactileFeedback(_ axis: Axis = .vertical, notchStep: CGFloat? = nil) -> some View {
        if #available(macOS 15.0, *) {
            modifier(ScrollTactileFeedbackModifier(axis: axis, notchStep: notchStep ?? (axis == .vertical ? 115 : 95)))
        } else {
            self
        }
    }

    /// Digits roll when `value` changes, including changes that arrive from the backend (which are not in an
    /// animation transaction on their own). Respects Reduce Motion.
    func rollingNumber<V: Equatable>(_ value: V, motion: Bool) -> some View {
        contentTransition(motion ? .numericText() : .identity)
            .animation(motion ? GuardTokens.snappy : nil, value: value)
    }
}

@available(macOS 15.0, *)
private struct ScrollTactileMetrics: Equatable {
    let offset: CGFloat
    let maxOffset: CGFloat
    let scrollable: Bool
}

@available(macOS 15.0, *)
private struct ScrollTactileFeedbackModifier: ViewModifier {
    let axis: Axis
    let notchStep: CGFloat

    @GuardViewState private var lastNotch: Int? = nil
    @GuardViewState private var hitStartEdge = false
    @GuardViewState private var hitEndEdge = false
    @GuardViewState private var armed = false

    func body(content: Content) -> some View {
        content.onScrollGeometryChange(for: ScrollTactileMetrics.self) { geo in
            if axis == .vertical {
                let raw = geo.contentOffset.y + geo.contentInsets.top
                let maxOff = max(0, geo.contentSize.height - geo.containerSize.height)
                return ScrollTactileMetrics(offset: raw, maxOffset: maxOff, scrollable: maxOff > 6)
            } else {
                let raw = geo.contentOffset.x + geo.contentInsets.leading
                let maxOff = max(0, geo.contentSize.width - geo.containerSize.width)
                return ScrollTactileMetrics(offset: raw, maxOffset: maxOff, scrollable: maxOff > 6)
            }
        } action: { oldVal, newVal in
            guard newVal.scrollable else {
                lastNotch = nil
                hitStartEdge = false
                hitEndEdge = false
                return
            }
            if !armed {
                armed = true
                lastNotch = Int(floor(max(0, min(newVal.maxOffset, newVal.offset)) / notchStep))
                return
            }
            guard abs(newVal.offset - oldVal.offset) > 0.5 else { return }

            // 1. Rubber-band edge bump (top/leading or bottom/trailing boundary)
            if newVal.offset < -3.0 {
                if !hitStartEdge {
                    hitStartEdge = true
                    GuardHaptics.scrollBoundary()
                }
            } else if newVal.offset > 1.0 {
                hitStartEdge = false
            }

            if newVal.offset > newVal.maxOffset + 3.0 {
                if !hitEndEdge {
                    hitEndEdge = true
                    GuardHaptics.scrollBoundary()
                }
            } else if newVal.offset < newVal.maxOffset - 1.0 {
                hitEndEdge = false
            }

            // 2. Smooth discrete scroll wheel detent notches within content bounds
            if newVal.offset >= 0 && newVal.offset <= newVal.maxOffset {
                let notch = Int(floor(newVal.offset / notchStep))
                if let prev = lastNotch, notch != prev {
                    GuardHaptics.scrollDetent()
                }
                lastNotch = notch
            }
        }
    }
}

/// The round × used to close drawers and toasts: turns a quarter on hover.
struct CloseMark: View {
    var size: CGFloat = 24
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hovered = false

    var body: some View {
        Image(systemName: "xmark")
            .font(.system(size: size * 0.42, weight: .bold))
            .foregroundStyle(.white.opacity(hovered ? 0.92 : 0.68))
            .rotationEffect(.degrees(hovered && motion ? 90 : 0))
            .frame(width: size, height: size)
            .background(Color.white.opacity(hovered ? 0.14 : 0.08), in: Circle())
            .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.7))
            .animation(motion ? GuardTokens.snappy : nil, value: hovered)
            .onHover { hovered = $0 }
    }
}

/// Hover hints drawn at the window's top layer (see `floatingTipLayer`), so no scroll area or card can clip them.
struct FloatingTip: Identifiable {
    let id: String
    let text: String
    let anchor: Anchor<CGRect>
}

struct FloatingTipKey: PreferenceKey {
    static let defaultValue: [FloatingTip] = []
    static func reduce(value: inout [FloatingTip], nextValue: () -> [FloatingTip]) { value.append(contentsOf: nextValue()) }
}

extension View {
    /// Shows `text` above this view while non-nil.
    func floatingTip(_ text: String?, id: String) -> some View {
        anchorPreference(key: FloatingTipKey.self, value: .bounds) { anchor in
            text.map { [FloatingTip(id: id, text: $0, anchor: anchor)] } ?? []
        }
    }

    /// Put once on a window's root view: draws every `floatingTip` above all content, kept inside the window.
    func floatingTipLayer() -> some View {
        overlayPreferenceValue(FloatingTipKey.self) { tips in
            GeometryReader { geo in
                ForEach(tips) { tip in
                    let r = geo[tip.anchor]
                    Text(tip.text)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .fixedSize()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color(red: 0.05, green: 0.065, blue: 0.10).opacity(0.96), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.7))
                        .shadow(color: .black.opacity(0.55), radius: 6, y: 3)
                        .position(x: min(max(r.midX, 60), geo.size.width - 60), y: max(12, r.minY - 13))
                        .transition(.scale(scale: 0.9, anchor: .bottom).combined(with: .opacity))
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

/// Crisp rounded-rect vector micro-flag badge (zero sloppy OS emoji!).
struct CountryFlagBadge: View {
    let iso: String
    var width: CGFloat = 17
    var height: CGFloat = 11.5

    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let rect = CGRect(origin: .zero, size: size)
            switch iso.uppercased() {
            case "US":
                ctx.fill(Path(rect), with: .color(Color(red: 0.70, green: 0.13, blue: 0.20)))
                for i in stride(from: 1, to: 7, by: 2) {
                    ctx.fill(Path(CGRect(x: 0, y: CGFloat(i) * h / 7.0, width: w, height: h / 7.0)), with: .color(Color(white: 0.96)))
                }
                ctx.fill(Path(CGRect(x: 0, y: 0, width: w * 0.45, height: h * 0.56)), with: .color(Color(red: 0.14, green: 0.23, blue: 0.43)))
                for r in 0..<2 {
                    for c in 0..<3 {
                        let dot = CGRect(x: w * (0.07 + Double(c) * 0.13), y: h * (0.12 + Double(r) * 0.22), width: 1.3, height: 1.3)
                        ctx.fill(Path(ellipseIn: dot), with: .color(.white.opacity(0.92)))
                    }
                }
            case "HK":
                ctx.fill(Path(rect), with: .color(Color(red: 0.78, green: 0.06, blue: 0.18)))
                let r = min(w, h) * 0.24
                ctx.stroke(Path(ellipseIn: CGRect(x: w / 2 - r, y: h / 2 - r, width: r * 2, height: r * 2)), with: .color(.white.opacity(0.92)), style: StrokeStyle(lineWidth: 1.2, dash: [2, 1.5]))
                ctx.fill(Path(ellipseIn: CGRect(x: w / 2 - 1.1, y: h / 2 - 1.1, width: 2.2, height: 2.2)), with: .color(.white))
            case "JP":
                ctx.fill(Path(rect), with: .color(Color(white: 0.96)))
                let r = min(w, h) * 0.28
                ctx.fill(Path(ellipseIn: CGRect(x: w / 2 - r, y: h / 2 - r, width: r * 2, height: r * 2)), with: .color(Color(red: 0.74, green: 0.0, blue: 0.18)))
            case "SG":
                ctx.fill(Path(CGRect(x: 0, y: 0, width: w, height: h / 2)), with: .color(Color(red: 0.85, green: 0.17, blue: 0.23)))
                ctx.fill(Path(CGRect(x: 0, y: h / 2, width: w, height: h / 2)), with: .color(Color(white: 0.96)))
                ctx.fill(Path(ellipseIn: CGRect(x: w * 0.14, y: h * 0.09, width: h * 0.34, height: h * 0.34)), with: .color(.white))
                ctx.fill(Path(ellipseIn: CGRect(x: w * 0.19, y: h * 0.09, width: h * 0.32, height: h * 0.32)), with: .color(Color(red: 0.85, green: 0.17, blue: 0.23)))
            case "GB":
                ctx.fill(Path(rect), with: .color(Color(red: 0.08, green: 0.17, blue: 0.44)))
                var diag = Path(); diag.move(to: .zero); diag.addLine(to: CGPoint(x: w, y: h)); diag.move(to: CGPoint(x: w, y: 0)); diag.addLine(to: CGPoint(x: 0, y: h))
                ctx.stroke(diag, with: .color(.white), lineWidth: 2.2)
                ctx.stroke(diag, with: .color(Color(red: 0.78, green: 0.06, blue: 0.18)), lineWidth: 1.0)
                ctx.fill(Path(CGRect(x: w * 0.40, y: 0, width: w * 0.20, height: h)), with: .color(.white))
                ctx.fill(Path(CGRect(x: 0, y: h * 0.35, width: w, height: h * 0.30)), with: .color(.white))
                ctx.fill(Path(CGRect(x: w * 0.44, y: 0, width: w * 0.12, height: h)), with: .color(Color(red: 0.78, green: 0.06, blue: 0.18)))
                ctx.fill(Path(CGRect(x: 0, y: h * 0.41, width: w, height: h * 0.18)), with: .color(Color(red: 0.78, green: 0.06, blue: 0.18)))
            case "TW":
                ctx.fill(Path(rect), with: .color(Color(red: 0.86, green: 0.11, blue: 0.14)))
                ctx.fill(Path(CGRect(x: 0, y: 0, width: w * 0.5, height: h * 0.55)), with: .color(Color(red: 0.0, green: 0.15, blue: 0.52)))
                ctx.fill(Path(ellipseIn: CGRect(x: w * 0.16, y: h * 0.15, width: 3.4, height: 3.4)), with: .color(.white))
            case "DE":
                ctx.fill(Path(CGRect(x: 0, y: 0, width: w, height: h / 3)), with: .color(Color(white: 0.10)))
                ctx.fill(Path(CGRect(x: 0, y: h / 3, width: w, height: h / 3)), with: .color(Color(red: 0.82, green: 0.09, blue: 0.13)))
                ctx.fill(Path(CGRect(x: 0, y: 2 * h / 3, width: w, height: h / 3)), with: .color(Color(red: 0.96, green: 0.78, blue: 0.12)))
            case "FR":
                ctx.fill(Path(CGRect(x: 0, y: 0, width: w / 3, height: h)), with: .color(Color(red: 0.08, green: 0.22, blue: 0.60)))
                ctx.fill(Path(CGRect(x: w / 3, y: 0, width: w / 3, height: h)), with: .color(Color(white: 0.96)))
                ctx.fill(Path(CGRect(x: 2 * w / 3, y: 0, width: w / 3, height: h)), with: .color(Color(red: 0.84, green: 0.14, blue: 0.20)))
            case "NL":
                ctx.fill(Path(CGRect(x: 0, y: 0, width: w, height: h / 3)), with: .color(Color(red: 0.68, green: 0.11, blue: 0.16)))
                ctx.fill(Path(CGRect(x: 0, y: h / 3, width: w, height: h / 3)), with: .color(Color(white: 0.96)))
                ctx.fill(Path(CGRect(x: 0, y: 2 * h / 3, width: w, height: h / 3)), with: .color(Color(red: 0.13, green: 0.28, blue: 0.56)))
            case "KR":
                ctx.fill(Path(rect), with: .color(Color(white: 0.96)))
                let r = min(w, h) * 0.27
                ctx.fill(Path(ellipseIn: CGRect(x: w / 2 - r, y: h / 2 - r, width: r * 2, height: r * 2)), with: .color(Color(red: 0.06, green: 0.28, blue: 0.62)))
                ctx.fill(Path(CGRect(x: w / 2 - r, y: h / 2 - r, width: r * 2, height: r)), with: .color(Color(red: 0.80, green: 0.13, blue: 0.21)))
            case "CA":
                ctx.fill(Path(rect), with: .color(Color(white: 0.96)))
                ctx.fill(Path(CGRect(x: 0, y: 0, width: w * 0.26, height: h)), with: .color(Color(red: 0.84, green: 0.08, blue: 0.15)))
                ctx.fill(Path(CGRect(x: w * 0.74, y: 0, width: w * 0.26, height: h)), with: .color(Color(red: 0.84, green: 0.08, blue: 0.15)))
                ctx.fill(Path(ellipseIn: CGRect(x: w / 2 - 2.2, y: h / 2 - 2.2, width: 4.4, height: 4.4)), with: .color(Color(red: 0.84, green: 0.08, blue: 0.15)))
            case "AU":
                ctx.fill(Path(rect), with: .color(Color(red: 0.05, green: 0.14, blue: 0.44)))
                ctx.fill(Path(CGRect(x: 0, y: 0, width: w * 0.46, height: h * 0.5)), with: .color(Color(red: 0.78, green: 0.08, blue: 0.18)))
                ctx.fill(Path(ellipseIn: CGRect(x: w * 0.68, y: h * 0.26, width: 1.8, height: 1.8)), with: .color(.white))
                ctx.fill(Path(ellipseIn: CGRect(x: w * 0.78, y: h * 0.62, width: 1.8, height: 1.8)), with: .color(.white))
                ctx.fill(Path(ellipseIn: CGRect(x: w * 0.62, y: h * 0.68, width: 1.5, height: 1.5)), with: .color(.white))
            case "CH":
                ctx.fill(Path(rect), with: .color(Color(red: 0.84, green: 0.10, blue: 0.14)))
                ctx.fill(Path(CGRect(x: w * 0.43, y: h * 0.20, width: w * 0.14, height: h * 0.60)), with: .color(.white))
                ctx.fill(Path(CGRect(x: w * 0.30, y: h * 0.39, width: w * 0.40, height: h * 0.22)), with: .color(.white))
            default:
                ctx.fill(Path(rect), with: .color(Color(red: 0.14, green: 0.18, blue: 0.28)))
                let txt = Text(iso.prefix(2).uppercased()).font(.system(size: 7.5, weight: .bold, design: .monospaced)).foregroundStyle(.white.opacity(0.9))
                ctx.draw(txt, at: CGPoint(x: w / 2, y: h / 2))
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 2.5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.38), radius: 2, y: 1)
    }
}

/// Cached 128×128 procedural micro film-grain texture (0% runtime CPU, eliminates 8-bit gradient banding).
struct FilmGrainOverlay: View {
    var opacity: Double = 0.032

    private static let tile: Image? = {
        let size = 128
        var bytes = [UInt8](repeating: 0, count: size * size)
        var seed: UInt64 = 0x5DEECE66D
        for i in 0..<bytes.count {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            bytes[i] = UInt8((seed >> 33) & 0xFF)
        }
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(
                width: size,
                height: size,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: size,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: 0),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else { return nil }
        return Image(nsImage: NSImage(cgImage: cg, size: NSSize(width: size, height: size)))
    }()

    var body: some View {
        if let tile = Self.tile {
            tile
                .resizable(resizingMode: .tile)
                .interpolation(.none)
                .blendMode(.overlay)
                .opacity(opacity)
                .allowsHitTesting(false)
        }
    }
}

/// Bridges AppKit NSVisualEffectView for native macOS HUD vibrancy behind borderless frames.
struct VisualEffectBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

/// Configures clean borderless macOS chrome WITHOUT stealing interactive DragGestures from the 3D Globe, Vaul Drawer, or Hold Switch!
struct WindowChromeConfigurator: NSViewRepresentable {

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.isMovableByWindowBackground = false
                window.styleMask.insert(.fullSizeContentView)
                window.isOpaque = false
                window.backgroundColor = .clear
            }
        }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Dedicated titlebar drag strip so dragging the top chrome smoothly moves the window without fighting Globe/Drawer/Hold gestures.
struct WindowDragStrip: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragStripNSView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragStripNSView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

/// Opal-inspired organic GPU MeshGradient Obsidian Sanctuary backdrop (macOS 15–27 native, 0% idle CPU when paused).
struct OpalMeshBackdrop: View {
    let phase: String
    let isStarting: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.guardMotion) private var motion

    private var isGuarded: Bool { phase == "GUARDED" }
    private var isEmergency: Bool { ["BLOCKED", "ERROR", "COOLDOWN"].contains(phase) }
    private var isChecking: Bool {
        isStarting || ["CHECKING", "BROWSER_CHECKING", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING", "RESTORING"].contains(phase)
    }
    private var animates: Bool { motion && (isGuarded || isChecking || isEmergency) }

    var body: some View {
        ZStack {
            VisualEffectBackdrop(material: .hudWindow, blendingMode: .behindWindow)
                .ignoresSafeArea()

            (scheme == .dark
                ? GuardTokens.obsidianFloor.opacity(0.88)
                : Color(red: 0.96, green: 0.97, blue: 0.985).opacity(0.62))
                .ignoresSafeArea()

            if #available(macOS 15.0, *) {
                if animates {
                    TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { ctx in
                        meshLayer(t: ctx.date.timeIntervalSinceReferenceDate)
                    }
                } else {
                    meshLayer(t: 0)
                }
            } else {
                RadialGradient(
                    colors: [fallbackTint.opacity(scheme == .dark ? 0.28 : 0.16), .clear],
                    center: UnitPoint(x: 0.5, y: 0.14),
                    startRadius: 20,
                    endRadius: 300
                )
            }

            // Gallery top-down studio rim light + microscopic mineral film grain
            if scheme == .dark {
                RadialGradient(
                    colors: [
                        (isGuarded ? GuardTokens.luminousMint.opacity(0.14)
                            : isEmergency ? Color.red.opacity(0.16)
                            : isChecking ? Color.orange.opacity(0.14)
                            : Color.white.opacity(0.065)),
                        .clear,
                    ],
                    center: UnitPoint(x: 0.5, y: 0.0),
                    startRadius: 4,
                    endRadius: 240
                )
                .ignoresSafeArea()
                FilmGrainOverlay(opacity: 0.036).ignoresSafeArea()
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var fallbackTint: Color {
        if isEmergency { return .red }
        if isChecking { return .orange }
        if isGuarded { return GuardTokens.jewelTealTop }
        return .secondary
    }

    @available(macOS 15.0, *)
    private func meshLayer(t: Double) -> some View {
        let dx = Float(sin(t * 0.42) * 0.09)
        let dy = Float(cos(t * 0.36) * 0.06)
        let baseDark = scheme == .dark
        let voidC = baseDark ? GuardTokens.obsidianFloor : Color(red: 0.95, green: 0.965, blue: 0.985)

        let topL: Color
        let topC: Color
        let topR: Color
        let midC: Color

        if isEmergency {
            topL = Color(red: 0.62, green: 0.12, blue: 0.16).opacity(baseDark ? 0.52 : 0.22)
            topC = Color(red: 0.84, green: 0.20, blue: 0.18).opacity(baseDark ? 0.46 : 0.20)
            topR = Color(red: 0.72, green: 0.38, blue: 0.10).opacity(baseDark ? 0.32 : 0.16)
            midC = Color(red: 0.34, green: 0.08, blue: 0.12).opacity(baseDark ? 0.24 : 0.10)
        } else if isChecking {
            topL = Color(red: 0.68, green: 0.44, blue: 0.08).opacity(baseDark ? 0.44 : 0.20)
            topC = Color(red: 0.08, green: 0.62, blue: 0.56).opacity(baseDark ? 0.46 : 0.22)
            topR = Color(red: 0.78, green: 0.48, blue: 0.12).opacity(baseDark ? 0.34 : 0.16)
            midC = Color(red: 0.05, green: 0.32, blue: 0.34).opacity(baseDark ? 0.24 : 0.10)
        } else if isGuarded {
            topL = Color(red: 0.04, green: 0.52, blue: 0.46).opacity(baseDark ? 0.52 : 0.24)
            topC = Color(red: 0.06, green: 0.74, blue: 0.64).opacity(baseDark ? 0.48 : 0.22)
            topR = Color(red: 0.05, green: 0.36, blue: 0.54).opacity(baseDark ? 0.40 : 0.20)
            midC = Color(red: 0.03, green: 0.28, blue: 0.30).opacity(baseDark ? 0.30 : 0.12)
        } else {
            // Refined titanium-indigo studio falloff into true OLED obsidian
            topL = Color(red: 0.11, green: 0.14, blue: 0.20).opacity(baseDark ? 0.55 : 0.14)
            topC = Color(red: 0.15, green: 0.18, blue: 0.25).opacity(baseDark ? 0.50 : 0.12)
            topR = Color(red: 0.09, green: 0.12, blue: 0.18).opacity(baseDark ? 0.46 : 0.10)
            midC = Color(red: 0.05, green: 0.06, blue: 0.09).opacity(baseDark ? 0.35 : 0.08)
        }

        return MeshGradient(
            width: 3,
            height: 3,
            points: [
                [0.0, 0.0], [0.5 + dx * 0.6, 0.0], [1.0, 0.0],
                [0.0, 0.35 + dy], [0.5 - dx, 0.34 - dy], [1.0, 0.38 + dy * 0.7],
                [0.0, 1.0], [0.5, 1.0], [1.0, 1.0],
            ],
            colors: [
                topL, topC, topR,
                voidC.opacity(0.84), midC, voidC.opacity(0.88),
                voidC, voidC, voidC,
            ]
        )
        .opacity(0.96)
    }
}

/// Sculptural Multi-Faceted Opal Focus Gem Emblem (Anodized Obsidian-Titanium when paused; Luminous Emerald Prism when guarded).
struct OpalGemEmblem: View {
    let phase: String
    let isStarting: Bool
    var size: CGFloat = 68
    var onTap: (() -> Void)? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hovered = false
    @GuardViewState private var pressed = false
    @GuardViewState private var breathing = false

    private var isGuarded: Bool { phase == "GUARDED" }
    private var isEmergency: Bool { ["BLOCKED", "ERROR", "COOLDOWN"].contains(phase) }
    private var isChecking: Bool {
        isStarting || ["CHECKING", "BROWSER_CHECKING", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING", "RESTORING"].contains(phase)
    }

    private var coreSymbol: String {
        if isEmergency { return "exclamationmark" }
        if isChecking { return "sparkle" }
        if isGuarded { return "checkmark" }
        return "pause.fill"
    }

    private var accentColor: Color {
        if isEmergency { return .red }
        if isChecking { return .orange }
        if isGuarded { return GuardTokens.luminousMint }
        return Color(red: 0.62, green: 0.68, blue: 0.78)
    }

    var body: some View {
        let outerR = size * 0.31
        let bezelInset = max(4, size * 0.085)
        let innerR = max(6, outerR - bezelInset * 0.65)
        let coreSize = size * 0.52
        let coreR = coreSize * 0.30
        let outerShape = RoundedRectangle(cornerRadius: outerR, style: .continuous)
        let innerWellShape = RoundedRectangle(cornerRadius: innerR, style: .continuous)
        let coreShape = RoundedRectangle(cornerRadius: coreR, style: .continuous)
        let interactive = onTap != nil

        ZStack {
            // Soft ambient optical halo
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            accentColor.opacity(
                                isGuarded ? (breathing ? 0.44 : 0.28)
                                    : (isEmergency || isChecking ? 0.34 : 0.11)
                            ),
                            .clear,
                        ],
                        center: .center,
                        startRadius: size * 0.14,
                        endRadius: size * 0.94
                    )
                )
                .frame(width: size * 1.82, height: size * 1.82)
                .scaleEffect(motion && isGuarded && breathing ? 1.09 : 0.96)
                .allowsHitTesting(false)

            // Layer 1: Machined Metallic / Glass Outer Bezel
            outerShape
                .fill(
                    LinearGradient(
                        colors: scheme == .dark
                            ? [
                                Color.white.opacity(hovered && interactive ? 0.26 : (isGuarded ? 0.20 : 0.15)),
                                accentColor.opacity(isGuarded || isChecking || isEmergency ? 0.18 : 0.06),
                                Color(red: 0.032, green: 0.040, blue: 0.056).opacity(0.96),
                            ]
                            : [
                                Color.white.opacity(0.96),
                                accentColor.opacity(isGuarded ? 0.16 : 0.06),
                                Color(red: 0.88, green: 0.90, blue: 0.94),
                            ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: size, height: size)
                .overlay(
                    // 45° optical diagonal refraction sheen (glides subtly on hover)
                    LinearGradient(
                        colors: [.clear, Color.white.opacity(scheme == .dark ? (hovered ? 0.24 : 0.12) : 0.45), .clear],
                        startPoint: hovered ? .top : .topLeading,
                        endPoint: hovered ? .bottomTrailing : .bottom
                    )
                    .rotationEffect(.degrees(-22))
                    .clipShape(outerShape)
                )
                .overlay(
                    // Precision top-left specular bevel stroke
                    outerShape.strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(scheme == .dark ? (hovered && interactive ? 0.56 : 0.38) : 0.98),
                                accentColor.opacity(isGuarded || isChecking || isEmergency ? 0.52 : 0.18),
                                Color.white.opacity(0.06),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.05
                    )
                )
                .shadow(color: .black.opacity(scheme == .dark ? 0.62 : 0.16), radius: 14, y: 8)
                .shadow(color: accentColor.opacity(isGuarded || isEmergency ? (hovered ? 0.42 : 0.30) : 0.08), radius: hovered ? 26 : 18, y: 8)

            // Layer 2: Recessed Precision Chamfer Well
            innerWellShape
                .fill(
                    LinearGradient(
                        colors: scheme == .dark
                            ? [Color.black.opacity(0.55), Color(red: 0.05, green: 0.06, blue: 0.085).opacity(0.88)]
                            : [Color.black.opacity(0.06), Color.white.opacity(0.75)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: size - bezelInset * 2, height: size - bezelInset * 2)
                .overlay(
                    innerWellShape.strokeBorder(
                        LinearGradient(
                            colors: [Color.black.opacity(0.45), Color.white.opacity(scheme == .dark ? 0.14 : 0.70)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                )

            // Layer 3: Sculpted Optical Prism Core
            coreShape
                .fill(
                    RadialGradient(
                        colors: isGuarded
                            ? [Color(red: 0.56, green: 0.98, blue: 0.90), GuardTokens.jewelTealTop, Color(red: 0.02, green: 0.24, blue: 0.22)]
                            : isEmergency
                            ? [Color(red: 1.0, green: 0.52, blue: 0.48), Color.red, Color(red: 0.42, green: 0.06, blue: 0.08)]
                            : isChecking
                            ? [Color(red: 1.0, green: 0.84, blue: 0.36), Color.orange, Color(red: 0.38, green: 0.18, blue: 0.04)]
                            : [Color(red: 0.32, green: 0.37, blue: 0.46), Color(red: 0.16, green: 0.19, blue: 0.26), Color(red: 0.08, green: 0.095, blue: 0.135)],
                        center: UnitPoint(x: 0.30, y: 0.22),
                        startRadius: 1,
                        endRadius: coreSize * 0.88
                    )
                )
                .frame(width: coreSize, height: coreSize)
                .overlay(
                    // Crisp specular catchlight on top-left facet of the gem core
                    coreShape.strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(isGuarded ? 0.72 : 0.34),
                                Color.white.opacity(0.05),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.85
                    )
                )
                .shadow(color: accentColor.opacity(isGuarded || isChecking || isEmergency ? 0.62 : 0.16), radius: isGuarded ? 14 : 6)

            // Top-left micro pinpoint glass catchlight
            Circle()
                .fill(Color.white.opacity(isGuarded ? 0.82 : 0.42))
                .frame(width: max(2.2, size * 0.05), height: max(2.2, size * 0.05))
                .blur(radius: 0.5)
                .offset(x: -coreSize * 0.26, y: -coreSize * 0.26)
                .allowsHitTesting(false)

            if isChecking {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
            } else {
                Image(systemName: coreSymbol)
                    .font(.system(size: coreSize * 0.44, weight: .bold))
                    .foregroundStyle(isGuarded ? Color(red: 0.02, green: 0.20, blue: 0.18) : Color.white.opacity(isEmergency ? 0.96 : 0.86))
                    .shadow(color: .black.opacity(isGuarded ? 0.12 : 0.40), radius: 2, y: 1)
                    .contentTransition(motion ? .symbolEffect(.replace) : .identity)
            }
        }
        .frame(width: size, height: size)
        .scaleEffect(pressed ? 0.93 : (hovered && interactive ? 1.045 : 1.0))
        .animation(motion ? GuardTokens.tactile : nil, value: hovered)
        .animation(motion ? GuardTokens.tactile : nil, value: pressed)
        .animation(motion ? GuardTokens.smooth : nil, value: phase)
        .contentShape(outerShape)
        .onHover { if interactive { hovered = $0 } }
        .onTapGesture {
            guard let onTap else { return }
            withAnimation(GuardTokens.tactile) { pressed = true }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 130_000_000)
                withAnimation(GuardTokens.tactile) { pressed = false }
            }
            onTap()
        }
        .onAppear {
            if motion && isGuarded {
                withAnimation(.easeInOut(duration: 3.2).repeatForever(autoreverses: true)) { breathing = true }
            }
        }
        .onChange(of: phase) { _, _ in
            if motion && isGuarded {
                breathing = false
                withAnimation(.easeInOut(duration: 3.2).repeatForever(autoreverses: true)) { breathing = true }
            } else {
                breathing = false
            }
        }
    }
}

/// Flighty-inspired single sweeping orbital Bezier arc with comet-tail packet glow, relay pulse ripple, and synchronized station hover lighting.
struct FlightyTrajectoryArc: View {
    let frontName: String
    let frontProtocol: String?
    let landingName: String
    let landingProtocol: String?
    let active: Bool
    let emergency: Bool
    var compact: Bool = false
    let onTapFront: () -> Void
    let onTapLanding: () -> Void
    let onTapLocal: () -> Void

    @Environment(\.guardMotion) private var motion
    @Environment(\.colorScheme) private var scheme
    @GuardViewState private var hoveredSlot: Int? = nil

    private var strokeColor: Color {
        if emergency { return .red }
        if active { return GuardTokens.luminousMint }
        return .secondary
    }

    private func shortProtocol(_ proto: String?) -> String? {
        guard let p = proto?.uppercased(), !p.isEmpty else { return nil }
        if p == "HYSTERIA2" { return "HY2" }
        if p == "SHADOWSOCKS" { return "SS" }
        return p
    }

    var body: some View {
        VStack(spacing: compact ? 3 : 5) {
            // Single Sweeping Orbital Bezier Curve + Comet-Tail Packet + Synchronized Hover Nodes
            Group {
                if active && motion {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                        let t = CGFloat((ctx.date.timeIntervalSinceReferenceDate * 0.42).truncatingRemainder(dividingBy: 1.0))
                        trajectoryCanvas(pulseProgress: t)
                    }
                } else {
                    trajectoryCanvas(pulseProgress: nil)
                }
            }
            .frame(height: compact ? 38 : 58)

            // 3 Spatial Anchor Labels (Synchronized lift + dot illumination — zero clunky hover boxes!)
            HStack(alignment: .top, spacing: 4) {
                Button {
                    onTapLocal()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("MAC")
                            .font(.system(size: compact ? 11 : 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(hoveredSlot == 0 ? Color.primary : Color.primary.opacity(0.90))
                        Text(compact ? "UID LOCK" : "UID 物理锁")
                            .font(.system(size: compact ? 8.5 : 10, weight: .medium, design: compact ? .monospaced : .default))
                            .tracking(compact ? 0.6 : 0)
                            .foregroundStyle(hoveredSlot == 0 ? Color.primary.opacity(0.75) : Color.secondary)
                    }
                    .padding(.horizontal, compact ? 2 : 5)
                    .padding(.vertical, compact ? 1 : 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .offset(y: hoveredSlot == 0 && motion ? -1.5 : 0)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoveredSlot = $0 ? 0 : (hoveredSlot == 0 ? nil : hoveredSlot) }

                Button {
                    onTapFront()
                } label: {
                    VStack(alignment: .center, spacing: 2) {
                        Text(frontName)
                            .font(.system(size: compact ? 11 : 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(hoveredSlot == 1 ? GuardTokens.luminousMint : Color.primary)
                            .lineLimit(1)
                        if compact {
                            if let sp = shortProtocol(frontProtocol) {
                                Text(sp)
                                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                    .tracking(0.6)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Text(frontProtocol.map { "前置 · \($0.uppercased())" } ?? "前置节点")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(hoveredSlot == 1 ? Color.primary.opacity(0.82) : Color.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, compact ? 2 : 5)
                    .padding(.vertical, compact ? 1 : 3)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .offset(y: hoveredSlot == 1 && motion ? -1.5 : 0)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoveredSlot = $0 ? 1 : (hoveredSlot == 1 ? nil : hoveredSlot) }
                .help("点击查看或更换前置节点")

                Button {
                    onTapLanding()
                } label: {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(landingName)
                            .font(.system(size: compact ? 11 : 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(active || hoveredSlot == 2 ? (emergency ? Color.red : GuardTokens.luminousMint) : Color.primary)
                            .lineLimit(1)
                        if compact {
                            if let sp = shortProtocol(landingProtocol) {
                                Text(sp)
                                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                    .tracking(0.6)
                                    .foregroundStyle(active ? strokeColor.opacity(0.85) : Color.secondary)
                            }
                        } else {
                            Text(landingProtocol.map { "落地 · \($0.uppercased())" } ?? "落地节点")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(active || hoveredSlot == 2 ? strokeColor.opacity(0.88) : Color.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, compact ? 2 : 5)
                    .padding(.vertical, compact ? 1 : 3)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .offset(y: hoveredSlot == 2 && motion ? -1.5 : 0)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoveredSlot = $0 ? 2 : (hoveredSlot == 2 ? nil : hoveredSlot) }
                .help("点击查看或更换落地节点")
            }
            .animation(motion ? GuardTokens.tactile : nil, value: hoveredSlot)
        }
    }

    private func trajectoryCanvas(pulseProgress: CGFloat?) -> some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let padX: CGFloat = compact ? 14 : 22
            let baseY = h - (compact ? 6 : 9)
            let p0 = CGPoint(x: padX, y: baseY)
            let p2 = CGPoint(x: w - padX, y: baseY)
            let ctrl = CGPoint(x: w * 0.5, y: -(h * 0.42))
            let pApex = quadPoint(p0, ctrl, p2, 0.5)

            var path = Path()
            path.move(to: p0)
            path.addQuadCurve(to: p2, control: ctrl)

            // Precision baseline dashed orbital track
            ctx.stroke(
                path,
                with: .color(Color.primary.opacity(scheme == .dark ? 0.16 : 0.16)),
                style: StrokeStyle(lineWidth: 1.25, lineCap: .round, dash: [2.5, 4.5])
            )

            // Subtle aviation instrument quarter ticks along the trajectory
            for tickT in [CGFloat(0.25), CGFloat(0.75)] {
                let tp = quadPoint(p0, ctrl, p2, tickT)
                ctx.fill(
                    Path(ellipseIn: CGRect(x: tp.x - 1.1, y: tp.y - 1.1, width: 2.2, height: 2.2)),
                    with: .color(active ? strokeColor.opacity(0.45) : Color.primary.opacity(0.22))
                )
            }

            // Active luminous orbital trajectory
            if active || emergency {
                let grad = GraphicsContext.Shading.linearGradient(
                    Gradient(colors: emergency
                        ? [Color.red.opacity(0.45), Color.red, Color.orange]
                        : [Color.secondary.opacity(0.26), GuardTokens.jewelTealTop, GuardTokens.luminousMint]),
                    startPoint: p0,
                    endPoint: p2
                )
                ctx.stroke(path, with: grad, style: StrokeStyle(lineWidth: compact ? 1.8 : 2.1, lineCap: .round))
            }

            // Comet-Tail luminous packet + relay apex pulse ripple when crossing Hop 1
            if let t = pulseProgress {
                let steps = 10
                let tailSpan: CGFloat = 0.16
                for i in 1...steps {
                    let frac = CGFloat(i) / CGFloat(steps)
                    let sampleT = t - tailSpan * (1.0 - frac)
                    if sampleT >= 0 && sampleT <= 1 {
                        let spt = quadPoint(p0, ctrl, p2, sampleT)
                        let r = (compact ? 1.2 : 1.7) * frac
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: spt.x - r, y: spt.y - r, width: r * 2, height: r * 2)),
                            with: .color(strokeColor.opacity(Double(frac * frac) * 0.72))
                        )
                    }
                }
                let pt = quadPoint(p0, ctrl, p2, t)
                let glowR: CGFloat = compact ? 7 : 10.5
                ctx.fill(
                    Path(ellipseIn: CGRect(x: pt.x - glowR, y: pt.y - glowR, width: glowR * 2, height: glowR * 2)),
                    with: .radialGradient(
                        Gradient(colors: [strokeColor.opacity(0.85), .clear]),
                        center: pt,
                        startRadius: 1,
                        endRadius: glowR
                    )
                )
                let coreR: CGFloat = compact ? 2.2 : 3.0
                ctx.fill(Path(ellipseIn: CGRect(x: pt.x - coreR, y: pt.y - coreR, width: coreR * 2, height: coreR * 2)), with: .color(.white))

                // Relay ripple at DMIT apex when comet passes through t ∈ [0.46, 0.72]
                let apexDelta = t - 0.48
                if apexDelta > 0 && apexDelta < 0.24 {
                    let rp = apexDelta / 0.24
                    let rr = (compact ? 5.0 : 6.5) + rp * (compact ? 8.0 : 12.0)
                    ctx.stroke(
                        Path(ellipseIn: CGRect(x: pApex.x - rr, y: pApex.y - rr, width: rr * 2, height: rr * 2)),
                        with: .color(strokeColor.opacity(Double(1.0 - rp) * 0.55)),
                        lineWidth: 1.1
                    )
                }
            }

            // 3 Spatial anchor nodes with synchronized hover halos!
            drawNode(
                ctx: ctx,
                at: p0,
                radius: compact ? 2.8 : 3.4,
                fill: hoveredSlot == 0 ? Color.white : Color.secondary.opacity(0.88),
                ring: hoveredSlot == 0,
                haloColor: hoveredSlot == 0 ? Color.white.opacity(0.32) : nil
            )
            drawNode(
                ctx: ctx,
                at: pApex,
                radius: compact ? 3.5 : (hoveredSlot == 1 ? 5.2 : 4.4),
                fill: (active || hoveredSlot == 1) ? GuardTokens.luminousMint : Color.secondary.opacity(0.72),
                ring: true,
                haloColor: (hoveredSlot == 1 || active) ? GuardTokens.luminousMint.opacity(hoveredSlot == 1 ? 0.52 : 0.22) : nil
            )
            drawNode(
                ctx: ctx,
                at: p2,
                radius: compact ? 3.5 : (hoveredSlot == 2 ? 5.2 : 4.4),
                fill: (active || emergency || hoveredSlot == 2) ? (emergency ? Color.red : GuardTokens.luminousMint) : Color.secondary.opacity(0.72),
                ring: true,
                haloColor: (hoveredSlot == 2 || active || emergency) ? (emergency ? Color.red : GuardTokens.luminousMint).opacity(hoveredSlot == 2 ? 0.54 : 0.26) : nil
            )
        }
    }

    private func drawNode(ctx: GraphicsContext, at pt: CGPoint, radius: CGFloat, fill: Color, ring: Bool, haloColor: Color?) {
        if let haloColor {
            let hr = radius + (compact ? 5.0 : 7.0)
            ctx.fill(
                Path(ellipseIn: CGRect(x: pt.x - hr, y: pt.y - hr, width: hr * 2, height: hr * 2)),
                with: .radialGradient(Gradient(colors: [haloColor, .clear]), center: pt, startRadius: radius * 0.5, endRadius: hr)
            )
        }
        if ring {
            let outer = CGRect(x: pt.x - radius - 2, y: pt.y - radius - 2, width: (radius + 2) * 2, height: (radius + 2) * 2)
            ctx.fill(Path(ellipseIn: outer), with: .color(scheme == .dark ? GuardTokens.obsidianFloor : .white))
        }
        let rect = CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2)
        ctx.fill(Path(ellipseIn: rect), with: .color(fill))
    }

    private func quadPoint(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
        let u = 1 - t
        return CGPoint(
            x: u * u * a.x + 2 * u * t * c.x + t * t * b.x,
            y: u * u * a.y + 2 * u * t * c.y + t * t * b.y
        )
    }
}

/// Full-width Opal Hardware Action Capsule:
/// Single-click Jewel Teal to Arm when paused; 0.55s Hold-to-Pause left-to-right amber charge sweep when guarded.
struct HardwareActionCapsule: View {
    let phase: String
    let isStarting: Bool
    let busy: Bool
    let canArm: Bool
    let canPause: Bool
    let connected: Bool
    let startTitle: String
    let countdownText: String?
    let onArm: () -> Void
    let onPause: () -> Void
    let onReconnect: () -> Void
    var onHoldProgressChanged: ((CGFloat) -> Void)? = nil

    @Environment(\.colorScheme) private var scheme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hovered = false
    @GuardViewState private var pressed = false
    @GuardViewState private var holding = false
    @GuardViewState private var holdProgress: Double = 0
    @GuardViewState private var holdHint = false
    @GuardViewState private var holdTask: Task<Void, Never>? = nil

    private var isGuarded: Bool { phase == "GUARDED" }
    private var isPausedLike: Bool { ["PAUSED", "ORDINARY_LOCKED"].contains(phase) }
    private var isCooldown: Bool { phase == "COOLDOWN" }
    private var isEmergency: Bool { ["BLOCKED", "ERROR"].contains(phase) }
    private var requiresHold: Bool { isGuarded && canPause && connected }
    private let holdDuration: Double = 0.55

    private var disabled: Bool {
        if !connected { return busy }
        if isStarting { return true }
        if isPausedLike { return !canArm }
        return !canPause
    }

    private var titleText: String {
        if !connected { return "重新连接后台" }
        if isStarting { return "正在隔离自检…" }
        if isCooldown, let cd = countdownText { return "恢复倒计时 \(cd) · 暂停保护" }
        if isPausedLike { return startTitle + "保护…" }
        if isGuarded {
            if holding { return holdProgress >= 0.98 ? "正在暂停保护…" : "继续按住以暂停（松手取消）" }
            if holdHint { return "请按住 0.55 秒防误触暂停" }
            return "按住 0.55s 暂停保护"
        }
        return "立即暂停并恢复普通联网"
    }

    private var leadingSymbol: String {
        if !connected { return "arrow.clockwise" }
        if isPausedLike { return "shield.lefthalf.filled" }
        if isGuarded { return holding ? "pause.circle.fill" : "hand.tap.fill" }
        return "stop.circle.fill"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        GeometryReader { geo in
            ZStack {
                // Background surface
                if isPausedLike && connected {
                    shape.fill(
                        LinearGradient(
                            colors: disabled
                                ? [Color.primary.opacity(0.08), Color.primary.opacity(0.06)]
                                : [GuardTokens.jewelTealTop.opacity(hovered ? 1.0 : 0.94), GuardTokens.jewelTealBottom],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                } else if isEmergency || isCooldown {
                    shape.fill(
                        LinearGradient(
                            colors: [Color.red.opacity(hovered ? 0.36 : 0.28), Color.red.opacity(0.20)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                } else {
                    shape.fill(
                        scheme == .dark
                            ? Color.white.opacity(hovered && !disabled ? 0.09 : 0.055)
                            : Color.black.opacity(hovered && !disabled ? 0.08 : 0.05)
                    )
                }

                // Left-to-right amber Hold-to-Pause Charge Sweep
                if holding || holdProgress > 0.005 {
                    HStack(spacing: 0) {
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    colors: [Color.orange.opacity(0.32), Color.orange.opacity(0.62)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(0, geo.size.width * CGFloat(holdProgress)))
                        Spacer(minLength: 0)
                    }
                    .clipShape(shape)
                }

                // Border rim light
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            holding ? Color.orange.opacity(0.65)
                                : (isPausedLike && !disabled ? Color.white.opacity(0.30)
                                    : (isEmergency || isCooldown ? Color.red.opacity(0.45) : Color.white.opacity(scheme == .dark ? (hovered ? 0.22 : 0.13) : 0.65))),
                            Color.primary.opacity(0.06),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.95
                )

                // Label
                HStack(spacing: 8) {
                    if isStarting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: leadingSymbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(
                                isPausedLike && connected && !disabled ? Color.white
                                    : (holding ? Color.orange : (isEmergency || isCooldown ? Color.red.opacity(0.95) : Color.primary.opacity(0.88)))
                            )
                    }
                    Text(titleText)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(
                            isPausedLike && connected
                                ? Color.white.opacity(disabled ? 0.45 : 0.97)
                                : (holding ? Color.white : Color.primary.opacity(disabled ? 0.45 : 0.92))
                        )
                        .monospacedDigit()
                }
            }
            .shadow(
                color: isPausedLike && connected && !disabled
                    ? GuardTokens.jewelTealBottom.opacity(hovered ? 0.44 : 0.30)
                    : (holding ? Color.orange.opacity(0.24) : .black.opacity(0.18)),
                radius: hovered || holding ? 14 : 8,
                y: 4
            )
            .scaleEffect(pressed || holding ? 0.985 : 1.0)
            .animation(GuardTokens.tactile, value: pressed)
            .animation(GuardTokens.tactile, value: holding)
            .animation(.easeOut(duration: 0.15), value: hovered)
            .contentShape(shape)
            .onHover { hovered = $0 }
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !disabled else { return }
                        if requiresHold {
                            startHoldIfNeeded()
                        } else if !pressed {
                            pressed = true
                        }
                    }
                    .onEnded { value in
                        guard !disabled else { return }
                        let inside = value.location.x >= -12 && value.location.x <= geo.size.width + 12
                            && value.location.y >= -12 && value.location.y <= geo.size.height + 12
                        if requiresHold {
                            cancelHold(wasShortTap: inside && holdProgress < 0.95)
                        } else {
                            pressed = false
                            if inside { fireSingleAction() }
                        }
                    }
            )
        }
        .frame(height: 50)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(titleText)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            guard !disabled else { return }
            if requiresHold { onPause() } else { fireSingleAction() }
        }
        .onChange(of: phase) { _, _ in cancelHold(wasShortTap: false) }
    }

    private func fireSingleAction() {
        if !connected { onReconnect() }
        else if isPausedLike { onArm() }
        else { onPause() }
    }

    private func startHoldIfNeeded() {
        guard !holding else { return }
        holding = true
        holdHint = false
        holdProgress = 0
        holdTask?.cancel()
        let start = Date()
        holdTask = Task { @MainActor in
            while !Task.isCancelled {
                let p = min(1.0, Date().timeIntervalSince(start) / holdDuration)
                holdProgress = p
                if p >= 1.0 {
                    holding = false
                    holdProgress = 0
                    onPause()
                    return
                }
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
        }
    }

    private func cancelHold(wasShortTap: Bool) {
        holdTask?.cancel()
        holdTask = nil
        let hadProgress = holdProgress > 0
        holding = false
        withAnimation(GuardTokens.snappy) { holdProgress = 0 }
        if wasShortTap && hadProgress {
            holdHint = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_300_000_000)
                withAnimation(.easeOut(duration: 0.2)) { holdHint = false }
            }
        }
    }
}

/// Overlapping Flight Deck icon cluster: spring fan-out on hover + individual tile lift + instant floating pill tooltip.
struct OverlappingAppStack: View {
    let apps: [ProtectedApplication]
    let guarded: Bool
    var chipSize: CGFloat = 25
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme
    @GuardViewState private var groupHovered = false
    @GuardViewState private var hoveredID: String? = nil

    var body: some View {
        HStack(spacing: groupHovered && motion ? 3.5 : -6.5) {
            ForEach(Array(apps.prefix(5).enumerated()), id: \.element.id) { idx, app in
                let isFocus = hoveredID == app.id
                AppGlyph(path: app.path, size: chipSize, isCLI: app.isCLI, name: app.name)
                    .padding(1.5)
                    .background(theme.passBottom, in: RoundedRectangle(cornerRadius: chipSize * 0.30, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: chipSize * 0.30, style: .continuous)
                            .strokeBorder(Color.white.opacity(isFocus ? 0.38 : 0.16), lineWidth: isFocus ? 0.95 : 0.65)
                    )
                    .shadow(color: .black.opacity(isFocus ? 0.65 : 0.42), radius: isFocus ? 7 : 3, y: isFocus ? 4 : 2)
                    .scaleEffect(isFocus && motion ? 1.13 : 1.0)
                    .offset(y: isFocus && motion ? -4.0 : 0)
                    .floatingTip(isFocus ? (app.isCLI ? "\(app.name) CLI" : app.name) : nil, id: "app-" + app.id)
                    .zIndex(isFocus ? 30 : Double(10 - idx))
                    .onHover { inside in
                        withAnimation(motion ? GuardTokens.tactile : nil) {
                            hoveredID = inside ? app.id : (hoveredID == app.id ? nil : hoveredID)
                        }
                    }
            }
        }
        .animation(motion ? GuardTokens.snappy : nil, value: groupHovered)
        .onHover { groupHovered = $0 }
    }
}

/// Vaul-grade Asymmetric Draggable Family Drawer with live background depth interpolation & in-place morphing.
struct FamilyDrawerOverlay<Content: View>: View {
    let title: String
    var badgeText: String? = nil
    var badgeTint: Color = .teal
    var drawerHeight: CGFloat = 470
    var onBack: (() -> Void)? = nil
    var trailingActionTitle: String? = nil
    var trailingActionDisabled: Bool = false
    var onTrailingAction: (() -> Void)? = nil
    var useIconClose: Bool = false
    /// Esc closes via the icon button unless the drawer's own content already owns Esc (its own Cancel).
    var escapeOnIconClose: Bool = true
    var dragProgress: Binding<CGFloat>? = nil
    let onClose: () -> Void
    let content: Content

    @Environment(\.colorScheme) private var scheme
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme
    @GuardViewState private var dragOffset: CGFloat = 0
    @GuardViewState private var handleHovered = false
    @GuardViewState private var pastCloseThreshold = false
    /// Dragging the header down past this distance (or flicking) closes the drawer.
    private let closeDistance: CGFloat = 92

    init(
        title: String,
        badgeText: String? = nil,
        badgeTint: Color = .teal,
        drawerHeight: CGFloat = 470,
        onBack: (() -> Void)? = nil,
        trailingActionTitle: String? = nil,
        trailingActionDisabled: Bool = false,
        onTrailingAction: (() -> Void)? = nil,
        useIconClose: Bool = false,
        escapeOnIconClose: Bool = true,
        dragProgress: Binding<CGFloat>? = nil,
        onClose: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.badgeText = badgeText
        self.badgeTint = badgeTint
        self.drawerHeight = drawerHeight
        self.onBack = onBack
        self.trailingActionTitle = trailingActionTitle
        self.trailingActionDisabled = trailingActionDisabled
        self.onTrailingAction = onTrailingAction
        self.useIconClose = useIconClose
        self.escapeOnIconClose = escapeOnIconClose
        self.dragProgress = dragProgress
        self.onClose = onClose
        self.content = content()
    }

    var body: some View {
        let clampedProgress = min(1, max(0, dragOffset / 300))
        ZStack(alignment: .bottom) {
            Color.black.opacity((scheme == .dark ? 0.56 : 0.28) * (1 - Double(clampedProgress)))
                .ignoresSafeArea()
                .onTapGesture {
                    onClose()
                }

            VStack(spacing: 0) {
                // Interactive Vaul Drag Handle + Header
                VStack(spacing: 0) {
                    // The grabber answers the pointer: wider on hover, stretches and takes the accent while
                    // dragged, and pops once with a haptic when a release would close the drawer.
                    let dragging = dragOffset > 0.5
                    Capsule()
                        .fill(pastCloseThreshold ? theme.accent : (dragging ? theme.accent.opacity(0.75) : Color.primary.opacity(handleHovered ? 0.42 : 0.22)))
                        .frame(width: dragging ? min(70, 38 + dragOffset * 0.25) : (handleHovered ? 48 : 38), height: dragging ? 5 : 4)
                        .scaleEffect(pastCloseThreshold ? 1.12 : 1)
                        .animation(motion ? GuardTokens.tactile : nil, value: pastCloseThreshold)
                        .animation(motion ? GuardTokens.tap : nil, value: handleHovered)
                        .frame(width: 90, height: 20)
                        .contentShape(Rectangle())
                        .onHover { handleHovered = $0 }
                        .onTapGesture { onClose() }
                        .overlay(alignment: .bottom) {
                            if pastCloseThreshold {
                                Text("松手关闭")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(theme.accent)
                                    .offset(y: 11)
                                    .transition(.opacity.combined(with: .offset(y: -3)))
                            }
                        }
                        .animation(motion ? GuardTokens.snappy : nil, value: pastCloseThreshold)
                        .help("拖下或点按关闭")
                        .padding(.top, 1)
                        .padding(.bottom, 3)

                    HStack(spacing: 7) {
                        if let onBack {
                            Button(action: {
                                onBack()
                            }) {
                                HStack(spacing: 3) {
                                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .bold))
                                    Text("返回")
                                }
                            }
                            .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                            .keyboardShortcut(.cancelAction)
                        }
                        // Sub-pages slide in from the right, returning ones from the left.
                        Text(title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                            .id(title)
                            .transition(.asymmetric(
                                insertion: .move(edge: onBack != nil ? .trailing : .leading).combined(with: .opacity),
                                removal: .opacity
                            ))
                        if let badgeText {
                            StatusPill(text: badgeText, tint: badgeTint)
                        }
                        Spacer(minLength: 4)
                        if let trailingActionTitle, let onTrailingAction {
                            Button(trailingActionTitle, action: {
                                onTrailingAction()
                            })
                            .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                            .disabled(trailingActionDisabled)
                        }
                        if useIconClose {
                            Button {
                                onClose()
                            } label: {
                                CloseMark(size: 24)
                            }
                            .buttonStyle(CockpitKeyPressStyle())
                            .keyboardShortcut(escapeOnIconClose ? .cancelAction : nil)
                            .help("关闭")
                        } else if onBack == nil {
                            Button("完成", action: {
                                onClose()
                            })
                            .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                            .keyboardShortcut(.cancelAction)
                        } else {
                            Button("关闭", action: {
                                onClose()
                            })
                            .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 4)
                        .onChanged { value in
                            let raw = value.translation.height
                            let mapped = raw < 0 ? raw * 0.22 : raw
                            dragOffset = mapped
                            dragProgress?.wrappedValue = min(1, max(0, mapped / 300))
                            let past = mapped > closeDistance
                            if past != pastCloseThreshold {
                                pastCloseThreshold = past
                                if past { GuardHaptics.levelChange() }
                            }
                        }
                        .onEnded { value in
                            let predicted = value.predictedEndTranslation.height
                            pastCloseThreshold = false
                            if value.translation.height > closeDistance || predicted > 190 {
                                dragProgress?.wrappedValue = 0
                                onClose()
                            } else {
                                withAnimation(motion ? GuardTokens.snappy : nil) {
                                    dragOffset = 0
                                    dragProgress?.wrappedValue = 0
                                }
                            }
                        }
                )

                HairlineDivider()

                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity)
            .frame(height: min(drawerHeight, GuardTokens.podHeight - 58))
            .background(
                scheme == .dark
                    ? theme.passTop.opacity(0.98)
                    : Color(red: 0.97, green: 0.975, blue: 0.99).opacity(0.98),
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(scheme == .dark ? 0.19 : 0.85), Color.primary.opacity(0.05)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.9
                    )
            )
            .shadow(color: .black.opacity(0.68), radius: 36, y: -8)
            .padding(10)
            .offset(y: dragOffset)
            .animation(motion ? GuardTokens.snappy : nil, value: drawerHeight)
            .transition(
                .asymmetric(
                    insertion: .move(edge: .bottom).combined(with: .scale(scale: 0.96, anchor: .bottom)).combined(with: .opacity),
                    removal: .move(edge: .bottom).combined(with: .opacity)
                )
            )
            .onDisappear { dragProgress?.wrappedValue = 0 }
        }
    }
}

/// Soft top-edge dissolve mask + native Force Touch scroll detents & rubber-band edge bumps for ScrollViews.
extension View {
    func scrollTopFade(_ height: CGFloat = 12) -> some View {
        self
            .scrollTactileFeedback(.vertical)
            .mask(
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: height)
                    Color.black
                }
            )
    }
}

/// Razor-thin 0.5pt hairline separator (Linear / Vercel Geist precision).
struct HairlineDivider: View {
    var vertical: Bool = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let color = scheme == .dark ? Color.white.opacity(0.085) : Color.black.opacity(0.085)
        if vertical {
            Rectangle().fill(color).frame(width: 0.5)
        } else {
            Rectangle().fill(color).frame(height: 0.5)
        }
    }
}

/// Theme-synchronized Flight Deck prominent CTA button with unified luminous hover glow.
struct JewelProminentButtonStyle: ButtonStyle {
    var compact: Bool = false
    var fullWidth: Bool = false
    var accentOverride: Color? = nil
    @Environment(\.isEnabled) private var enabled
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 8.5 : 11, style: .continuous)
        let fillColors: [Color] = {
            guard enabled else { return [Color.primary.opacity(0.08), Color.primary.opacity(0.06)] }
            if let accent = accentOverride {
                return [accent.opacity(hovered ? 1.0 : 0.94), accent.opacity(hovered ? 0.90 : 0.84)]
            }
            return theme.ctaGradient.map { $0.opacity(hovered ? 1.0 : 0.94) }
        }()
        let glowColor = accentOverride ?? theme.accent

        configuration.label
            .font(compact ? .caption.weight(.semibold) : .callout.weight(.semibold))
            .foregroundStyle(enabled ? (accentOverride != nil ? Color.black : theme.ctaText) : Color.white.opacity(0.42))
            .padding(.horizontal, compact ? 11.5 : 15)
            .padding(.vertical, compact ? 6 : 9)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(
                LinearGradient(colors: fillColors, startPoint: .top, endPoint: .bottom),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    Color.white.opacity(enabled ? (hovered ? 0.46 : 0.26) : 0.06),
                    lineWidth: 0.85
                )
            )
            .shadow(
                color: enabled ? glowColor.opacity(hovered ? 0.36 : 0.14) : .clear,
                radius: hovered ? 13 : 6,
                y: 3
            )
            .pressFeedback(configuration.isPressed, enabled: enabled)
            .animation(motion ? GuardTokens.tap : nil, value: hovered)
            .onHover { hovered = $0 }
    }
}

/// Subtle smoked-glass secondary button aligned with JewelProminentButtonStyle.
/// A pause button for secondary places (drawers): the first click turns it into "确认暂停" for three
/// seconds, the second click pauses. Keeps the pause deliberate without leaving the drawer.
struct ConfirmPauseButton: View {
    var title = "暂停"
    let action: () -> Void
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var armed = false
    @GuardViewState private var disarm: Task<Void, Never>? = nil

    var body: some View {
        Button {
            if armed {
                disarm?.cancel()
                armed = false
                GuardHaptics.confirm()
                action()
            } else {
                withAnimation(motion ? GuardTokens.snappy : nil) { armed = true }
                GuardHaptics.tap()
                disarm?.cancel()
                disarm = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(motion ? GuardTokens.snappy : nil) { armed = false }
                }
            }
        } label: {
            Label(armed ? "确认暂停" : title, systemImage: armed ? "pause.fill" : "pause")
                .contentTransition(motion ? .symbolEffect(.replace) : .identity)
        }
        .buttonStyle(GlassSecondaryButtonStyle(compact: true, caution: armed))
        .onDisappear { disarm?.cancel(); armed = false }
        .accessibilityHint(armed ? "再按一次暂停保护" : "按两次暂停保护")
    }
}

/// The main pause control (main window and menu bar): drag the stub to the end of the track. Releasing early springs it back. Progress is reported so the
/// boarding pass can tear along its perforation and the route can retract while you slide.
struct SlideToPause: View {
    var title = "向右滑动暂停保护"
    var height: CGFloat = 37
    var onProgress: ((CGFloat) -> Void)? = nil
    /// The pause request is in flight. A completed slide holds at the end until it finishes; if the control is
    /// still here afterwards, the pause did not happen and the stub returns.
    var pausing = false
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var offset: CGFloat = 0
    @GuardViewState private var hovered = false
    @GuardViewState private var reachedEnd = false
    @GuardViewState private var detentStage = 0
    @GuardViewState private var committed = false
    @GuardViewState private var pausingSeen = false
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { geo in
            let knob = height - 6
            let travel = max(1, geo.size.width - knob - 6)
            let progress = min(1, max(0, offset / travel))
            let shape = RoundedRectangle(cornerRadius: height / 2.6, style: .continuous)
            ZStack(alignment: .leading) {
                shape.fill(Color.white.opacity(hovered ? 0.085 : 0.055))
                // The track fills behind the stub as it travels.
                shape.fill(LinearGradient(colors: [Color.orange.opacity(0.18), Color.orange.opacity(0.62)], startPoint: .leading, endPoint: .trailing))
                    .frame(width: offset > 0 ? knob + 6 + offset : 0)
                label(progress: progress)
                    .frame(maxWidth: .infinity)
                    .padding(.leading, knob * 0.6)
                ZStack {
                    RoundedRectangle(cornerRadius: knob / 2.8, style: .continuous)
                        .fill(Color.white.opacity(reachedEnd ? 0.95 : 0.88))
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                    Image(systemName: reachedEnd || committed ? "pause.fill" : "chevron.right.2")
                        .font(.system(size: height * 0.3, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.72))
                        .contentTransition(motion ? .symbolEffect(.replace) : .identity)
                }
                .frame(width: knob, height: knob)
                .scaleEffect(offset > 0 ? 1.04 : 1)
                .offset(x: 3 + offset)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard enabled, !committed else { return }
                            offset = min(travel, max(0, value.translation.width))
                            let p = offset / travel
                            let stage = p >= 0.995 ? 3 : (p >= 0.65 ? 2 : (p >= 0.30 ? 1 : 0))
                            if stage != detentStage {
                                let ascending = stage > detentStage
                                detentStage = stage
                                if stage == 3 {
                                    GuardHaptics.alignment()
                                    GuardSoundEngine.tick()
                                } else if ascending && (stage == 1 || stage == 2) {
                                    GuardHaptics.levelChange()
                                }
                            }
                            let atEnd = offset >= travel - 0.5
                            if atEnd != reachedEnd {
                                reachedEnd = atEnd
                            }
                            onProgress?(p)
                        }
                        .onEnded { _ in if !committed { finish(travel: travel) } }
                )
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(reachedEnd || committed ? Color.orange.opacity(0.7) : Color.white.opacity(hovered || focused ? 0.22 : 0.13), lineWidth: 0.9))
            .onHover { hovered = $0 }
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(.rightArrow) {
                // Keyboard: each → moves the stub a third of the way; the third press pauses.
                guard !committed else { return .handled }
                offset = min(travel, offset + travel / 3)
                onProgress?(offset / travel)
                if offset >= travel - 0.5 { finish(travel: travel) }
                return .handled
            }
            .onKeyPress(.leftArrow) {
                guard !committed else { return .handled }
                withAnimation(motion ? GuardTokens.snappy : nil) { offset = 0 }
                onProgress?(0)
                return .handled
            }
        }
        .frame(height: height)
        .opacity(enabled || committed ? 1 : 0.5)
        .onChange(of: pausing) { _, inFlight in
            if inFlight { pausingSeen = true } else if committed { release() }
        }
        // Paused: the control gives way to the start button, and the torn pass closes up again.
        .onDisappear { if committed { withAnimation(motion ? GuardTokens.smooth : nil) { onProgress?(0) } } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("暂停保护")
        .accessibilityHint(title)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if enabled { action() } }
    }

    @ViewBuilder
    private func label(progress: CGFloat) -> some View {
        let text = Text(committed ? "正在暂停…" : title).font(.system(size: height > 40 ? 12.5 : 11.5, weight: .semibold))
        ZStack {
            text.foregroundStyle(.white.opacity(0.78))
            // A light sweep shows the direction, only while the pointer is on the control.
            if hovered && motion && offset == 0 {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { tl in
                    let p = (tl.date.timeIntervalSinceReferenceDate * 0.6).truncatingRemainder(dividingBy: 1.0)
                    text.foregroundStyle(.white)
                        .mask(
                            LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 70)
                                .offset(x: -110 + 220 * p)
                        )
                }
            }
        }
        .opacity(committed ? 1 : max(0, 1 - Double(progress) * 1.8))
        .padding(.trailing, committed ? knobInset : 0)
    }

    private var knobInset: CGFloat { height * 0.6 }

    private func finish(travel: CGFloat) {
        guard offset >= travel - 0.5 else { release(); return }
        GuardHaptics.confirm()
        GuardSoundEngine.unlatch()
        committed = true
        pausingSeen = false
        action()
        // A pause refused before it was sent never starts: let go instead of holding forever.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            if committed && !pausingSeen { release() }
        }
    }

    private func release() {
        committed = false
        reachedEnd = false
        detentStage = 0
        withAnimation(motion ? GuardTokens.tactile : nil) { offset = 0 }
        onProgress?(0)
    }
}

struct GlassSecondaryButtonStyle: ButtonStyle {
    var compact: Bool = false
    var fullWidth: Bool = false
    var destructive: Bool = false
    /// Orange, for pausing protection: deliberate but not destructive.
    var caution: Bool = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme
    @GuardViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 8 : 11, style: .continuous)
        let tint: Color? = destructive ? .red : (caution ? .orange : nil)
        configuration.label
            .font(compact ? .caption.weight(.medium) : .callout.weight(.medium))
            .foregroundStyle(
                !enabled ? Color.secondary.opacity(0.45)
                    : (tint.map { $0.opacity(0.92) } ?? (hovered ? Color.primary : Color.primary.opacity(0.86)))
            )
            .padding(.horizontal, compact ? 10 : 14)
            .padding(.vertical, compact ? 5.5 : 9)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(
                (tint.map { $0.opacity(hovered ? 0.15 : 0.09) } ?? Color.primary.opacity(scheme == .dark ? (hovered ? 0.11 : 0.065) : (hovered ? 0.09 : 0.05))),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    tint.map { $0.opacity(0.24) } ?? Color.primary.opacity(hovered ? 0.15 : 0.09),
                    lineWidth: 0.75
                )
            )
            .pressFeedback(configuration.isPressed, enabled: enabled)
            .onHover { hovered = $0 }
    }
}

/// Architectural Double-Bezel Monolith Card.
struct MonolithCard<Content: View>: View {
    var beamActive: Bool = false
    var tint: Color = .teal
    let content: Content
    @Environment(\.colorScheme) private var scheme

    init(beamActive: Bool = false, tint: Color = .teal, @ViewBuilder content: () -> Content) {
        self.beamActive = beamActive
        self.tint = tint
        self.content = content()
    }

    var body: some View {
        let outerShape = RoundedRectangle(cornerRadius: GuardTokens.cardRadius, style: .continuous)
        let innerShape = RoundedRectangle(cornerRadius: GuardTokens.innerRadius, style: .continuous)
        let innerFill: Color = scheme == .dark
            ? GuardTokens.obsidianInner.opacity(0.88)
            : Color.white.opacity(0.90)

        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(innerFill, in: innerShape)
            .clipShape(innerShape)
            .overlay(
                innerShape.strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(scheme == .dark ? 0.095 : 0.80),
                            beamActive ? tint.opacity(0.16) : Color.primary.opacity(0.03),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
            )
            .padding(3)
            .background(
                scheme == .dark ? Color.white.opacity(0.032) : Color.black.opacity(0.024),
                in: outerShape
            )
            .overlay {
                    outerShape.strokeBorder(
                        LinearGradient(
                            colors: [
                                beamActive ? tint.opacity(0.36) : Color.white.opacity(scheme == .dark ? 0.12 : 0.85),
                                Color.primary.opacity(0.04),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.85
                    )
                    .allowsHitTesting(false)
            }
            .shadow(
                color: beamActive ? tint.opacity(0.12) : .black.opacity(scheme == .dark ? 0.22 : 0.06),
                radius: beamActive ? 16 : 9,
                y: 4
            )
    }
}

/// Interactive chamber cell inside a MonolithCard with Aceternity pointer-tracking Spotlight.
struct SpotlightCell<Content: View>: View {
    var tint: Color = .teal
    var active: Bool = false
    let content: Content
    @Environment(\.colorScheme) private var scheme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var pointer: CGPoint? = nil

    init(tint: Color = .teal, active: Bool = false, @ViewBuilder content: () -> Content) {
        self.tint = tint
        self.active = active
        self.content = content()
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                GeometryReader { geo in
                    let w = max(geo.size.width, 1)
                    let h = max(geo.size.height, 1)
                    ZStack {
                        if active {
                            LinearGradient(
                                colors: [tint.opacity(scheme == .dark ? 0.08 : 0.05), .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        }
                        if motion, let pt = pointer {
                            RadialGradient(
                                colors: [
                                    tint.opacity(scheme == .dark ? 0.14 : 0.09),
                                    tint.opacity(scheme == .dark ? 0.04 : 0.02),
                                    .clear,
                                ],
                                center: UnitPoint(x: pt.x / w, y: pt.y / h),
                                startRadius: 4,
                                endRadius: max(w, h) * 0.8
                            )
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc): pointer = loc
                case .ended: withAnimation(GuardTokens.tap) { pointer = nil }
                }
            }
    }
}

/// Padded Cult UI Double-Bezel Card.
struct GuardCard<Content: View>: View {
    var padding: CGFloat = 14
    var accent: Color? = nil
    var interactive: Bool = false
    let content: Content
    @Environment(\.colorScheme) private var scheme
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme
    @GuardViewState private var pointer: CGPoint? = nil

    init(padding: CGFloat = 14, accent: Color? = nil, interactive: Bool = false, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.accent = accent
        self.interactive = interactive
        self.content = content()
    }

    var body: some View {
        let outerShape = RoundedRectangle(cornerRadius: GuardTokens.cardRadius, style: .continuous)
        let innerShape = RoundedRectangle(cornerRadius: GuardTokens.innerRadius, style: .continuous)
        let isHovered = interactive && pointer != nil
        let glowTint = accent ?? (scheme == .dark ? theme.accent : Color.primary)

        let outerFill: Color = scheme == .dark
            ? Color.white.opacity(isHovered ? 0.05 : 0.03)
            : Color.black.opacity(isHovered ? 0.035 : 0.022)
        let innerFill: Color = scheme == .dark
            ? GuardTokens.obsidianInner.opacity(isHovered ? 0.92 : 0.84)
            : Color.white.opacity(isHovered ? 0.92 : 0.84)

        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                GeometryReader { geo in
                    let w = max(geo.size.width, 1)
                    let h = max(geo.size.height, 1)
                    ZStack {
                        innerShape.fill(innerFill)
                        if let accent {
                            innerShape.fill(
                                LinearGradient(
                                    colors: [accent.opacity(0.10), accent.opacity(0.02), .clear],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        }
                        if interactive, motion, let pt = pointer {
                            innerShape.fill(
                                RadialGradient(
                                    colors: [glowTint.opacity(scheme == .dark ? 0.16 : 0.09), .clear],
                                    center: UnitPoint(x: pt.x / w, y: pt.y / h),
                                    startRadius: 4,
                                    endRadius: max(w, h) * 0.7
                                )
                            )
                        }
                    }
                    .overlay(
                        innerShape.strokeBorder(
                            LinearGradient(
                                colors: [
                                    accent != nil ? accent!.opacity(0.28) : Color.primary.opacity(scheme == .dark ? 0.10 : 0.08),
                                    Color.primary.opacity(0.03),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                    )
                }
            }
            .padding(3)
            .background(outerFill, in: outerShape)
            .clipShape(outerShape)
            .overlay(
                outerShape.strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(scheme == .dark ? (isHovered ? 0.15 : 0.10) : 0.85), Color.primary.opacity(0.03)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
            )
            .onContinuousHover { phase in
                guard interactive else { return }
                switch phase {
                case .active(let location): pointer = location
                case .ended: withAnimation(GuardTokens.tap) { pointer = nil }
                }
            }
    }
}

/// Padded Magic UI BorderBeam card (used in Menu Bar popover).
struct BorderBeamCard<Content: View>: View {
    let active: Bool
    let tint: Color
    var padding: CGFloat = 14
    let content: Content

    init(active: Bool, tint: Color, padding: CGFloat = 14, @ViewBuilder content: () -> Content) {
        self.active = active
        self.tint = tint
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        MonolithCard(beamActive: active, tint: tint) {
            content.padding(padding)
        }
    }
}

/// Generic multi-option liquid glass segmented pill (ZERO system blue).
struct FluidChoicePill<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    var badgeIndex: Int? = nil
    @Namespace private var choiceNS
    @Environment(\.guardMotion) private var motion
    @Environment(\.colorScheme) private var scheme
    /// Shown at once on tap while a backend-stored value is being saved; cleared when the stored value
    /// arrives, or after a few seconds so a rejected change visibly glides back.
    @GuardViewState private var pending: Value? = nil
    @GuardViewState private var pressed: Value? = nil

    var body: some View {
        let hPad: CGFloat = options.count >= 4 ? 9.5 : 12
        let shown = pending ?? selection
        return HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { idx, option in
                let isSelected = shown == option.value
                Button {
                    guard option.value != shown else { return }
                    GuardHaptics.levelChange()
                    GuardSoundEngine.tick()
                    withAnimation(motion ? GuardTokens.snappy : nil) { pending = option.value }
                    selection = option.value
                    let requested = option.value
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        if pending == requested { withAnimation(motion ? GuardTokens.snappy : nil) { pending = nil } }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(option.title)
                            .font(.caption.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        if badgeIndex == idx {
                            Circle().fill(Color.orange.opacity(0.9)).frame(width: 5, height: 5)
                        }
                    }
                    .padding(.horizontal, hPad)
                    .padding(.vertical, 5)
                    .contentShape(Capsule())
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(scheme == .dark ? Color.white.opacity(0.15) : Color.white)
                                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75))
                                .shadow(color: .black.opacity(scheme == .dark ? 0.25 : 0.08), radius: 2, y: 1)
                                .matchedGeometryEffect(id: "activeFluidChoice", in: choiceNS)
                                .scaleEffect(pressed == option.value ? 0.94 : 1, anchor: .center)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .simultaneousGesture(DragGesture(minimumDistance: 0)
                    .onChanged { _ in if pressed != option.value { withAnimation(GuardTokens.tactile) { pressed = option.value } } }
                    .onEnded { _ in withAnimation(GuardTokens.tactile) { pressed = nil } })
            }
        }
        // Any change of the stored value glides too, including ones that arrive from the backend.
        .animation(motion ? GuardTokens.snappy : nil, value: shown)
        .onChange(of: selection) { _, _ in withAnimation(motion ? GuardTokens.snappy : nil) { pending = nil } }
        .padding(3)
        .fixedSize(horizontal: true, vertical: false)
        .background(Color.primary.opacity(scheme == .dark ? 0.08 : 0.06), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75))
    }
}

/// Theme-synchronized circular check indicator.
struct TealCheckCircle: View {
    let checked: Bool
    var disabled: Bool = false
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme

    var body: some View {
        ZStack {
            Circle()
                .fill(checked ? theme.accent : Color.clear)
                .frame(width: 18, height: 18)
            Circle()
                .strokeBorder(
                    checked ? theme.accent.opacity(0.65) : Color.primary.opacity(disabled ? 0.12 : 0.24),
                    lineWidth: 1.25
                )
                .frame(width: 18, height: 18)
            if checked {
                Image(systemName: "checkmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color(red: 0.04, green: 0.05, blue: 0.07))
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
        }
        .opacity(disabled ? 0.45 : 1)
        .animation(motion ? GuardTokens.tactile : nil, value: checked)
    }
}

/// Theme-synchronized tactile toggle switch.
struct TealToggleSwitch: View {
    @Binding var isOn: Bool
    var disabled: Bool = false
    @Environment(\.guardMotion) private var motion
    @Environment(\.flightDeckTheme) private var theme
    /// While pressed the knob stretches toward where it will go, like a real switch.
    @GuardViewState private var pressing = false

    var body: some View {
        Button {
            guard !disabled else { return }
            let next = !isOn
            withAnimation(motion ? GuardTokens.snappy : nil) { isOn = next }
            GuardHaptics.levelChange()
            GuardSoundEngine.toggle(on: next)
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(
                        isOn
                            ? LinearGradient(colors: [theme.accent, theme.accent.opacity(0.72)], startPoint: .top, endPoint: .bottom)
                            : LinearGradient(colors: [Color.primary.opacity(0.14), Color.primary.opacity(0.12)], startPoint: .top, endPoint: .bottom)
                    )
                    .frame(width: 36, height: 21)
                    .overlay(
                        Capsule().strokeBorder(
                            isOn ? Color.white.opacity(0.24) : Color.primary.opacity(0.10),
                            lineWidth: 0.75
                        )
                    )
                Capsule()
                    .fill(Color.white)
                    .frame(width: pressing && motion ? 22 : 17, height: 17)
                    .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                    .padding(2)
            }
            .animation(motion ? GuardTokens.tactile : nil, value: pressing)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in if !pressing && !disabled { pressing = true } }
            .onEnded { _ in pressing = false })
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }
}

/// Floating Dynamic Island / Sonner + NotchNook liquid-spring toast capsule.
struct DynamicIslandPill: View {
    let message: String
    let isAlert: Bool
    var onDismiss: (() -> Void)? = nil
    var onHover: ((Bool) -> Void)? = nil
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var appeared = false
    @GuardViewState private var dragY: CGFloat = 0

    var body: some View {
        let tint = isAlert ? Color.orange : theme.accent
        HStack(spacing: 8) {
            if isAlert {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .symbolEffect(.pulse, isActive: motion)
            } else {
                ZStack {
                    Circle()
                        .fill(tint.opacity(0.18))
                        .frame(width: 17, height: 17)
                    AnimatedCheckGlyph(drawn: appeared, lineWidth: 1.8)
                        .stroke(tint, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                        .frame(width: 8.5, height: 8.5)
                }
            }
            Text(message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.68))
                        .frame(width: 17, height: 17)
                        .background(Color.white.opacity(0.10), in: Circle())
                }
                .buttonStyle(.plain)
                .help("关闭提示")
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .background {
            Capsule()
                .fill(theme.passTop.opacity(0.96))
                .overlay(
                    LinearGradient(
                        colors: [Color.white.opacity(0.10), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .clipShape(Capsule())
                )
        }
        .overlay(
            Capsule().strokeBorder(tint.opacity(appeared ? 0.44 : 0.80), lineWidth: 1.0)
        )
        .shadow(color: tint.opacity(0.16), radius: 12, y: 2)
        .shadow(color: .black.opacity(0.58), radius: 16, y: 8)
        .scaleEffect(appeared ? 1.0 : 0.93)
        .offset(y: min(8, dragY))
        .opacity(appeared ? max(0.35, 1.0 - Double(max(0, -dragY)) / 48.0) : 0)
        .gesture(
            DragGesture(minimumDistance: 6)
                .onChanged { v in
                    if v.translation.height < 0 { dragY = v.translation.height * 0.7 }
                }
                .onEnded { v in
                    // Distance or a quick upward flick dismisses (velocity, not only a fixed threshold).
                    if v.translation.height < -18 || v.predictedEndTranslation.height < -60, let onDismiss {
                        onDismiss()
                    } else {
                        withAnimation(motion ? GuardTokens.snappy : nil) { dragY = 0 }
                    }
                }
        )
        .onAppear {
            if motion {
                withAnimation(GuardTokens.snappy) { appeared = true }
            } else {
                appeared = true
            }
        }
        .onHover { onHover?($0) }
        .padding(.horizontal, 18)
    }
}

/// Compact semantic capsule pill.
struct StatusPill: View {
    let text: String
    var symbol: String? = nil
    var tint: Color = .secondary
    var minWidth: CGFloat? = nil
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var shown = false

    var body: some View {
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(text)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .rollingNumber(text, motion: motion)
        }
        // Badges pop in instead of appearing flat.
        .scaleEffect(shown || !motion ? 1 : 0.8)
        .opacity(shown || !motion ? 1 : 0)
        .onAppear { withAnimation(motion ? GuardTokens.tactile : nil) { shown = true } }
        .foregroundStyle(tint == .secondary ? Color.secondary : tint)
        .frame(minWidth: minWidth)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(tint.opacity(tint == .secondary ? 0.10 : 0.13), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(tint == .secondary ? 0.12 : 0.24), lineWidth: 0.75))
    }
}

/// Mini shield badge used in Review sheets and About card.
struct AnimatedShieldBadge: View {
    let symbol: String
    let tint: Color
    let phase: String
    var size: CGFloat = 42
    @Environment(\.guardMotion) private var motion

    var body: some View {
        let radius = size * 0.28
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(LinearGradient(colors: [tint.opacity(0.22), tint.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: size, height: size)
                .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(tint.opacity(0.32), lineWidth: 1))
            Image(systemName: symbol)
                .font(.system(size: size * 0.46, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
                .contentTransition(motion ? .symbolEffect(.replace) : .identity)
        }
        .accessibilityHidden(true)
    }
}

/// One-click copyable monospaced IP badge (supports oversized editorial hero style).
struct CopyableIPBadge: View {
    let ip: String?
    var compact: Bool = false
    var editorialHero: Bool = false
    var onCopy: () -> Void
    @Environment(\.flightDeckTheme) private var theme
    @GuardViewState private var copied = false
    @GuardViewState private var hovered = false

    var body: some View {
        let iconColor: Color = (copied || hovered) ? theme.accent : Color.secondary.opacity(0.65)
        let bgFill: Color = editorialHero
            ? (copied ? theme.accent.opacity(0.14) : (hovered ? Color.primary.opacity(0.06) : Color.clear))
            : (copied ? theme.accent.opacity(0.15) : Color.primary.opacity(hovered ? 0.09 : 0.04))
        let strokeCol: Color = editorialHero
            ? (copied ? theme.accent.opacity(0.36) : Color.clear)
            : (copied ? theme.accent.opacity(0.38) : Color.primary.opacity(hovered ? 0.14 : 0.08))
        let radius: CGFloat = editorialHero ? 12 : 9

        Button {
            guard let ip, !ip.isEmpty else { return }
            onCopy()
            withAnimation(GuardTokens.snappy) { copied = true }
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                withAnimation(GuardTokens.snappy) { copied = false }
            }
        } label: {
            HStack(spacing: editorialHero ? 9 : 7) {
                Text(ip ?? "未确认")
                    .font(
                        editorialHero
                            ? .system(size: 31, weight: .semibold, design: .monospaced)
                            : (compact ? .caption.monospaced().weight(.semibold) : .system(size: 20, weight: .semibold, design: .monospaced))
                    )
                    .tracking(editorialHero ? -0.8 : 0)
                    .foregroundStyle(ip != nil ? .primary : .secondary)
                if ip != nil {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: editorialHero ? 13 : (compact ? 10 : 11), weight: .semibold))
                        .foregroundStyle(iconColor)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .padding(.horizontal, editorialHero ? 12 : (compact ? 8 : 10))
            .padding(.vertical, editorialHero ? 5 : (compact ? 4 : 5))
            .background(bgFill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(strokeCol, lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .disabled(ip == nil)
        .help(ip != nil ? "点击复制固定出口 IP" : "尚未确认出口")
        .onHover { hovered = $0 }
    }
}

/// Magic UI Horizontal Animated Beam for compact Menu Bar popover route strip.
struct CompactFlowConnector: View {
    let active: Bool
    let tint: Color

    var body: some View {
        if active {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                let progress = CGFloat((ctx.date.timeIntervalSinceReferenceDate * 0.70).truncatingRemainder(dividingBy: 1.0))
                GeometryReader { geo in
                    let w = max(geo.size.width, 20)
                    let beamW: CGFloat = 14
                    ZStack(alignment: .leading) {
                        Capsule().fill(tint.opacity(0.18)).frame(height: 1.8)
                        Capsule()
                            .fill(LinearGradient(colors: [.clear, tint.opacity(0.85), .white.opacity(0.9)], startPoint: .leading, endPoint: .trailing))
                            .frame(width: beamW, height: 2.2)
                            .shadow(color: tint.opacity(0.85), radius: 3)
                            .offset(x: (w - beamW) * progress)
                    }
                    .frame(maxHeight: .infinity)
                }
            }
            .frame(width: 30, height: 10)
        } else {
            HStack(spacing: 0) {
                Capsule().fill(Color.primary.opacity(0.16)).frame(width: 12, height: 1.5)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
            }
        }
    }
}

/// Magic UI Vertical Animated Beam connecting Hop 1 → Hop 2 inside the Route Drawer.
struct VerticalAnimatedBeam: View {
    let active: Bool
    let tint: Color

    var body: some View {
        ZStack {
            Capsule()
                .fill(active ? tint.opacity(0.22) : Color.primary.opacity(0.12))
                .frame(width: 2, height: 22)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(active ? tint : .secondary)
                .padding(4)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75))
        }
        .frame(maxWidth: .infinity)
        .frame(height: 22)
    }
}

/// Whisper-quiet top chrome capsule pill button (for Health 24/24, Activity, Settings).
struct SanctuaryTopPill: View {
    var symbol: String? = nil
    var text: String? = nil
    var dotColor: Color? = nil
    var helpText: String = ""
    var disabled: Bool = false
    let action: () -> Void
    @GuardViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 5.5, height: 5.5)
                        .shadow(color: dotColor.opacity(0.75), radius: 3)
                }
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(disabled ? .tertiary : (hovered ? .primary : .secondary))
                }
                if let text {
                    Text(text)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(hovered ? .primary : .secondary)
                }
            }
            .padding(.horizontal, text != nil ? 9.5 : 0)
            .frame(minWidth: 28, minHeight: 28)
            .background(Color.primary.opacity(hovered && !disabled ? 0.12 : 0.055), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(hovered && !disabled ? 0.16 : 0.09), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(helpText)
        .onHover { hovered = $0 }
    }
}

struct AppGlyph: View {
    let path: String
    var size: CGFloat = 32
    var isCLI: Bool = false
    var name: String? = nil

    private var cliStyle: (code: String, top: Color, bottom: Color, text: Color) {
        let base = (name ?? URL(fileURLWithPath: path).lastPathComponent).lowercased()
        if base.contains("claude") {
            return ("CL", Color(red: 0.66, green: 0.30, blue: 0.16), Color(red: 0.34, green: 0.13, blue: 0.06), Color(red: 1.0, green: 0.86, blue: 0.78))
        }
        if base.contains("codex") {
            return ("CX", Color(red: 0.10, green: 0.50, blue: 0.43), Color(red: 0.04, green: 0.23, blue: 0.20), Color(red: 0.75, green: 0.98, blue: 0.93))
        }
        if base.contains("gemini") {
            return ("GM", Color(red: 0.18, green: 0.38, blue: 0.78), Color(red: 0.08, green: 0.18, blue: 0.42), Color(red: 0.84, green: 0.92, blue: 1.0))
        }
        if base.contains("cursor") {
            return ("CR", Color(red: 0.22, green: 0.24, blue: 0.30), Color(red: 0.10, green: 0.11, blue: 0.15), .white.opacity(0.92))
        }
        let cleaned = base.filter { $0.isLetter || $0.isNumber }
        let code = String(cleaned.prefix(2)).uppercased()
        return (code.isEmpty ? "SH" : code, Color(red: 0.19, green: 0.23, blue: 0.32), Color(red: 0.09, green: 0.11, blue: 0.17), Color(white: 0.92))
    }

    var body: some View {
        if isCLI {
            let st = cliStyle
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .fill(LinearGradient(colors: [st.top, st.bottom], startPoint: .topLeading, endPoint: .bottomTrailing))
                Text(st.code)
                    .font(.system(size: size * 0.38, weight: .bold, design: .monospaced))
                    .foregroundStyle(st.text)
            }
            .frame(width: size, height: size)
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
            )
            .accessibilityHidden(true)
        } else {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                .resizable()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

struct NoticeRow: View {
    var message: String
    var symbol = "exclamationmark.triangle.fill"
    var body: some View {
        Label(message, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Flight Deck v3 Custom Aviation Vector Glyphs & Geometry

/// Authentic 3D-perspective Solari mechanical split-flap IATA code (per-character 38ms stagger flip!).
struct SolariFlapCode: View {
    /// Up to three letters before the target in flap order (A–Z then "-"), ending with the target itself.
    static func flapSequence(from: Character, to: Character) -> [Character] {
        let order = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ-")
        guard from != to, let target = order.firstIndex(of: to) else { return [to] }
        let start = order.firstIndex(of: from).map { $0 + 1 } ?? 0
        let distance = (target - start + order.count) % order.count
        let steps = min(3, distance)
        return (0..<steps).map { order[(target - steps + $0 + order.count) % order.count] } + [to]
    }

    let code: String
    var fontSize: CGFloat = 28
    var weight: Font.Weight = .bold
    /// Changing this re-flips the current characters (e.g. to confirm a copy).
    var replay: Int = 0
    /// Flip every character at once (used when hiding an address, so no digit lingers on screen).
    var parallel: Bool = false
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var displayed: [Character] = []
    @GuardViewState private var flipAngles: [Double] = [0, 0, 0]
    @GuardViewState private var flipTask: Task<Void, Never>? = nil

    var body: some View {
        let chars = displayed.isEmpty ? Array(code) : displayed
        HStack(spacing: 0.5) {
            ForEach(Array(chars.enumerated()), id: \.offset) { idx, ch in
                let angle = idx < flipAngles.count ? flipAngles[idx] : 0
                Text(String(ch))
                    .font(.system(size: fontSize, weight: weight, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.96))
                    .rotation3DEffect(.degrees(angle), axis: (x: 1, y: 0, z: 0), anchor: .center, perspective: 0.45)
                    .opacity(abs(angle) > 65 ? 0.18 : 1.0)
            }
        }
        .onAppear {
            displayed = Array(code)
            flipAngles = Array(repeating: 0, count: max(3, code.count))
        }
        .onChange(of: code) { _, newVal in flip(to: newVal) }
        .onChange(of: replay) { _, _ in flip(to: code) }
        .onDisappear { flipTask?.cancel() }
    }

    private func flip(to newVal: String) {
            // One flip sequence at a time: a newer code cancels the running one, so the last code always wins.
            flipTask?.cancel()
            let nextChars = Array(newVal)
            guard motion else { displayed = nextChars; flipAngles = Array(repeating: 0, count: max(3, nextChars.count)); return }
            flipAngles = Array(repeating: 0, count: max(3, nextChars.count))
            if displayed.count != nextChars.count { displayed = Array(repeating: " ", count: nextChars.count) }
            let previous = displayed
            if parallel {
                flipTask = Task { @MainActor in
                    withAnimation(.easeIn(duration: 0.07)) { flipAngles = Array(repeating: -78, count: flipAngles.count) }
                    try? await Task.sleep(nanoseconds: 70_000_000)
                    if Task.isCancelled { return }
                    displayed = nextChars
                    flipAngles = Array(repeating: 74, count: flipAngles.count)
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.72)) { flipAngles = Array(repeating: 0, count: flipAngles.count) }
                }
                return
            }
            flipTask = Task { @MainActor in
                for i in nextChars.indices {
                    // Like a real flap board, run through the letters just before the target, then settle on it.
                    let sequence = Self.flapSequence(from: i < previous.count ? previous[i] : " ", to: nextChars[i])
                    for (step, ch) in sequence.enumerated() {
                        if Task.isCancelled { return }
                        let last = step == sequence.count - 1
                        withAnimation(.easeIn(duration: last ? 0.09 : 0.045)) { flipAngles[i] = -78 }
                        try? await Task.sleep(nanoseconds: last ? 85_000_000 : 45_000_000)
                        if Task.isCancelled { return }
                        displayed[i] = ch
                        flipAngles[i] = 74
                        withAnimation(last ? .spring(response: 0.24, dampingFraction: 0.72) : .easeOut(duration: 0.04)) { flipAngles[i] = 0 }
                        if !last { try? await Task.sleep(nanoseconds: 40_000_000) }
                    }
                }
            }
    }
}

/// Interactive 24-bar pulse chart with Rauno Dock Gaussian hover magnification, staggered spring entrance & live scrub tooltip.
struct InteractivePulseBarItem: Identifiable {
    let id: Int
    let title: String
    let timeText: String
    let isFailure: Bool
    let isPass: Bool
    let isEmpty: Bool
    var eventIndex: Int? = nil
}

struct InteractivePulseChart: View {
    let items: [InteractivePulseBarItem]
    let totalCount: Int
    var onSelectEvent: ((Int) -> Void)? = nil

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hoveredIndex: Int? = nil
    @GuardViewState private var appeared = false

    private var hoveredItem: InteractivePulseBarItem? {
        guard let idx = hoveredIndex, idx >= 0, idx < items.count else { return nil }
        let item = items[idx]
        return item.isEmpty ? nil : item
    }

    @ViewBuilder
    private func barView(_ item: InteractivePulseBarItem) -> some View {
        let baseH: CGFloat = item.isEmpty ? 6 : (item.isFailure ? 26 : (item.isPass ? 21 : 14))
        let dist: Double = hoveredIndex.map { Double(abs($0 - item.id)) } ?? 99.0
        let gauss: CGFloat = (!item.isEmpty && dist <= 2.1) ? CGFloat(exp(-(dist * dist) / 1.8)) : 0
        let barH: CGFloat = appeared ? (baseH + gauss * 9.0) : 3.0
        let col: Color = barColor(for: item, gauss: Double(gauss))
        let anim: Animation? = motion
            ? (hoveredIndex != nil
                ? GuardTokens.tactile
                : GuardTokens.smooth.delay(Double(item.id) * 0.012))
            : nil

        RoundedRectangle(cornerRadius: 2.2, style: .continuous)
            .fill(col)
            .frame(maxWidth: .infinity)
            .frame(height: barH)
            .shadow(color: gauss > 0.7 ? col.opacity(0.55) : .clear, radius: 5, y: -1)
            .animation(anim, value: barH)
            .contentShape(Rectangle().inset(by: -4))
            .onHover { inside in
                if inside {
                    if !item.isEmpty && hoveredIndex != item.id {
                        GuardHaptics.scrubDetent()
                    }
                    hoveredIndex = item.id
                } else if hoveredIndex == item.id {
                    hoveredIndex = nil
                }
            }
            .onTapGesture {
                if let evIdx = item.eventIndex {
                    GuardHaptics.confirm()
                    GuardSoundEngine.tick()
                    onSelectEvent?(evIdx)
                }
            }
    }

    private func barColor(for item: InteractivePulseBarItem, gauss: Double) -> Color {
        if item.isEmpty { return Color.primary.opacity(0.08) }
        if item.isFailure { return Color.orange.opacity(0.75 + 0.25 * gauss) }
        if item.isPass { return theme.accent.opacity(0.66 + 0.34 * gauss) }
        return Color.white.opacity(0.28 + 0.45 * gauss)
    }

    var body: some View {
        GuardCard(padding: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    if let hovered = hoveredItem {
                        let dotCol: Color = hovered.isFailure ? Color.orange : (hovered.isPass ? theme.accent : Color.white.opacity(0.55))
                        Circle()
                            .fill(dotCol)
                            .frame(width: 5.5, height: 5.5)
                        Text(hovered.title)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(hovered.timeText)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("近期状态")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("近 \(totalCount) 条 · 悬停查看")
                            .font(.system(size: 9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                }
                .animation(motion ? GuardTokens.tap : nil, value: hoveredIndex)

                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(items) { item in
                        barView(item)
                    }
                }
                .frame(height: 36, alignment: .bottom)
            }
        }
        .onAppear { appeared = true }
    }
}

/// Reusable Rauno/Emil optical focus stagger reveal for drawer lists & bands.
struct StaggeredRevealModifier: ViewModifier {
    let index: Int
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 8)
            .blur(radius: shown ? 0 : 2.2)
            .onAppear {
                guard motion else { shown = true; return }
                let delay = min(0.28, Double(index) * 0.024)
                withAnimation(GuardTokens.snappy.delay(delay)) {
                    shown = true
                }
            }
    }
}

extension View {
    func staggeredReveal(index: Int) -> some View {
        modifier(StaggeredRevealModifier(index: index))
    }

    /// 120Hz ProMotion optical scroll transition for drawer lists (subtle depth scale + edge fade).
    @ViewBuilder
    func flightScrollTransition(enabled: Bool = true) -> some View {
        if enabled {
            self.scrollTransition(.interactive, axis: .vertical) { content, phase in
                content
                    .scaleEffect(phase.isIdentity ? 1.0 : 0.972)
                    .opacity(phase.isIdentity ? 1.0 : 0.48)
            }
        } else {
            self
        }
    }
}

/// One-shot 0.85s specular activation beam that sweeps cleanly around the Boarding Pass rim upon locking into GUARDED.
struct BoardingPassBorderSweep: View {
    let trigger: Int
    let notchY: CGFloat
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var progress: CGFloat = 0
    @GuardViewState private var visible = false

    var body: some View {
        Group {
            if visible {
                BoardingPassShape(cornerRadius: 20, notchY: notchY, notchRadius: 7.5)
                    .trim(from: max(0, progress - 0.24), to: min(1, progress))
                    .stroke(
                        LinearGradient(
                            colors: [.clear, theme.accent, .white.opacity(0.95)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        style: StrokeStyle(lineWidth: 2.0, lineCap: .round)
                    )
                    .shadow(color: theme.accent.opacity(0.85), radius: 6)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: trigger) { _, _ in
            guard motion else { return }
            progress = 0
            visible = true
            withAnimation(.easeInOut(duration: 0.88)) { progress = 1.24 }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 920_000_000)
                visible = false
            }
        }
    }
}

/// Interactive hover card feedback for Boarding Pass airport blocks.
struct AirportCardButtonStyle: ButtonStyle {
    @GuardViewState private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Color.white.opacity(configuration.isPressed ? 0.08 : (hovered ? 0.05 : 0)),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(hovered ? 0.11 : 0), lineWidth: 0.7)
            )
            .pressFeedback(configuration.isPressed)
            .animation(GuardTokens.tap, value: hovered)
            .onHover { hovered = $0 }
    }
}

/// Precision commercial jet silhouette (replaces raw Unicode text ✈).
struct SweptJetGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * w, y: rect.minY + y * h) }
        var p = Path()
        p.move(to: pt(0.92, 0.50))
        p.addLine(to: pt(0.62, 0.42))
        p.addLine(to: pt(0.42, 0.12))
        p.addLine(to: pt(0.34, 0.14))
        p.addLine(to: pt(0.44, 0.43))
        p.addLine(to: pt(0.24, 0.45))
        p.addLine(to: pt(0.14, 0.34))
        p.addLine(to: pt(0.08, 0.36))
        p.addLine(to: pt(0.14, 0.50))
        p.addLine(to: pt(0.08, 0.64))
        p.addLine(to: pt(0.14, 0.66))
        p.addLine(to: pt(0.24, 0.55))
        p.addLine(to: pt(0.44, 0.57))
        p.addLine(to: pt(0.34, 0.86))
        p.addLine(to: pt(0.42, 0.88))
        p.addLine(to: pt(0.62, 0.58))
        p.closeSubpath()
        return p
    }
}

/// Sleek linear privacy eye icon with animated diagonal slash (always crisp on dark avionics surfaces).
struct PrivacyEyeGlyph: View {
    let hidden: Bool
    @Environment(\.guardMotion) private var motion

    var body: some View {
        ZStack {
            Image(systemName: "eye")
                .font(.system(size: 10.5, weight: .semibold))
                .opacity(hidden ? 0.55 : 0.85)
            Path { p in
                p.move(to: CGPoint(x: 2, y: 12))
                p.addLine(to: CGPoint(x: 13, y: 2))
            }
            .trim(from: 0, to: hidden ? 1 : 0)
            .stroke(Color.white.opacity(0.92), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .frame(width: 15, height: 14)
        }
        .frame(width: 16, height: 14)
        .animation(motion ? GuardTokens.snappy : nil, value: hidden)
    }
}

/// Real First-Class Perforated Boarding Pass silhouette with semicircular ticket notches.
struct BoardingPassShape: InsettableShape {
    var cornerRadius: CGFloat = 20
    var notchY: CGFloat = 86
    var notchRadius: CGFloat = 7.5
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> BoardingPassShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in originalRect: CGRect) -> Path {
        let rect = originalRect.insetBy(dx: insetAmount, dy: insetAmount)
        let r = max(2, cornerRadius - insetAmount)
        let ny = min(max(notchY, rect.minY + r + notchRadius + 6), rect.maxY - r - notchRadius - 6)
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addArc(center: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX, y: ny - notchRadius))
        p.addArc(center: CGPoint(x: rect.maxX, y: ny), radius: notchRadius, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: true)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        p.addArc(center: CGPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        p.addArc(center: CGPoint(x: rect.minX + r, y: rect.maxY - r), radius: r, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: rect.minX, y: ny + notchRadius))
        p.addArc(center: CGPoint(x: rect.minX, y: ny), radius: notchRadius, startAngle: .degrees(90), endAngle: .degrees(270), clockwise: true)
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addArc(center: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        return p
    }
}

/// Perforated tear seam with ultra-subtle micro PDF417 barcode bars.
struct PerforationSeam: View {
    /// 0…1 while the pause control is held: the perforation tears open from the left as the hold progresses.
    var tear: CGFloat = 0
    private let bars: [CGFloat] = [1.5, 1.0, 2.5, 1.0, 1.5, 2.0, 1.0, 1.5, 1.0]
    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { geo in
                let w = geo.size.width, mid = geo.size.height / 2
                let torn = w * min(1, max(0, tear))
                Path { p in
                    p.move(to: CGPoint(x: torn, y: mid))
                    p.addLine(to: CGPoint(x: w, y: mid))
                }
                .stroke(Color.white.opacity(0.13), style: StrokeStyle(lineWidth: 0.9, dash: [4, 4]))
                if torn > 1 {
                    // A ragged split along the holes, widening slightly with the hold.
                    let gap = 1.2 + 1.8 * tear
                    Path { p in
                        var x: CGFloat = 0, up = true
                        p.move(to: CGPoint(x: 0, y: mid - gap))
                        while x < torn { x = min(torn, x + 3); p.addLine(to: CGPoint(x: x, y: mid - gap + (up ? -1.2 : 1.2))); up.toggle() }
                        x = torn; up = true
                        while x > 0 { x = max(0, x - 3); p.addLine(to: CGPoint(x: x, y: mid + gap + (up ? 1.2 : -1.2))); up.toggle() }
                        p.closeSubpath()
                    }
                    .fill(Color.black.opacity(0.55))
                    .overlay(
                        Path { p in
                            var x: CGFloat = 0, up = true
                            p.move(to: CGPoint(x: 0, y: mid - gap))
                            while x < torn { x = min(torn, x + 3); p.addLine(to: CGPoint(x: x, y: mid - gap + (up ? -1.2 : 1.2))); up.toggle() }
                        }
                        .stroke(Color.orange.opacity(0.75), lineWidth: 0.9)
                    )
                }
            }
            .frame(height: 8)

            HStack(spacing: 1.5) {
                ForEach(Array(bars.enumerated()), id: \.offset) { _, w in
                    RoundedRectangle(cornerRadius: 0.5)
                        .fill(Color.white.opacity(0.20))
                        .frame(width: w, height: 6)
                }
            }
        }
        .padding(.horizontal, 16)
    }
}

/// Airbus / Boeing Top Flight Mode Annunciator (FMA) 3-Slot Strip + Matched-Geometry Hover Pill + Mode-Change White-Box Flash.
struct AvionicsFMAStrip: View {
    let modeText: String
    let modeColor: Color
    let isPulsing: Bool
    let isEmergency: Bool
    let ecamText: String
    let ecamAlert: Bool
    let fdrAlert: Bool
    let modeFlashTrigger: Int
    let onModeTap: () -> Void
    let onEcamTap: () -> Void
    let onFdrTap: () -> Void
    let onSettingsTap: () -> Void

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @Namespace private var fmaNS
    @GuardViewState private var hoveredSlot: Int? = nil
    @GuardViewState private var flashing = false
    @GuardViewState private var ledDim = false

    var body: some View {
        HStack(spacing: 5) {
            HStack(spacing: 0) {
                fmaButton(index: 0, action: onModeTap, help: "点击启用保护或立即复检") {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(modeColor)
                            .frame(width: 6, height: 6)
                            .scaleEffect(isPulsing && ledDim && motion ? 0.84 : 1.0)
                            .opacity(isPulsing && ledDim && motion ? 0.55 : 1.0)
                            .shadow(color: modeColor.opacity(0.85), radius: 4)
                            .onAppear {
                                guard motion else { return }
                                withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
                                    ledDim = true
                                }
                            }
                        Text(modeText)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isEmergency ? Color(red: 1.0, green: 0.74, blue: 0.76) : .white.opacity(0.94))
                            .contentTransition(motion ? .interpolate : .identity)
                    }
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                            .fill(flashing ? Color.white.opacity(0.18) : (isEmergency ? theme.danger.opacity(0.16) : modeColor.opacity(0.08)))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                            .strokeBorder(
                                flashing ? Color.white.opacity(0.95) : (isEmergency ? theme.danger.opacity(0.65) : modeColor.opacity(0.34)),
                                lineWidth: flashing ? 1.2 : 0.8
                            )
                    )
                }

                Rectangle().fill(Color.white.opacity(0.10)).frame(width: 1, height: 12)

                fmaButton(index: 1, action: onEcamTap, help: "查看防护健康自检") {
                    Text(ecamText)
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .rollingNumber(ecamText, motion: motion)
                        .foregroundStyle(ecamAlert ? theme.danger : .white.opacity(hoveredSlot == 1 ? 0.96 : 0.68))
                        .padding(.horizontal, 8.5)
                        .padding(.vertical, 5)
                }

                Rectangle().fill(Color.white.opacity(0.10)).frame(width: 1, height: 12)

                fmaButton(index: 2, action: onFdrTap, help: "查看活动与故障记录") {
                    HStack(spacing: 4) {
                        if fdrAlert {
                            Circle().fill(Color.orange).frame(width: 4.5, height: 4.5)
                        }
                        Text("记录")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(hoveredSlot == 2 ? 0.96 : 0.68))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                }
            }
            .padding(2)
            .background(Color(red: 0.035, green: 0.045, blue: 0.072).opacity(0.76), in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9.5, style: .continuous).strokeBorder(Color.white.opacity(0.13), lineWidth: 0.8))
            .shadow(color: .black.opacity(0.45), radius: 10, y: 4)

            Button {
                onSettingsTap()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(hoveredSlot == 3 ? 0.96 : 0.64))
                    .frame(width: 26, height: 26)
                    .background(Color(red: 0.035, green: 0.045, blue: 0.072).opacity(0.76), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8.5, style: .continuous).strokeBorder(Color.white.opacity(hoveredSlot == 3 ? 0.24 : 0.13), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .onHover { hoveredSlot = $0 ? 3 : (hoveredSlot == 3 ? nil : hoveredSlot) }
            .help("偏好设置 (⌘,)")
        }
        .onChange(of: modeFlashTrigger) { _, _ in
            guard motion else { return }
            withAnimation(GuardTokens.tap) { flashing = true }
            Task {
                try? await Task.sleep(nanoseconds: 580_000_000)
                withAnimation(GuardTokens.smooth) { flashing = false }
            }
        }
    }

    private func fmaButton<L: View>(index: Int, action: @escaping () -> Void, help: String, @ViewBuilder label: () -> L) -> some View {
        Button {
            GuardHaptics.tap()
            GuardSoundEngine.tick()
            action()
        } label: {
            label()
                .background {
                    if hoveredSlot == index {
                        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                            .fill(Color.white.opacity(0.11))
                            .matchedGeometryEffect(id: "fmaHover", in: fmaNS)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(motion ? GuardTokens.tactile : nil) {
                hoveredSlot = inside ? index : (hoveredSlot == index ? nil : hoveredSlot)
            }
        }
        .help(help)
    }
}

// MARK: - 60fps 3D Orbital Globe & Mapbox Dark Vector Atlas (Live Instrument Canvas)

/// Zero-overhead physics camera state for 60fps Canvas rendering (avoids SwiftUI tree re-diffs every frame).
@MainActor
final class GlobeCameraState {
    var camLon: Double = 174
    var camLat: Double = 26
    var velLon: Double = 0
    var velLat: Double = 0
    var isDragging: Bool = false
    var lastDragEnd: TimeInterval = 0
    var lastStep: TimeInterval = 0
    var lastDragLocation: CGPoint = .zero
    var hoverPoint: CGPoint? = nil
    var l1: Double = 0
    var l2: Double = 0
    var pingStart: TimeInterval = -10
    /// Start of the plane's current flight along the route.
    var flightStart: TimeInterval = -100
    var alarmStart: TimeInterval = -10
    var reticleTarget: String? = nil
    var reticleOpen: Double = 0
    var lastPhase: String = ""
    var takeoffStart: TimeInterval = -10
    /// A pin the user tapped: the camera flies to it for a few seconds and a ring opens around it.
    var focus: (lon: Double, lat: Double)? = nil
    var focusID: String? = nil
    var focusStart: TimeInterval = -10
    var lastMacPt: CGPoint = .zero
    var lastHop1Pt: CGPoint = .zero
    var lastHop2Pt: CGPoint = .zero
    var lastCompassBucket: Int? = nil
    var lastHoverBeacon: String? = nil
}

/// The plane's cruise flight as Core Animation. The route is handed over once per flight and the system
/// animates the plane, its heading, the wake and the layover ring between frames by itself, so a flight costs
/// the app almost nothing (driving it from a SwiftUI frame loop cost about 10 % CPU while in the air).
struct FlightAnimationLayer: NSViewRepresentable {
    struct Plan: Equatable {
        /// Reference-date seconds when the flight took off.
        var start: TimeInterval
        var duration: Double
        var wakeFade: Double
        /// Positions at equal steps of flight time (the easing is already in them).
        var points: [CGPoint]
        var visible: [Bool]
        var hop: CGPoint?
        /// Share of the flight time at which the plane passes the front.
        var hopTime: Double?
        /// sRGB components, so an unchanged colour compares equal and never restarts a flight.
        var accentRGBA: [Double]
        var accent: NSColor { NSColor(srgbRed: accentRGBA[0], green: accentRGBA[1], blue: accentRGBA[2], alpha: accentRGBA[3]) }
    }

    let plan: Plan?

    func makeNSView(context: Context) -> FlightView { FlightView() }
    func updateNSView(_ view: FlightView, context: Context) { view.show(plan) }

    final class FlightView: NSView {
        private let stage = CALayer()
        private var shown: Plan?

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            stage.isGeometryFlipped = true
            layer?.addSublayer(stage)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            stage.frame = bounds
            CATransaction.commit()
        }

        func show(_ plan: Plan?) {
            guard plan != shown else { return }
            shown = plan
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            stage.sublayers?.forEach { $0.removeFromSuperlayer() }
            guard let plan, plan.points.count > 2 else { return }
            let elapsed = Date().timeIntervalSinceReferenceDate - plan.start
            guard elapsed < plan.duration + plan.wakeFade else { return }
            // Joining mid-flight (after a drag, say) continues where the plane is.
            let begin = CACurrentMediaTime() - max(0, elapsed)
            let n = plan.points.count - 1
            let keyTimes = (0...n).map { NSNumber(value: Double($0) / Double(n)) }

            // Wake: a path with gaps where the route is behind the globe, revealed as the plane flies.
            let route = CGMutablePath()
            var length = [0.0]
            for k in 1...n {
                let both = plan.visible[k - 1] && plan.visible[k]
                let a = plan.points[k - 1], b = plan.points[k]
                if both {
                    if route.isEmpty || route.currentPoint != a { route.move(to: a) }
                    route.addLine(to: b)
                }
                length.append(length[k - 1] + (both ? hypot(b.x - a.x, b.y - a.y) : 0))
            }
            if let total = length.last, total > 0 {
                func trail(lagSeconds: Double) -> [NSNumber] {
                    let lag = Int(lagSeconds / plan.duration * Double(n))
                    return (0...n).map { NSNumber(value: length[max(0, $0 - lag)] / total) }
                }
                let reveal = (0...n).map { NSNumber(value: length[$0] / total) }
                func wakeLayer(width: CGFloat, color: NSColor, lag: Double) -> CAShapeLayer {
                    let l = CAShapeLayer()
                    l.path = route
                    l.fillColor = nil
                    l.strokeColor = color.cgColor
                    l.lineWidth = width
                    l.lineCap = .round
                    l.strokeEnd = 0
                    let end = CAKeyframeAnimation(keyPath: "strokeEnd")
                    end.values = reveal
                    let startTrail = CAKeyframeAnimation(keyPath: "strokeStart")
                    startTrail.values = trail(lagSeconds: lag)
                    for a in [end, startTrail] {
                        a.keyTimes = keyTimes
                        a.duration = plan.duration
                        a.beginTime = begin
                        a.fillMode = .both
                        a.isRemovedOnCompletion = false
                        l.add(a, forKey: a.keyPath)
                    }
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 1
                    fade.toValue = 0
                    fade.beginTime = begin + plan.duration
                    fade.duration = plan.wakeFade
                    fade.fillMode = .forwards
                    fade.isRemovedOnCompletion = false
                    l.add(fade, forKey: "fade")
                    return l
                }
                stage.addSublayer(wakeLayer(width: 7, color: plan.accent.withAlphaComponent(0.2), lag: 0.9))
                stage.addSublayer(wakeLayer(width: 2.4, color: plan.accent.withAlphaComponent(0.85), lag: 0.9))
                stage.addSublayer(wakeLayer(width: 1.4, color: NSColor.white.withAlphaComponent(0.7), lag: 0.28))
            }

            // Layover ring at the front.
            if let hop = plan.hop, let at = plan.hopTime {
                let ring = CAShapeLayer()
                func circle(_ r: CGFloat) -> CGPath { CGPath(ellipseIn: CGRect(x: hop.x - r, y: hop.y - r, width: r * 2, height: r * 2), transform: nil) }
                ring.path = circle(4)
                ring.fillColor = nil
                ring.strokeColor = plan.accent.withAlphaComponent(0.8).cgColor
                ring.lineWidth = 1.2
                ring.opacity = 0
                let grow = CABasicAnimation(keyPath: "path")
                grow.fromValue = circle(4)
                grow.toValue = circle(18)
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 1
                fade.toValue = 0
                let group = CAAnimationGroup()
                group.animations = [grow, fade]
                group.beginTime = begin + at * plan.duration
                group.duration = 0.7
                group.fillMode = .forwards
                group.isRemovedOnCompletion = false
                ring.add(group, forKey: "layover")
                stage.addSublayer(ring)
            }

            // The plane: position, heading and visibility at each step.
            let plane = CALayer()
            plane.opacity = 0
            let halo = CAGradientLayer()
            halo.type = .radial
            halo.colors = [plan.accent.withAlphaComponent(0.45).cgColor, NSColor.clear.cgColor]
            halo.startPoint = CGPoint(x: 0.5, y: 0.5)
            halo.endPoint = CGPoint(x: 1, y: 1)
            halo.frame = CGRect(x: -9, y: -9, width: 18, height: 18)
            let jet = CAShapeLayer()
            var scale = CGAffineTransform(scaleX: 1.15, y: 1.15)
            jet.path = FlightDeckRadarCanvas.jetGlyph.cgPath.copy(using: &scale)
            jet.fillColor = NSColor.white.cgColor
            plane.addSublayer(halo)
            plane.addSublayer(jet)
            var angles: [Double] = []
            for k in 0...n {
                let a = plan.points[max(0, k == n ? k - 1 : k)], b = plan.points[k == n ? k : k + 1]
                var ang = atan2(Double(b.y - a.y), Double(b.x - a.x))
                if let last = angles.last {
                    while ang - last > .pi { ang -= 2 * .pi }
                    while ang - last < -.pi { ang += 2 * .pi }
                }
                angles.append(ang)
            }
            let position = CAKeyframeAnimation(keyPath: "position")
            position.values = plan.points.map { NSValue(point: $0) }
            let heading = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            heading.values = angles.map { NSNumber(value: $0) }
            let visibility = CAKeyframeAnimation(keyPath: "opacity")
            visibility.values = (0...n).map { k -> NSNumber in
                let u = Double(k) / Double(n)
                return NSNumber(value: plan.visible[k] ? min(1, u / 0.06, (1 - u) / 0.06) : 0)
            }
            for a in [position, heading, visibility] {
                a.keyTimes = keyTimes
                a.duration = plan.duration
                a.beginTime = begin
                a.fillMode = .forwards
                a.isRemovedOnCompletion = false
                plane.add(a, forKey: a.keyPath)
            }
            stage.addSublayer(plane)
        }
    }
}

/// Hosts content in a view graph of its own. Animation frames inside it lay out only this small view,
/// not the window around it. It never takes mouse events: the view below keeps hover, drag and taps.
struct IsolatedLayer<Content: View>: NSViewRepresentable {
    let content: Content

    final class PassThroughHostingView: NSHostingView<Content> {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> PassThroughHostingView {
        let view = PassThroughHostingView(rootView: content)
        view.sizingOptions = []
        return view
    }

    func updateNSView(_ view: PassThroughHostingView, context: Context) { view.rootView = content }
}

/// The globe redraws only when what it shows changes. The status arrives every second with fresh timestamps,
/// which re-renders the window; without this the whole globe would be redrawn each time for nothing.
extension FlightDeckRadarCanvas: Equatable {
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.mapMode == b.mapMode && a.phase == b.phase && a.isStarting == b.isStarting
            && a.entry == b.entry && a.exit == b.exit && a.entryName == b.entryName && a.exitName == b.exitName
            && a.entryNetwork?.number == b.entryNetwork?.number && a.entryNetwork?.organization == b.entryNetwork?.organization
            && a.exitNetwork?.number == b.exitNetwork?.number && a.exitNetwork?.organization == b.exitNetwork?.organization
            && a.homeLocation == b.homeLocation && a.pingTrigger == b.pingTrigger && a.holdReleaseProgress == b.holdReleaseProgress
    }
}

struct FlightDeckRadarCanvas: View {
    let mapMode: String // "globe" | "vector"
    let phase: String
    let isStarting: Bool
    let entry: GeoCountryInfo?
    let exit: GeoCountryInfo?
    let entryName: String
    let exitName: String
    /// Network owners of the front server and the exit, from ASN.mmdb (e.g. "Cox Communications Inc.").
    var entryNetwork: (number: Int, organization: String)? = nil
    var exitNetwork: (number: Int, organization: String)? = nil
    /// The "本机位置" setting, so a change redraws the route.
    var homeLocation: String = "auto"
    let pingTrigger: Int
    var holdReleaseProgress: CGFloat = 0
    var onTapLocal: (() -> Void)? = nil
    var onGlobeDragged: (() -> Void)? = nil

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var cam = GlobeCameraState()
    @GuardViewState private var mapModeMorphing = false
    @GuardViewState private var animating = true
    @GuardViewState private var dragging = false
    /// While the pointer is over the globe the beacons pulse and the stars twinkle.
    @GuardViewState private var hoveringGlobe = false
    /// Start of the current flight as view state, so a new flight hands a new plan to Core Animation.
    @GuardViewState private var flightEpoch: TimeInterval = -100
    @Environment(\.controlActiveState) private var controlActive
    @AppStorage("guard.mapMode") private var storedMapMode = "globe"
    @GuardViewState private var settleTask: Task<Void, Never>? = nil

    /// How long one flight along the route takes after a lock-in or recheck.
    static let flightDuration: Double = 3.2
    /// After landing: the wake fades, then the plane waits at the exit before the next flight.
    static let wakeFade: Double = 1.0
    static let cruiseCycle: Double = flightDuration + wakeFade + 2.5
    /// Time for the camera to swing back from anywhere on the globe (0.94 per frame: half a turn settles in ~2.3 s).
    static let returnDuration: Double = 2.4
    /// Frames keep running after a drag until the coast, the 1.8 s pause and the return have all finished,
    /// so the globe never freezes half-way and resumes later.
    static let settleAfterDrag: Double = 1.8 + returnDuration + 0.4

    /// Frames are drawn only while something changes; a steady globe is a still image.
    private var drawsFrames: Bool { dragging || (motion && (animating || isStarting)) }
    /// The light layer also runs while the pointer is on the globe (callouts follow it, stars twinkle).
    /// A cruise flight needs no frames here: Core Animation flies it (see FlightAnimationLayer).
    private var lightLayerFrames: Bool { drawsFrames || hoveringGlobe }
    /// While protection is on and this window is in front (app active), the plane keeps flying the route.
    /// In the background, with the window closed or with Reduce Motion, it is parked and nothing runs.
    private var cruiseActive: Bool { motion && isGuarded && controlActive != .inactive }

    /// Tapping a pin: the camera flies there, a ring opens around it, then the view settles back.
    private func flyTo(_ point: (lon: Double, lat: Double), id: String) {
        cam.focus = point
        cam.focusID = id
        cam.focusStart = Date.timeIntervalSinceReferenceDate
        cam.lastDragEnd = 0
        wake(for: 3.2 + Self.returnDuration)
    }

    private func wake(for seconds: Double = 3.0) {
        if !animating { animating = true }
        settleTask?.cancel()
        settleTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { animating = false }
        }
    }

    // Subtle deep-space background stars (normalized x, y, radius, phase offset)
    private static let stars: [(Double, Double, Double, Double)] = [
        (0.06,0.14,0.8,0.1),(0.13,0.08,1.0,1.4),(0.21,0.19,0.7,2.3),(0.29,0.06,0.9,0.7),
        (0.37,0.13,0.75,3.1),(0.45,0.05,1.05,1.9),(0.54,0.11,0.7,4.2),(0.63,0.07,0.85,2.8),
        (0.72,0.16,0.95,0.5),(0.81,0.09,0.75,3.7),(0.89,0.18,1.0,1.1),(0.94,0.28,0.8,2.6),
        (0.08,0.32,0.7,4.8),(0.16,0.27,0.85,1.6),(0.85,0.34,0.75,0.9),(0.92,0.12,0.85,3.4),
        (0.04,0.22,0.9,2.1),(0.96,0.42,0.7,5.0),(0.03,0.44,0.75,1.3),(0.77,0.22,0.8,4.0),
    ]

    // Multi-point world coastlines (lon -180...180, lat -60...82)
    private static let continents: [(id: String, highlightOnly: Bool, pts: [(Double, Double)])] = [
        ("NA", false, [(-166,60),(-162,66),(-150,70),(-136,69),(-122,70),(-105,68),(-92,62),(-82,63),(-78,52),(-66,54),(-56,52),(-60,46),(-70,42),(-75,38),(-76,35),(-81,31),(-80,25),(-83,29),(-90,29),(-97,26),(-97,20),(-87,21),(-84,10),(-78,8),(-85,11),(-95,16),(-105,20),(-110,24),(-114,31),(-118,34),(-122,38),(-124,42),(-125,49),(-132,54),(-140,60),(-152,58),(-162,55)]),
        ("US", true, [(-124,48),(-115,49),(-95,49),(-84,46),(-75,45),(-67,45),(-70,42),(-75,38),(-76,35),(-81,31),(-80,25),(-83,29),(-90,29),(-97,26),(-105,30),(-112,32),(-117,32),(-120,35),(-124,42)]),
        ("GL", false, [(-45,60),(-52,68),(-58,76),(-38,81),(-20,76),(-22,68),(-36,64)]),
        ("SA", false, [(-78,9),(-70,12),(-60,8),(-50,1),(-35,-6),(-38,-14),(-42,-23),(-52,-33),(-62,-40),(-68,-54),(-74,-50),(-72,-36),(-70,-18),(-81,-5)]),
        ("EU", false, [(-9,37),(-9,43),(-2,43),(-4,48),(2,51),(8,54),(10,58),(5,61),(12,66),(22,70),(30,69),(28,60),(20,55),(24,46),(28,41),(22,37),(16,40),(12,44),(6,43),(0,39),(-5,36)]),
        ("GB", false, [(-5,50),(-5,55),(-6,58),(-2,58),(1,53),(1,51),(-2,50)]),
        ("AF", false, [(-17,15),(-12,28),(-6,35),(10,37),(12,33),(25,32),(33,31),(40,18),(51,11),(42,2),(40,-12),(34,-26),(20,-35),(15,-26),(12,-12),(9,4),(0,5),(-10,6),(-16,12)]),
        ("ASIA", false, [(28,41),(40,42),(50,45),(60,55),(72,70),(104,74),(138,72),(170,66),(162,56),(156,52),(142,54),(136,44),(129,35),(126,38),(122,40),(118,38),(122,31),(120,24),(114,22),(108,21),(109,13),(104,10),(103,1),(99,8),(97,16),(90,22),(80,8),(72,21),(66,25),(56,26),(48,30),(44,14),(35,29)]),
        ("JP", false, [(130,31),(133,34),(137,35),(140,36),(141,40),(145,44),(142,45),(140,42),(138,38),(135,36),(131,34)]),
        ("TW", false, [(120.2,22),(121.8,25.2),(121.4,22.2)]),
        ("PH", false, [(120,18),(123,14),(126,8),(122,7),(120,14)]),
        ("ID", false, [(96,5),(105,-5),(114,-8),(124,-8),(115,-2),(105,0)]),
        ("AU", false, [(114,-22),(124,-16),(132,-12),(138,-15),(143,-11),(150,-22),(153,-28),(149,-37),(140,-38),(132,-32),(120,-34),(114,-28)]),
        ("NZ", false, [(173,-35),(178,-38),(172,-44),(167,-46),(171,-41)]),
    ]

    private static let nightCities: [(Double, Double, Double)] = [
        (121,31,1.0),(114,22,1.0),(116,40,0.9),(139.7,35.7,1.0),(127,37.5,0.85),(103.8,1.3,0.9),(121.5,25,0.75),
        (-118.2,34,1.0),(-122.4,37.8,0.9),(-74,40.7,1.0),(-87.6,41.8,0.8),(-95.4,29.7,0.75),(-122.3,47.6,0.7),
        (-0.1,51.5,1.0),(2.3,48.8,0.9),(13.4,52.5,0.8),(151.2,-33.8,0.75),(77.2,28.6,0.7),(55.3,25.2,0.8),
    ]

    private var isGuarded: Bool { phase == "GUARDED" }
    private var isEmergency: Bool { ["BLOCKED", "COOLDOWN", "ERROR", "UNAVAILABLE"].contains(phase) }
    private var isSleep: Bool { ["SLEEP_HOLD", "WAKE_CHECKING", "WAKE_BROWSER_CHECKING"].contains(phase) }
    private var isIsolationStage: Bool { ["BROWSER_CHECKING", "WAKE_BROWSER_CHECKING"].contains(phase) }

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !drawsFrames)) { timeline in
                    let now = timeline.date.timeIntervalSinceReferenceDate
                    Canvas { ctx, size in
                        stepPhysics(now: now)
                        if mapMode == "vector" {
                            drawVectorMap(ctx: &ctx, size: size, now: now)
                        } else {
                            drawOrbitalGlobe(ctx: &ctx, size: size, now: now)
                        }
                    }
                }
                // The plane, its wake and the layover ring sit on their own light layer, so a flight
                // redraws a few strokes instead of the whole globe. It is hosted in its own view so its
                // frames don't make SwiftUI lay out the whole window again 30 times a second.
                IsolatedLayer(content:
                    TimelineView(.animation(minimumInterval: drawsFrames ? 1.0 / 60.0 : 1.0 / 30.0, paused: !lightLayerFrames)) { timeline in
                        Canvas { ctx, size in
                            drawTraffic(ctx: &ctx, size: size, now: timeline.date.timeIntervalSinceReferenceDate)
                        }
                    }
                )
                GeometryReader { geo in
                    FlightAnimationLayer(plan: flightPlan(size: geo.size, epoch: flightEpoch))
                }
                .allowsHitTesting(false)
            }
            .task(id: cruiseActive) {
                guard cruiseActive else { return }
                while !Task.isCancelled {
                    let now = Date.timeIntervalSinceReferenceDate
                    if now >= cam.flightStart + Self.cruiseCycle { cam.flightStart = now }
                    flightEpoch = cam.flightStart
                    try? await Task.sleep(nanoseconds: UInt64(max(0.05, cam.flightStart + Self.cruiseCycle - now) * 1_000_000_000))
                }
            }
            .contentShape(Rectangle())
            .scaleEffect(mapModeMorphing ? 0.968 : 1.0)
            .blur(radius: mapModeMorphing ? 2.6 : 0)
            .opacity(mapModeMorphing ? 0.72 : 1.0)
            .animation(motion ? GuardTokens.snappy : nil, value: mapModeMorphing)
            .onChange(of: mapMode) { _, _ in
                wake(for: 1.0)
                guard motion else { return }
                mapModeMorphing = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 110_000_000)
                    mapModeMorphing = false
                }
            }
            .onContinuousHover { hoverPhase in
                switch hoverPhase {
                case .active(let pt):
                    cam.hoverPoint = pt
                    if !hoveringGlobe { hoveringGlobe = true }
                    // Magnetic Force Touch beacon snap when cursor glides onto 本机 / 前置 / 落地 nodes
                    let beacon: String? = {
                        if hypot(pt.x - cam.lastHop2Pt.x, pt.y - cam.lastHop2Pt.y) < 22 { return "h2" }
                        if hypot(pt.x - cam.lastHop1Pt.x, pt.y - cam.lastHop1Pt.y) < 22 { return "h1" }
                        if hypot(pt.x - cam.lastMacPt.x, pt.y - cam.lastMacPt.y) < 22 { return "mac" }
                        return nil
                    }()
                    if beacon != cam.lastHoverBeacon {
                        cam.lastHoverBeacon = beacon
                        if beacon != nil { GuardHaptics.scrubDetent() }
                    }
                case .ended:
                    cam.hoverPoint = nil
                    cam.lastHoverBeacon = nil
                    hoveringGlobe = false
                }
            }
            .onTapGesture(count: 2) {
                // Double-click: morph between the globe and the flat map.
                GuardHaptics.levelChange()
                GuardSoundEngine.drawerTick()
                storedMapMode = mapMode == "vector" ? "globe" : "vector"
            }
            .gesture(
                SpatialTapGesture()
                    .onEnded { value in
                        let p = value.location
                        let hops = GuardGeoEngine.hopPositions(entry: entry, exit: exit)
                        if hypot(p.x - cam.lastHop2Pt.x, p.y - cam.lastHop2Pt.y) < 26, let h = hops.exit {
                            GuardHaptics.confirm()
                            GuardSoundEngine.tick()
                            flyTo(h, id: "h2")
                        } else if hypot(p.x - cam.lastHop1Pt.x, p.y - cam.lastHop1Pt.y) < 26, let h = hops.front {
                            GuardHaptics.confirm()
                            GuardSoundEngine.tick()
                            flyTo(h, id: "h1")
                        } else if hypot(p.x - cam.lastMacPt.x, p.y - cam.lastMacPt.y) < 26 {
                            GuardHaptics.tap()
                            GuardSoundEngine.tick()
                            onTapLocal?()
                        }
                    }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in
                        guard mapMode != "vector" else { return }
                        if !cam.isDragging {
                            cam.isDragging = true
                            dragging = true
                            cam.lastDragLocation = value.startLocation
                            cam.lastCompassBucket = Int(floor(cam.camLon / 30.0))
                            cam.velLon = 0; cam.velLat = 0
                            onGlobeDragged?()
                        }
                        let dx = value.location.x - cam.lastDragLocation.x
                        let dy = value.location.y - cam.lastDragLocation.y
                        cam.camLon -= Double(dx) * 0.42
                        cam.camLat = max(-22, min(62, cam.camLat + Double(dy) * 0.28))
                        cam.lastDragLocation = value.location
                        // 30-degree longitude watch-bezel compass ratchet aligned with bottom heading tape
                        let bucket = Int(floor(cam.camLon / 30.0))
                        if let prev = cam.lastCompassBucket, bucket != prev {
                            GuardHaptics.compassDetent()
                        }
                        cam.lastCompassBucket = bucket
                    }
                    .onEnded { value in
                        cam.isDragging = false
                        cam.lastCompassBucket = nil
                        dragging = false
                        // Coast with the pointer's real release speed (per 60 fps frame), not the last event's step.
                        cam.velLon = max(-8, min(8, -Double(value.velocity.width) / 60 * 0.42))
                        cam.velLat = max(-6, min(6, Double(value.velocity.height) / 60 * 0.28))
                        cam.lastDragEnd = Date.timeIntervalSinceReferenceDate
                        wake(for: Self.settleAfterDrag)
                    }
            )
        }
        .onAppear {
            if let tgt = GuardGeoEngine.globeTarget(entry: entry, exit: exit) { cam.camLon = tgt.lon; cam.camLat = tgt.lat }
            // Always launch with sleek geodesic sweep-in when guarded & motion enabled!
            if (isGuarded || isSleep) && motion {
                cam.l1 = 0; cam.l2 = 0
                cam.takeoffStart = Date.timeIntervalSinceReferenceDate
            } else {
                cam.l1 = isGuarded || isSleep ? 1 : 0
                cam.l2 = isGuarded || isSleep ? 1 : 0
            }
            cam.lastPhase = phase
            wake()
        }
        .onChange(of: "\(entry?.iso ?? "")-\(exit?.iso ?? "")-\(homeLocation)") { _, _ in
            cam.lastDragEnd = 0
            // A new route draws itself again from the start.
            if motion { cam.l1 = 0; cam.l2 = 0 }
            wake()
        }
        .onReceive(Timer.publish(every: 300, on: .main, in: .common).autoconnect()) { _ in
            // The night side moves about 1.25° in 5 minutes: one redraw keeps it current without running frames.
            wake(for: 0.2)
        }
        .onChange(of: pingTrigger) { _, _ in
            cam.pingStart = Date.timeIntervalSinceReferenceDate
            cam.flightStart = cam.pingStart
            flightEpoch = cam.flightStart
            wake(for: Self.flightDuration + 0.4)
        }
        .onChange(of: isStarting) { _, starting in
            wake()
            if starting {
                cam.takeoffStart = Date.timeIntervalSinceReferenceDate
                cam.l1 = 0; cam.l2 = 0
            }
        }
        .onChange(of: phase) { _, newPhase in
            wake()
            if newPhase == "GUARDED" && cam.lastPhase != "GUARDED" {
                cam.pingStart = Date.timeIntervalSinceReferenceDate
                cam.flightStart = cam.pingStart
                flightEpoch = cam.flightStart
            }
            let faults = ["BLOCKED", "COOLDOWN", "ERROR", "UNAVAILABLE"]
            if faults.contains(newPhase) && !faults.contains(cam.lastPhase) {
                cam.alarmStart = Date.timeIntervalSinceReferenceDate
            }
            cam.lastPhase = newPhase
        }
    }

    private func stepPhysics(now: TimeInterval) {
        // Everything below is per 60 fps frame, scaled by the real time since the last frame, so the
        // feel is the same at any refresh rate and after a dropped frame.
        let f = min(3, max(0, now - cam.lastStep) * 60)
        cam.lastStep = now
        if cam.focus != nil, now - cam.focusStart > 3.2 { cam.focus = nil; cam.focusID = nil }
        let tgt = cam.focus ?? GuardGeoEngine.globeTarget(entry: entry, exit: exit)
        if mapMode != "vector" && !cam.isDragging, let tgt {
            if abs(cam.velLon) > 0.02 || abs(cam.velLat) > 0.02 {
                cam.camLon += cam.velLon * f
                cam.camLat = max(-22, min(62, cam.camLat + cam.velLat * f))
                let decay = pow(0.91, f)
                cam.velLon *= decay; cam.velLat *= decay
            }
            if now - cam.lastDragEnd > 1.8 {
                let raw = (tgt.lon - cam.camLon + 540).truncatingRemainder(dividingBy: 360)
                let pos = raw < 0 ? raw + 360 : raw
                let dLon = pos - 180
                let k = 1 - pow(0.94, f)
                cam.camLon += dLon * k
                cam.camLat += (tgt.lat - cam.camLat) * k
            }
        }
        if !motion {
            let lit = isGuarded || isSleep || isStarting
            cam.l1 = lit || isEmergency ? 1 : 0
            cam.l2 = lit ? 1 : 0
        } else if isStarting {
            // The arcs follow the backend's real stages: building the line lights Mac → front,
            // the isolation check partly lights front → exit; the rest lights only when protection is on.
            if isIsolationStage {
                cam.l1 = 1
                cam.l2 = min(0.45, cam.l2 + 0.03 * f)
            } else {
                cam.l1 = min(1, max(0, now - cam.takeoffStart) / 0.6)
                cam.l2 = 0
            }
        } else if isGuarded || isSleep {
            cam.l1 = min(1, cam.l1 + 0.08 * f)
            cam.l2 = min(1, cam.l2 + 0.08 * f)
        } else if isEmergency {
            // The broken leg retracts toward the Mac over about half a second.
            cam.l1 = 1
            cam.l2 = max(0, cam.l2 - 0.035 * f)
        } else {
            cam.l2 = max(0, cam.l2 - 0.085 * f)
            if cam.l2 <= 0.02 { cam.l1 = max(0, cam.l1 - 0.10 * f) }
        }
    }

    private func projGlobe(lon: Double, lat: Double, R: Double, cx: Double, cy: Double) -> (x: Double, y: Double, z: Double) {
        let lam = lon * .pi / 180, phi = lat * .pi / 180
        let lam0 = cam.camLon * .pi / 180, phi0 = cam.camLat * .pi / 180
        let cPhi = cos(phi), sPhi = sin(phi), cPhi0 = cos(phi0), sPhi0 = sin(phi0)
        let dLam = lam - lam0
        let z = sPhi0 * sPhi + cPhi0 * cPhi * cos(dLam)
        let x = cx + R * cPhi * sin(dLam)
        let y = cy - R * (cPhi0 * sPhi - sPhi0 * cPhi * cos(dLam))
        return (x, y, z)
    }

    /// Camera-space unit vector for a lon/lat (x right, y up, z toward the viewer), matching `projGlobe`.
    private func camVector(lon: Double, lat: Double) -> (x: Double, y: Double, z: Double) {
        let lam = lon * .pi / 180, phi = lat * .pi / 180
        let lam0 = cam.camLon * .pi / 180, phi0 = cam.camLat * .pi / 180
        let d = lam - lam0
        return (cos(phi) * sin(d), cos(phi0) * sin(phi) - sin(phi0) * cos(phi) * cos(d), sin(phi0) * sin(phi) + cos(phi0) * cos(phi) * cos(d))
    }

    /// The visible part of the night hemisphere: the terminator arc on the front of the globe closed along the dark limb.
    private func globeNightPath(sun: (lon: Double, lat: Double), R: Double, cx: Double, cy: Double) -> Path? {
        let s = camVector(lon: sun.lon, lat: sun.lat)
        func screen(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: cx + R * x, y: cy - R * y) }
        // Basis (u, v) of the terminator great circle, perpendicular to the sun direction.
        let a: (Double, Double, Double) = abs(s.z) < 0.9 ? (0, 0, 1) : (1, 0, 0)
        var u = (s.y * a.2 - s.z * a.1, s.z * a.0 - s.x * a.2, s.x * a.1 - s.y * a.0)
        let un = sqrt(u.0 * u.0 + u.1 * u.1 + u.2 * u.2); u = (u.0 / un, u.1 / un, u.2 / un)
        let v = (s.y * u.2 - s.z * u.1, s.z * u.0 - s.x * u.2, s.x * u.1 - s.y * u.0)
        let n = 240
        var pts: [(x: Double, y: Double, z: Double)] = []
        for i in 0..<n {
            let t = 2 * Double.pi * Double(i) / Double(n)
            pts.append((cos(t) * u.0 + sin(t) * v.0, cos(t) * u.1 + sin(t) * v.1, cos(t) * u.2 + sin(t) * v.2))
        }
        // Start the walk at a hidden point so the visible stretch is one contiguous run.
        guard let hidden = pts.firstIndex(where: { $0.z < 0 }) else {
            // Terminator entirely in front (sun exactly sideways): treat as no shading.
            return nil
        }
        var arc: [(x: Double, y: Double)] = []
        for k in 1...n {
            let p = pts[(hidden + k) % n]
            if p.z >= 0 { arc.append((p.x, p.y)) } else if !arc.isEmpty { break }
        }
        var path = Path()
        if arc.count < 2 {
            // Whole terminator behind the globe: the visible face is all day or all night.
            if s.z < 0 { path.addEllipse(in: CGRect(x: cx - R, y: cy - R, width: 2 * R, height: 2 * R)); return path }
            return nil
        }
        path.move(to: screen(arc[0].x, arc[0].y))
        for p in arc.dropFirst() { path.addLine(to: screen(p.x, p.y)) }
        // Close along the limb on the side facing away from the sun.
        let a0 = atan2(arc.last!.y, arc.last!.x), a1 = atan2(arc[0].y, arc[0].x)
        var sweep = a1 - a0
        if sweep < 0 { sweep += 2 * .pi }
        let midA = a0 + sweep / 2
        let nightIsThisWay = cos(midA) * s.x + sin(midA) * s.y < 0
        if !nightIsThisWay { sweep -= 2 * .pi }
        let steps = 48
        for i in 1...steps {
            let ang = a0 + sweep * Double(i) / Double(steps)
            path.addLine(to: screen(cos(ang), sin(ang)))
        }
        path.closeSubpath()
        return path
    }

    private func slerpGC(_ a: (Double, Double), _ b: (Double, Double), t: Double, boost: Double, R: Double, cx: Double, cy: Double) -> (x: Double, y: Double, z: Double) {
        func to3D(_ ll: (Double, Double)) -> (Double, Double, Double) {
            let p = ll.1 * .pi / 180, l = ll.0 * .pi / 180
            return (cos(p) * cos(l), cos(p) * sin(l), sin(p))
        }
        let u = to3D(a), v = to3D(b)
        let dot = max(-1, min(1, u.0 * v.0 + u.1 * v.1 + u.2 * v.2))
        let omega = acos(dot)
        let vx, vy, vz: Double
        if omega < 0.001 {
            vx = u.0; vy = u.1; vz = u.2
        } else {
            let s = sin(omega)
            let wa = sin((1 - t) * omega) / s
            let wb = sin(t * omega) / s
            vx = wa * u.0 + wb * v.0; vy = wa * u.1 + wb * v.1; vz = wa * u.2 + wb * v.2
        }
        let lon = atan2(vy, vx) * 180 / .pi
        let lat = asin(max(-1, min(1, vz))) * 180 / .pi
        let elev = 1.0 + sin(t * .pi) * boost
        let q = projGlobe(lon: lon, lat: lat, R: R * elev, cx: cx, cy: cy)
        // z > 0 means visible: a raised point just behind the horizon still shows outside the disc.
        let visible = q.z >= 0 || elev * sqrt(max(0, 1 - q.z * q.z)) >= 1
        return (q.x, q.y, visible ? max(q.z, 0.001) : min(q.z, -0.001))
    }

    private func projFlat(lon: Double, lat: Double, size: CGSize) -> (x: Double, y: Double, z: Double) {
        let shifted = lon < -20 ? lon + 360 : lon
        let x = ((shifted + 18) / 356.0) * Double(size.width)
        let y = ((76.0 - lat) / 136.0) * Double(size.height * 0.88) + Double(size.height * 0.07)
        return (x, y, 1)
    }

    private func activeColor() -> Color {
        if isEmergency { return theme.danger }
        if isSleep { return Color(red: 0.49, green: 0.83, blue: 0.99) }
        return theme.accent
    }

    /// Smooth closed polygon using quadratic midpoint splines so continents render silky like Flighty / Apple Maps.
    private func smoothClosedPath(_ points: [CGPoint]) -> Path {
        var p = Path()
        guard points.count >= 3 else { return p }
        let n = points.count
        let startMid = CGPoint(x: (points[n - 1].x + points[0].x) * 0.5, y: (points[n - 1].y + points[0].y) * 0.5)
        p.move(to: startMid)
        for i in 0..<n {
            let cur = points[i]
            let nxt = points[(i + 1) % n]
            let mid = CGPoint(x: (cur.x + nxt.x) * 0.5, y: (cur.y + nxt.y) * 0.5)
            p.addQuadCurve(to: mid, control: cur)
        }
        p.closeSubpath()
        return p
    }

    private func drawStageVignette(ctx: inout GraphicsContext, size: CGSize) {
        let rect = CGRect(origin: .zero, size: size)
        ctx.fill(
            Path(rect),
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: theme.night.opacity(0.48), location: 0.0),
                    .init(color: .clear, location: 0.16),
                    .init(color: .clear, location: 0.72),
                    .init(color: theme.night.opacity(0.92), location: 0.94),
                    .init(color: theme.night, location: 1.0),
                ]),
                startPoint: .zero,
                endPoint: CGPoint(x: 0, y: size.height)
            )
        )
    }

    private func drawOrbitalGlobe(ctx: inout GraphicsContext, size: CGSize, now: TimeInterval) {
        let (R, cx, cy) = Self.globeFrame(size)
        let actCol = activeColor()

        // 1. Deep space atmospheric halo
        let haloRect = CGRect(x: cx - R * 1.18, y: cy - R * 1.18, width: R * 2.36, height: R * 2.36)
        ctx.fill(
            Path(ellipseIn: haloRect),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: theme.atmosphere.opacity(0.24), location: 0.78),
                    .init(color: actCol.opacity(0.08), location: 0.90),
                    .init(color: .clear, location: 1.0),
                ]),
                center: CGPoint(x: cx, y: cy),
                startRadius: R * 0.88,
                endRadius: R * 1.18
            )
        )

        // 2. Clipped Earth Sphere
        let sphereRect = CGRect(x: cx - R, y: cy - R, width: R * 2, height: R * 2)
        let spherePath = Path(ellipseIn: sphereRect)
        ctx.drawLayer { layer in
            layer.clip(to: spherePath)
            layer.fill(
                spherePath,
                with: .radialGradient(
                    Gradient(colors: [Color(red: 0.075, green: 0.105, blue: 0.165), theme.ocean, Color(red: 0.015, green: 0.022, blue: 0.038)]),
                    center: CGPoint(x: cx - R * 0.20, y: cy - R * 0.62),
                    startRadius: 15,
                    endRadius: R
                )
            )

            // Spherical graticule lines
            let gratColor = Color.white.opacity(0.04)
            for lat in stride(from: -40.0, through: 60.0, by: 20.0) {
                var p = Path(); var started = false
                for lon in stride(from: -180.0, through: 180.0, by: 8.0) {
                    let q = projGlobe(lon: lon, lat: lat, R: R, cx: cx, cy: cy)
                    if q.z > 0 {
                        if !started { p.move(to: CGPoint(x: q.x, y: q.y)); started = true }
                        else { p.addLine(to: CGPoint(x: q.x, y: q.y)) }
                    } else { started = false }
                }
                layer.stroke(p, with: .color(gratColor), lineWidth: 0.6)
            }
            for lon in stride(from: -180.0, to: 180.0, by: 30.0) {
                var p = Path(); var started = false
                for lat in stride(from: -60.0, through: 80.0, by: 6.0) {
                    let q = projGlobe(lon: lon, lat: lat, R: R, cx: cx, cy: cy)
                    if q.z > 0 {
                        if !started { p.move(to: CGPoint(x: q.x, y: q.y)); started = true }
                        else { p.addLine(to: CGPoint(x: q.x, y: q.y)) }
                    } else { started = false }
                }
                layer.stroke(p, with: .color(gratColor), lineWidth: 0.6)
            }

            // World coastlines with smooth midpoint splines + clean back-hemisphere limb clamping
            for c in Self.continents {
                let isLit = (isGuarded || isStarting) && c.id == exit?.iso && cam.l2 > 0.82
                if c.highlightOnly && !isLit { continue }
                var pts2D: [CGPoint] = []
                pts2D.reserveCapacity(c.pts.count)
                var vis = 0
                for ll in c.pts {
                    let q = projGlobe(lon: ll.0, lat: ll.1, R: R, cx: cx, cy: cy)
                    if q.z >= 0 {
                        vis += 1
                        pts2D.append(CGPoint(x: q.x, y: q.y))
                    } else {
                        let dx = q.x - cx, dy = q.y - cy
                        let d = max(0.001, hypot(dx, dy))
                        pts2D.append(CGPoint(x: cx + (dx / d) * R * 1.01, y: cy + (dy / d) * R * 1.01))
                    }
                }
                guard vis >= 2 else { continue }
                let p = smoothClosedPath(pts2D)
                layer.fill(p, with: .color(isLit ? actCol.opacity(0.24) : theme.land))
                layer.stroke(p, with: .color(isLit ? actCol.opacity(0.76) : theme.landStroke), lineWidth: isLit ? 1.0 : 0.65)
            }

            // Real night side for the current time, then city lights only where it is actually night.
            let sun = GuardGeoEngine.subsolarPoint(at: Date(timeIntervalSinceReferenceDate: now))
            layer.fill(spherePath, with: .color(Color.white.opacity(0.035)))
            if let night = globeNightPath(sun: sun, R: R, cx: cx, cy: cy) {
                layer.fill(night, with: .color(Color.black.opacity(0.4)))
            }
            let sunVec = camVector(lon: sun.lon, lat: sun.lat)
            for (lon, lat, br) in Self.nightCities {
                let q = projGlobe(lon: lon, lat: lat, R: R, cx: cx, cy: cy)
                guard q.z > 0.08 else { continue }
                let v = camVector(lon: lon, lat: lat)
                let darkness = -(v.x * sunVec.x + v.y * sunVec.y + v.z * sunVec.z)
                guard darkness > 0.02 else { continue }
                let r: Double = 4.5
                let rect = CGRect(x: q.x - r, y: q.y - r, width: r * 2, height: r * 2)
                layer.fill(
                    Path(ellipseIn: rect),
                    with: .radialGradient(
                        Gradient(colors: [Color(red: 1.0, green: 0.91, blue: 0.74).opacity(0.42 * br * q.z * min(1, darkness * 6)), .clear]),
                        center: CGPoint(x: q.x, y: q.y),
                        startRadius: 0,
                        endRadius: r
                    )
                )
            }


            // Inner Fresnel atmospheric limb glow
            layer.fill(
                spherePath,
                with: .radialGradient(
                    Gradient(stops: [.init(color: .clear, location: 0.80), .init(color: (isSleep ? Color(red: 0.49, green: 0.83, blue: 0.99) : theme.atmosphere).opacity(isSleep ? 0.34 : 0.24), location: 1.0)]),
                    center: CGPoint(x: cx, y: cy),
                    startRadius: 0,
                    endRadius: R
                )
            )
        }

        // Crisp spherical horizon stroke (icy cryo frost pulse during SLEEP_HOLD!)
        let rimColor: Color = isSleep ? Color(red: 0.55, green: 0.86, blue: 1.0).opacity(0.6) : theme.atmosphere.opacity(0.35)
        ctx.stroke(spherePath, with: .color(rimColor), lineWidth: isSleep ? 1.3 : 0.9)

        // 3. Route: Mac (by its time zone) -> front -> exit; hops sit where their real IPs put them.
        let (route, interHopGround) = globeRoute(R: R, cx: cx, cy: cy)
        if let ground = interHopGround, !isEmergency {
            let effL2 = cam.l2 * (1.0 - max(0.0, min(1.0, Double(holdReleaseProgress))) * 0.92)
            strokeSampled(into: &ctx, ground, prog: effL2, col: actCol.opacity(0.14), width: 2.2, dashed: false)
        }
        drawRoute(ctx: &ctx, route: route, now: now, accent: actCol)
        drawStageVignette(ctx: &ctx, size: size)
        drawHeadingTape(ctx: &ctx, size: size, col: actCol)
        drawPinsAndATC(ctx: &ctx, size: size, route: route, now: now, accent: actCol, hoverLayer: false)
    }

    typealias RoutePoint = (x: Double, y: Double, z: Double)

    private static func globeFrame(_ size: CGSize) -> (R: Double, cx: Double, cy: Double) {
        (Double(size.width) * 0.445, Double(size.width) * 0.50, Double(size.height) * 0.655)
    }

    /// Mac (by its time zone or chosen city) -> front -> exit on the globe; hops sit where their real IPs put them.
    private func globeRoute(R: Double, cx: Double, cy: Double) -> (route: RouteLegs, ground: ((Double) -> RoutePoint)?) {
        let hops = GuardGeoEngine.hopPositions(entry: entry, exit: exit)
        let pt1 = hops.front.map { projGlobe(lon: $0.lon, lat: $0.lat, R: R, cx: cx, cy: cy) }
        let pt2 = hops.exit.map { projGlobe(lon: $0.lon, lat: $0.lat, R: R, cx: cx, cy: cy) }
        func angle(_ a: (lon: Double, lat: Double), _ b: (lon: Double, lat: Double)) -> Double { GuardGeoEngine.distanceKM(a, b) / 6371 }
        var mac: RoutePoint = (cx - R * 0.74, max(62, cy - R * 0.74), 1)
        var approach: ((Double) -> RoutePoint)? = nil
        // The Mac stays where it is on the globe even when turned away: the arc then rises over the horizon
        // (the far side is clipped) instead of jumping to a stand-in point.
        if let o = GuardGeoEngine.localOrigin() {
            mac = projGlobe(lon: o.lon, lat: o.lat, R: R, cx: cx, cy: cy)
            if let target = hops.front ?? hops.exit {
                let boost = min(0.16, max(0.05, angle((o.lon, o.lat), target) * 0.22))
                approach = { t in self.slerpGC((o.lon, o.lat), (target.lon, target.lat), t: t, boost: boost, R: R, cx: cx, cy: cy) }
            }
        }
        var interHop: ((Double) -> RoutePoint)? = nil
        var interHopGround: ((Double) -> RoutePoint)? = nil
        if let a = hops.front, let b = hops.exit {
            let boost = min(0.145, max(0.03, angle(a, b) * 0.2))
            interHop = { t in self.slerpGC((a.lon, a.lat), (b.lon, b.lat), t: t, boost: boost, R: R, cx: cx, cy: cy) }
            interHopGround = { t in self.slerpGC((a.lon, a.lat), (b.lon, b.lat), t: t, boost: 0.002, R: R, cx: cx, cy: cy) }
        }
        return (routeLegs(mac: mac, pt1: pt1, pt2: pt2, interHop: interHop, approach: approach), interHopGround)
    }

    private func vectorRoute(size: CGSize) -> RouteLegs {
        let hops = GuardGeoEngine.hopPositions(entry: entry, exit: exit)
        let pt1 = hops.front.map { projFlat(lon: $0.lon, lat: $0.lat, size: size) }
        let pt2 = hops.exit.map { projFlat(lon: $0.lon, lat: $0.lat, size: size) }
        let mac: RoutePoint = GuardGeoEngine.localOrigin().map { projFlat(lon: $0.lon, lat: $0.lat, size: size) } ?? (22, Double(size.height) * 0.42, 1)
        return routeLegs(mac: mac, pt1: pt1, pt2: pt2, interHop: nil, approach: nil)
    }

    /// The light layer over the globe: everything that moves while the globe itself stands still — stars,
    /// the exit beacon and sweep, the plane with its wake, and the pins with their hover callouts. The globe
    /// below is redrawn only when the camera or the state changes.
    private func drawTraffic(ctx: inout GraphicsContext, size: CGSize, now: TimeInterval) {
        let route: RouteLegs
        let actCol = activeColor()
        if mapMode == "vector" {
            route = vectorRoute(size: size)
        } else {
            let f = Self.globeFrame(size)
            route = globeRoute(R: f.R, cx: f.cx, cy: f.cy).route
            // Starfield outside the Earth's limb; it twinkles while the pointer is on the globe.
            let w = Double(size.width), h = Double(size.height)
            for (sx, sy, sr, _) in Self.stars {
                let x = sx * w, y = sy * h
                if hypot(x - f.cx, y - f.cy) < f.R * 1.03 { continue }
                let twinkle = hoveringGlobe && motion ? 0.55 + 0.45 * sin(now * 1.15 + sx * 40) : 0.7
                ctx.fill(Path(ellipseIn: CGRect(x: x - sr, y: y - sr, width: sr * 2, height: sr * 2)), with: .color(.white.opacity(0.24 * twinkle)))
            }
        }
        if let end = route.pt2 ?? route.pt1, end.z > 0 {
            drawRadarSweep(ctx: &ctx, pt: end, now: now, col: actCol)
            drawDualBeacon(ctx: &ctx, pt: end, now: now, col: actCol)
        }
        drawFlight(ctx: &ctx, route: route, now: now, accent: actCol)
        drawPinsAndATC(ctx: &ctx, size: size, route: route, now: now, accent: actCol, hoverLayer: true)
    }

    private static func rgba(_ color: Color) -> [Double] {
        let c = NSColor(color).usingColorSpace(.sRGB)!
        return [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent), Double(c.alphaComponent)]
    }

    /// The current flight for Core Animation, or nil when there is none or the camera is moving.
    private func flightPlan(size: CGSize, epoch: TimeInterval) -> FlightAnimationLayer.Plan? {
        let now = Date.timeIntervalSinceReferenceDate
        guard motion, isGuarded, !drawsFrames, size.width > 0, epoch == cam.flightStart,
              now - epoch < Self.flightDuration + Self.wakeFade else { return nil }
        let holdFactor = max(0.0, min(1.0, Double(holdReleaseProgress)))
        guard holdFactor < 0.05, cam.l1 >= 0.6, cam.l2 >= 0.95 else { return nil }
        let route: RouteLegs
        if mapMode == "vector" {
            route = vectorRoute(size: size)
        } else {
            let f = Self.globeFrame(size)
            route = globeRoute(R: f.R, cx: f.cx, cy: f.cy).route
        }
        guard let path = FlightPath(route) else { return nil }
        let steps = 90
        let samples = (0...steps).map { path.sample(path.position(at: Double($0) / Double(steps))) }
        return FlightAnimationLayer.Plan(
            start: epoch,
            duration: Self.flightDuration,
            wakeFade: Self.wakeFade,
            points: samples.map { CGPoint(x: $0.x, y: $0.y) },
            visible: samples.map { $0.z > 0 },
            hop: route.pt1.flatMap { $0.z > 0 ? CGPoint(x: $0.x, y: $0.y) : nil },
            hopTime: path.hopTime,
            accentRGBA: Self.rgba(activeColor())
        )
    }

    /// The plane: one flight Mac -> front -> exit, its wake and the layover ring; parked when nothing flies.
    private func drawFlight(ctx: inout GraphicsContext, route: RouteLegs, now: TimeInterval, accent actCol: Color) {
        let holdFactor = max(0.0, min(1.0, Double(holdReleaseProgress)))
        let effL1 = cam.l1 * (1.0 - holdFactor * 0.35)
        let effL2 = cam.l2 * (1.0 - holdFactor * 0.92)
        guard let path = FlightPath(route), isGuarded, effL2 >= 0.95, effL1 >= 0.6, holdFactor < 0.05 else { return }
        let since = now - cam.flightStart
        let u = since / Self.flightDuration
        if motion, since >= 0, since < Self.flightDuration + Self.wakeFade {
            // With the camera still, Core Animation flies this (FlightAnimationLayer); frames here run only
            // while the globe moves, and then the route under the plane moves too.
            guard drawsFrames else { return }
            drawWake(ctx: &ctx, path: path, u: u, seconds: Self.flightDuration, accent: actCol)
            if let hop = route.pt1, hop.z > 0, let at = path.hopTime, u >= at {
                // Layover: the front pin answers as the plane passes through it.
                let p = (u - at) * Self.flightDuration / 0.7
                if p < 1 {
                    let r = 4 + p * 14
                    ctx.stroke(Path(ellipseIn: CGRect(x: hop.x - r, y: hop.y - r, width: r * 2, height: r * 2)), with: .color(actCol.opacity((1 - p) * 0.8)), lineWidth: 1.2)
                }
            }
            guard u < 1 else { return }
            // Takes off from the Mac and lands at the exit: fades in and out at the ends.
            var plane = ctx
            plane.opacity = min(1, u / 0.06, (1 - u) / 0.06)
            drawJetAndContrail(ctx: &plane, t: path.position(at: u), accent: actCol, sample: path.sample)
        } else if !cruiseActive {
            drawJetAndContrail(ctx: &ctx, t: path.position(at: 0.62), accent: actCol, sample: path.sample)
        }
    }

    private struct RouteLegs {
        var mac: RoutePoint
        var pt1: RoutePoint?
        var pt2: RoutePoint?
        /// Mac -> front, or nil when the front has no known position.
        var leg1: ((Double) -> RoutePoint)?
        /// Front -> exit, or Mac -> exit when the front is unknown.
        var leg2: ((Double) -> RoutePoint)?
        var sameCountry: Bool
    }

    private func routeLegs(mac: RoutePoint, pt1: RoutePoint?, pt2: RoutePoint?, interHop: ((Double) -> RoutePoint)?, approach: ((Double) -> RoutePoint)?) -> RouteLegs {
        func lift(_ a: RoutePoint, _ b: RoutePoint) -> (Double) -> RoutePoint {
            let c = (x: (a.x + b.x) / 2, y: min(a.y, b.y) - max(18, hypot(b.x - a.x, b.y - a.y) * 0.22))
            return { t in
                let u = 1 - t
                return (u * u * a.x + 2 * u * t * c.x + t * t * b.x, u * u * a.y + 2 * u * t * c.y + t * t * b.y, 1)
            }
        }
        let same = pt1 != nil && pt2 != nil && entry?.iso == exit?.iso
        switch (pt1, pt2) {
        case let (p1?, p2?):
            return RouteLegs(mac: mac, pt1: p1, pt2: p2, leg1: approach ?? lift(mac, p1), leg2: interHop ?? lift(p1, p2), sameCountry: same)
        case let (nil, p2?):
            return RouteLegs(mac: mac, pt1: nil, pt2: p2, leg1: nil, leg2: approach ?? lift(mac, p2), sameCountry: false)
        case let (p1?, nil):
            return RouteLegs(mac: mac, pt1: p1, pt2: nil, leg1: approach ?? lift(mac, p1), leg2: nil, sameCountry: false)
        default:
            return RouteLegs(mac: mac, pt1: nil, pt2: nil, leg1: nil, leg2: nil, sameCountry: false)
        }
    }

    private func strokeSampled(into target: inout GraphicsContext, _ sample: (Double) -> RoutePoint, prog: Double, col: Color, width: CGFloat, dashed: Bool) {
        guard prog > 0.01 else { return }
        let steps = 40
        let maxI = max(1, Int((Double(steps) * prog).rounded()))
        var p = Path()
        var pen = false
        for i in 0...maxI {
            let q = sample(Double(i) / Double(steps))
            // Parts behind the globe are not drawn (like clipping at the horizon), so turning the globe
            // never folds the far side of an arc over the near side.
            guard q.z > 0 else { pen = false; continue }
            if pen { p.addLine(to: CGPoint(x: q.x, y: q.y)) } else { p.move(to: CGPoint(x: q.x, y: q.y)); pen = true }
        }
        target.stroke(p, with: .color(col), style: dashed ? StrokeStyle(lineWidth: width, lineCap: .round, dash: [3.5, 4.0]) : StrokeStyle(lineWidth: width, lineCap: .round))
    }

    private func drawRoute(ctx: inout GraphicsContext, route: RouteLegs, now: TimeInterval, accent actCol: Color) {
        let holdFactor = max(0.0, min(1.0, Double(holdReleaseProgress)))
        let effL1 = cam.l1 * (1.0 - holdFactor * 0.35)
        let effL2 = cam.l2 * (1.0 - holdFactor * 0.92)
        let arcTint = holdFactor > 0.05 ? Color.orange.opacity(0.9) : actCol

        // Faint dotted flight plan, then the lit legs.
        if let l1 = route.leg1 { strokeSampled(into: &ctx, l1, prog: 1, col: .white.opacity(0.20), width: 0.9, dashed: true) }
        if let l2 = route.leg2 {
            if isEmergency {
                // Physical open break in the middle of the broken landing leg (aviation HUD restraint, zero icon collision).
                strokeSampled(into: &ctx, { t in l2(t * 0.34) }, prog: 1, col: theme.danger.opacity(0.68), width: 1.35, dashed: true)
                strokeSampled(into: &ctx, { t in l2(0.66 + t * 0.34) }, prog: 1, col: theme.danger.opacity(0.68), width: 1.35, dashed: true)
            } else {
                strokeSampled(into: &ctx, l2, prog: 1, col: .white.opacity(0.18), width: 1.0, dashed: true)
            }
        }
        if let l1 = route.leg1, effL1 > 0.01 {
            let col = isEmergency ? theme.danger.opacity(0.7) : arcTint.opacity(0.62)
            ctx.drawLayer { glow in
                glow.addFilter(.shadow(color: col, radius: 4))
                strokeSampled(into: &glow, l1, prog: effL1, col: col, width: 1.6, dashed: false)
            }
        }
        if let l2 = route.leg2, effL2 > 0.01, !isEmergency {
            ctx.drawLayer { glow in
                glow.addFilter(.shadow(color: arcTint.opacity(0.88), radius: 6))
                strokeSampled(into: &glow, l2, prog: effL2, col: arcTint, width: 2.0, dashed: false)
            }
        }
        // Subtle hollow ATC alarm reticle centered cleanly on the exit pin itself during fault.
        if isEmergency, let pt2 = route.pt2, pt2.z > 0 {
            let r: Double = 8.5
            let ring = Path(ellipseIn: CGRect(x: pt2.x - r, y: pt2.y - r, width: r * 2, height: r * 2))
            ctx.stroke(ring, with: .color(theme.danger.opacity(0.72)), style: StrokeStyle(lineWidth: 0.95, dash: [2.6, 2.2]))
        }
        // While checking, a pulse runs along the leg whose stage is in progress.
        if isStarting, motion, let leg = isIsolationStage ? (route.leg2 ?? route.leg1) : (route.leg1 ?? route.leg2) {
            // One lap: the comet eases out of its start, slows into the hop and its tail drains into the
            // pin (which glows as it arrives), then a short rest before the next lap.
            let travel = 1.6, rest = 0.45, tail = 0.22
            let lap = now.truncatingRemainder(dividingBy: travel + rest) / travel
            if lap <= 1 {
                let eased = lap * lap * (3 - 2 * lap)
                let head = eased * (1 + tail)
                ctx.drawLayer { glow in
                    // Same comet as CometBeam: clear tail, accent body, white head. The glow is a wide faint
                    // stroke under each segment, not a blur filter (a blur is rasterised on the CPU every frame).
                    for i in 0..<14 {
                        let s0 = head - tail + tail * Double(i) / 14, s1 = head - tail + tail * Double(i + 1) / 14
                        guard s1 > 0, s0 < 1 else { continue }
                        let a = leg(max(0, s0)), b = leg(min(1, s1))
                        guard a.z > 0, b.z > 0 else { continue }
                        let f = Double(i + 1) / 14
                        var seg = Path()
                        seg.move(to: CGPoint(x: a.x, y: a.y))
                        seg.addLine(to: CGPoint(x: b.x, y: b.y))
                        let col = f > 0.8 ? Color.white : actCol
                        glow.stroke(seg, with: .color(actCol.opacity(f * 0.22)), style: StrokeStyle(lineWidth: 5 + f * 2, lineCap: .round))
                        glow.stroke(seg, with: .color(col.opacity(min(1, f * 1.4))), style: StrokeStyle(lineWidth: 1.4 + f * 1.0, lineCap: .round))
                    }
                    let end = leg(1)
                    if head > 1, end.z > 0 {
                        let k = (head - 1) / tail
                        let r = 3 + k * 9
                        glow.fill(Path(ellipseIn: CGRect(x: end.x - 3, y: end.y - 3, width: 6, height: 6)), with: .color(.white.opacity((1 - k) * 0.9)))
                        glow.stroke(Path(ellipseIn: CGRect(x: end.x - r, y: end.y - r, width: r * 2, height: r * 2)), with: .color(actCol.opacity((1 - k) * 0.8)), lineWidth: 1.2)
                    }
                }
            }
        }
    }

    private func drawVectorMap(ctx: inout GraphicsContext, size: CGSize, now: TimeInterval) {
        let actCol = activeColor()
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(theme.ocean))

        // Subtle graticules (starting cleanly below top FMA bar!)
        for y in stride(from: 74.0, through: Double(size.height - 46), by: 56.0) {
            var p = Path(); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y))
            ctx.stroke(p, with: .color(.white.opacity(0.032)), lineWidth: 0.6)
        }
        for x in stride(from: 60.0, through: Double(size.width - 40), by: 75.0) {
            var p = Path(); p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: size.height))
            ctx.stroke(p, with: .color(.white.opacity(0.032)), lineWidth: 0.6)
        }

        for c in Self.continents {
            let isLit = (isGuarded || isStarting) && c.id == exit?.iso && cam.l2 > 0.82
            if c.highlightOnly && !isLit { continue }
            let pts2D = c.pts.map { ll -> CGPoint in
                let q = projFlat(lon: ll.0, lat: ll.1, size: size)
                return CGPoint(x: q.x, y: q.y)
            }
            let p = smoothClosedPath(pts2D)
            ctx.fill(p, with: .color(isLit ? actCol.opacity(0.24) : theme.land))
            ctx.stroke(p, with: .color(isLit ? actCol.opacity(0.76) : theme.landStroke), lineWidth: isLit ? 1.0 : 0.65)
        }

        // Real night side: the terminator latitude for each longitude, closed toward the pole in darkness.
        let sun = GuardGeoEngine.subsolarPoint(at: Date(timeIntervalSinceReferenceDate: now))
        let decl = abs(sun.lat) < 0.5 ? (sun.lat < 0 ? -0.5 : 0.5) : sun.lat
        var nightPath = Path()
        var first = true
        for lon in stride(from: -18.0, through: 338.0, by: 2.0) {
            let dl = (lon - sun.lon) * .pi / 180
            let lat = atan(-cos(dl) / tan(decl * .pi / 180)) * 180 / .pi
            let q = projFlat(lon: lon > 180 ? lon - 360 : lon, lat: lat, size: size)
            if first { nightPath.move(to: CGPoint(x: q.x, y: q.y)); first = false } else { nightPath.addLine(to: CGPoint(x: q.x, y: q.y)) }
        }
        let poleY = decl > 0 ? Double(size.height) : 0
        nightPath.addLine(to: CGPoint(x: Double(size.width), y: poleY))
        nightPath.addLine(to: CGPoint(x: 0, y: poleY))
        nightPath.closeSubpath()
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color.white.opacity(0.03)))
        ctx.fill(nightPath, with: .color(Color.black.opacity(0.5)))

        let route = vectorRoute(size: size)
        drawRoute(ctx: &ctx, route: route, now: now, accent: actCol)
        drawStageVignette(ctx: &ctx, size: size)
        drawHeadingTape(ctx: &ctx, size: size, col: actCol)
        drawPinsAndATC(ctx: &ctx, size: size, route: route, now: now, accent: actCol, hoverLayer: false)
    }

    /// One parameter over both legs, by on-screen length, so the plane holds the same pace on a long
    /// approach and a short hop. Time eases at Mac, the front and the exit, so the plane slows through the
    /// layover instead of snapping around the corner.
    private struct FlightPath {
        let sample: (Double) -> RoutePoint
        /// Share of the route (by length) flown before the front; nil when there is one leg.
        let split: Double?
        /// Share of the flight time spent on the first leg.
        let timeSplit: Double?

        init?(_ route: RouteLegs) {
            func length(_ f: (Double) -> RoutePoint) -> Double {
                var total = 0.0, prev = f(0)
                for i in 1...24 { let q = f(Double(i) / 24); total += hypot(q.x - prev.x, q.y - prev.y); prev = q }
                return total
            }
            switch (route.leg1, route.leg2) {
            case let (l1?, l2?):
                let a = length(l1), b = length(l2)
                let r = a + b > 0 ? a / (a + b) : 0.5
                split = r
                // A hop a few pixels long would be over in a frame; give the landing a readable share.
                timeSplit = min(0.8, r)
                sample = { s in s < r ? l1(s / r) : l2(min(1, (s - r) / max(1e-6, 1 - r))) }
            case let (l?, nil), let (nil, l?):
                split = nil; timeSplit = nil; sample = l
            default:
                return nil
            }
        }

        var hopTime: Double? { timeSplit }

        /// Route position for a flight-time fraction.
        func position(at u: Double) -> Double {
            func ease(_ x: Double) -> Double { x - 0.55 * sin(2 * .pi * x) / (2 * .pi) }
            guard let r = split, let w = timeSplit else { return ease(u) }
            return u < w ? r * ease(u / w) : r + (1 - r) * ease((u - w) / (1 - w))
        }
    }

    /// The stretch just flown glows and fades back over about a second, like data that just went through.
    private func drawWake(ctx: inout GraphicsContext, path: FlightPath, u: Double, seconds: Double, accent: Color) {
        let steps = 60
        ctx.drawLayer { glow in
            for k in 0..<steps {
                let u0 = Double(k) / Double(steps), u1 = Double(k + 1) / Double(steps)
                guard u1 <= u else { break }
                let age = (u - u1) * seconds
                let a = exp(-age / 0.45)
                guard a > 0.03 else { continue }
                let p0 = path.sample(path.position(at: u0)), p1 = path.sample(path.position(at: u1))
                guard p0.z > 0, p1.z > 0 else { continue }
                var seg = Path()
                seg.move(to: CGPoint(x: p0.x, y: p0.y))
                seg.addLine(to: CGPoint(x: p1.x, y: p1.y))
                glow.stroke(seg, with: .color(accent.opacity(a * 0.2)), style: StrokeStyle(lineWidth: 7, lineCap: .round))
                glow.stroke(seg, with: .color(accent.opacity(a * 0.85)), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
            }
        }
    }

    /// The plane's silhouette, nose along +x, about 12 pt long.
    static let jetGlyph: Path = {
        var p = Path()
        p.move(to: CGPoint(x: 6.2, y: 0))
        p.addLine(to: CGPoint(x: -2.2, y: -1.3))
        p.addLine(to: CGPoint(x: -4.4, y: -4.4))
        p.addLine(to: CGPoint(x: -3.2, y: -1.0))
        p.addLine(to: CGPoint(x: -5.4, y: -0.6))
        p.addLine(to: CGPoint(x: -6.3, y: -2.1))
        p.addLine(to: CGPoint(x: -5.6, y: 0))
        p.addLine(to: CGPoint(x: -6.3, y: 2.1))
        p.addLine(to: CGPoint(x: -5.4, y: 0.6))
        p.addLine(to: CGPoint(x: -3.2, y: 1.0))
        p.addLine(to: CGPoint(x: -4.4, y: 4.4))
        p.addLine(to: CGPoint(x: -2.2, y: 1.3))
        p.closeSubpath()
        return p
    }()

    private func drawJetAndContrail(ctx: inout GraphicsContext, t: Double, accent: Color, sample: (Double) -> (x: Double, y: Double, z: Double)) {
        let tailSteps = 20
        let tailLen = 0.22
        for i in 0..<tailSteps {
            let f0 = Double(i) / Double(tailSteps), f1 = Double(i + 1) / Double(tailSteps)
            let t0 = t - (1 - f0) * tailLen, t1 = t - (1 - f1) * tailLen
            guard t0 >= 0 && t1 >= 0 else { continue }
            let p0 = sample(t0), p1 = sample(t1)
            guard p0.z > 0, p1.z > 0 else { continue }
            var seg = Path()
            seg.move(to: CGPoint(x: p0.x, y: p0.y))
            seg.addLine(to: CGPoint(x: p1.x, y: p1.y))
            ctx.stroke(seg, with: .color(.white.opacity(f1 * f1 * 0.78)), style: StrokeStyle(lineWidth: 0.8 + f1 * 1.6, lineCap: .round))
        }
        let cur = sample(t), nxt = sample(min(1, t + 0.018)), prv = sample(max(0, t - 0.018))
        guard cur.z > 0 else { return }
        let ang = atan2(nxt.y - cur.y, nxt.x - cur.x)
        // Bank into the turn: the sharper the heading change, the more the wings foreshorten.
        var turn = ang - atan2(cur.y - prv.y, cur.x - prv.x)
        if turn > .pi { turn -= 2 * .pi } else if turn < -.pi { turn += 2 * .pi }
        let bank = max(-0.6, min(0.6, turn * 9))
        let wingScale = 1 - abs(bank) * 0.45
        let glyph = Self.jetGlyph
        // Shadow on the surface below, offset as if lit from the top left.
        // No blur filters: they are rasterised on the CPU every frame. A soft-edged shadow and halo are
        // drawn as plain shapes instead.
        ctx.drawLayer { shadow in
            shadow.translateBy(x: cur.x + 3, y: cur.y + 7)
            shadow.rotate(by: .radians(ang))
            shadow.scaleBy(x: 0.9, y: wingScale * 0.9)
            shadow.fill(glyph, with: .color(.black.opacity(0.3)))
        }
        ctx.fill(Path(ellipseIn: CGRect(x: cur.x - 9, y: cur.y - 9, width: 18, height: 18)),
                 with: .radialGradient(Gradient(colors: [accent.opacity(0.45), .clear]), center: CGPoint(x: cur.x, y: cur.y), startRadius: 0, endRadius: 9))
        ctx.drawLayer { jetLayer in
            jetLayer.translateBy(x: cur.x, y: cur.y)
            jetLayer.rotate(by: .radians(ang))
            jetLayer.scaleBy(x: 1.15, y: 1.15 * wingScale)
            jetLayer.fill(glyph, with: .color(.white))
        }
    }

    /// Rotating ATC Radar Sector Sweep centered on exit airport during takeoff check or manual recheck ping!
    private func drawRadarSweep(ctx: inout GraphicsContext, pt: (x: Double, y: Double, z: Double), now: TimeInterval, col: Color) {
        guard motion else { return }
        let pingElapsed = now - cam.pingStart
        let showPingSweep = pingElapsed >= 0 && pingElapsed < 1.5
        guard isStarting || showPingSweep else { return }
        let alpha = isStarting ? 0.82 : max(0, 1 - pingElapsed / 1.5)
        let sweepR: Double = 46
        let startAng = (now * 3.4).truncatingRemainder(dividingBy: .pi * 2)
        let wedgeSpan = 0.85
        var wedge = Path()
        wedge.move(to: CGPoint(x: pt.x, y: pt.y))
        wedge.addArc(center: CGPoint(x: pt.x, y: pt.y), radius: sweepR, startAngle: .radians(startAng - wedgeSpan), endAngle: .radians(startAng), clockwise: false)
        wedge.closeSubpath()
        ctx.fill(wedge, with: .radialGradient(Gradient(colors: [col.opacity(0.32 * alpha), .clear]), center: CGPoint(x: pt.x, y: pt.y), startRadius: 2, endRadius: sweepR))
        var ray = Path()
        ray.move(to: CGPoint(x: pt.x, y: pt.y))
        ray.addLine(to: CGPoint(x: pt.x + cos(startAng) * sweepR, y: pt.y + sin(startAng) * sweepR))
        ctx.stroke(ray, with: .color(col.opacity(0.75 * alpha)), lineWidth: 1.1)
    }

    private func drawDualBeacon(ctx: inout GraphicsContext, pt: (x: Double, y: Double, z: Double), now: TimeInterval, col: Color) {
        // Pulses briefly after a lock-in or recheck; still otherwise (a fault gets one alarm ring instead).
        let pingElapsed = now - cam.pingStart
        guard phase != "PAUSED" && motion, !isEmergency, pingElapsed < Self.flightDuration || hoveringGlobe else { return }
        if isGuarded && pingElapsed >= 0 && pingElapsed < 1.9 {
            // Sticker-free concentric lock-in sonar ripple expanding cleanly from the landing exit pin.
            for k in 0..<2 {
                let t = pingElapsed - Double(k) * 0.28
                guard t >= 0, t < 1.45 else { continue }
                let sp = t / 1.45
                let eased = 1.0 - (1.0 - sp) * (1.0 - sp)
                let r = 6.0 + eased * 38.0
                let rect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
                ctx.stroke(Path(ellipseIn: rect), with: .color(col.opacity((1.0 - sp) * 0.62)), lineWidth: k == 0 ? 1.4 : 1.0)
            }
            return
        }
        let speed = 0.44
        for k in 0..<2 {
            let sp = (now * speed + Double(k) * 0.48).truncatingRemainder(dividingBy: 1.0)
            let r = 4.0 + sp * 18.0
            let rect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
            ctx.stroke(Path(ellipseIn: rect), with: .color(col.opacity((1 - sp) * 0.48)), lineWidth: 1.0)
        }
    }

    private func drawHeadingTape(ctx: inout GraphicsContext, size: CGSize, col: Color) {
        let baseY = Double(size.height) - 29.5
        let centerX = Double(size.width) * 0.5
        let headingDeg = ((cam.camLon.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        let pxPerDeg = 2.4

        ctx.drawLayer { tape in
            tape.clip(to: Path(CGRect(x: 24, y: baseY - 16, width: Double(size.width) - 48, height: 22)))
            var line = Path()
            line.move(to: CGPoint(x: 24, y: baseY))
            line.addLine(to: CGPoint(x: Double(size.width) - 24, y: baseY))
            tape.stroke(line, with: .color(.white.opacity(0.08)), lineWidth: 0.6)

            let startDeg = Int(floor(headingDeg - 82))
            let endDeg = Int(ceil(headingDeg + 82))
            for d in startDeg...endDeg where d % 5 == 0 {
                let x = centerX + (Double(d) - headingDeg) * pxPerDeg
                let fade = max(0, 1 - abs(x - centerX) / (Double(size.width) * 0.44))
                let norm = ((d % 360) + 360) % 360
                let major = norm % 30 == 0
                let mid = norm % 15 == 0
                var tick = Path()
                tick.move(to: CGPoint(x: x, y: baseY))
                tick.addLine(to: CGPoint(x: x, y: baseY - (major ? 5.5 : (mid ? 3.5 : 2.0))))
                tape.stroke(tick, with: .color(Color(red: 0.86, green: 0.92, blue: 1.0).opacity((major ? 0.28 : (mid ? 0.16 : 0.08)) * fade)), lineWidth: major ? 0.9 : 0.6)
                if major {
                    // Ticks are longitudes of the meridians under the view.
                    let lon = norm > 180 ? norm - 360 : norm
                    let lbl = lon == 0 || abs(lon) == 180 ? "\(abs(lon))°" : "\(abs(lon))°\(lon > 0 ? "E" : "W")"
                    let txt = Text(lbl).font(.system(size: 7.5, weight: .semibold, design: .monospaced)).foregroundStyle(Color(red: 0.86, green: 0.92, blue: 1.0).opacity(0.32 * fade))
                    tape.draw(txt, at: CGPoint(x: x, y: baseY - 10))
                }
            }
            var tri = Path()
            tri.move(to: CGPoint(x: centerX, y: baseY + 1))
            tri.addLine(to: CGPoint(x: centerX - 3, y: baseY + 4.5))
            tri.addLine(to: CGPoint(x: centerX + 3, y: baseY + 4.5))
            tri.closeSubpath()
            tape.fill(tri, with: .color(col.opacity(0.75)))
        }

        // Real readouts optically centered between the compass pointer and the boarding pass top edge.
        let metaY = Double(size.height) - 14.0
        let lonNorm = ((cam.camLon + 540).truncatingRemainder(dividingBy: 360)) - 180
        let leftStr = mapMode == "vector" ? "平面地图" : String(format: "经度 %.0f°%@", abs(lonNorm), lonNorm >= 0 ? "E" : "W")
        let rightStr = exit.map { "落地 · \($0.chineseName)" } ?? "落地位置未知"
        let metaCol = Color(red: 0.88, green: 0.92, blue: 0.99).opacity(0.42)
        ctx.draw(Text(leftStr).font(.system(size: 9, weight: .semibold)).monospacedDigit().tracking(0.6).foregroundStyle(metaCol), at: CGPoint(x: 16, y: metaY), anchor: .leading)
        ctx.draw(Text(rightStr).font(.system(size: 9, weight: .semibold)).tracking(0.6).foregroundStyle(metaCol), at: CGPoint(x: Double(size.width) - 16, y: metaY), anchor: .trailing)
    }

    /// Pins in two layers. `hoverLayer: false` draws the dots and their labels on the globe, which only
    /// redraws when the camera moves (text is costly to lay out every frame). `hoverLayer: true` draws what
    /// moves on the light layer: the rings, and the hovered pin's reticle and callout.
    private func drawPinsAndATC(ctx: inout GraphicsContext, size: CGSize, route: RouteLegs, now: TimeInterval, accent: Color, hoverLayer: Bool) {
        let ptMac = route.mac
        let offscreen = CGPoint(x: -9999, y: -9999)
        cam.lastMacPt = CGPoint(x: ptMac.x, y: ptMac.y)
        cam.lastHop1Pt = route.pt1.map { CGPoint(x: $0.x, y: $0.y) } ?? offscreen
        cam.lastHop2Pt = route.pt2.map { CGPoint(x: $0.x, y: $0.y) } ?? offscreen

        // Ring opening around a pin the user tapped.
        let focusElapsed = now - cam.focusStart
        if hoverLayer, motion, let id = cam.focusID, focusElapsed >= 0, focusElapsed < 1.1 {
            let pt = id == "h1" ? route.pt1 : route.pt2
            if let pt, pt.z > 0 {
                let p = focusElapsed / 1.1
                let r = 6 + p * 46
                ctx.stroke(Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)), with: .color(accent.opacity((1 - p) * 0.9)), lineWidth: 1.6)
            }
        }
        // A single red ring when protection trips.
        let alarmElapsed = now - cam.alarmStart
        if hoverLayer, motion, let end = route.pt2 ?? route.pt1, end.z > 0, alarmElapsed >= 0, alarmElapsed < 0.9 {
            let p = alarmElapsed / 0.9
            let r = 6 + p * 120
            ctx.stroke(Path(ellipseIn: CGRect(x: end.x - r, y: end.y - r, width: r * 2, height: r * 2)), with: .color(theme.danger.opacity((1 - p) * 0.9)), lineWidth: 2.0)
        }
        let pingElapsed = now - cam.pingStart
        if hoverLayer, let pt2 = route.pt2 ?? route.pt1, pt2.z > 0, pingElapsed >= 0 && pingElapsed < 0.85 {
            let p = pingElapsed / 0.85
            let r = p * 170
            ctx.stroke(Path(ellipseIn: CGRect(x: pt2.x - r, y: pt2.y - r, width: r * 2, height: r * 2)), with: .color(accent.opacity((1 - p) * 0.82)), lineWidth: 1.4)
        }

        // Hover callouts: one short line, role · network · country.
        let origin = GuardGeoEngine.localOrigin()
        var nodes: [(id: String, p: RoutePoint, code: String, ox: Double, oy: Double, tag: String, col: Color, big: Bool)] = [
            ("mac", ptMac, "本机", 0, -12, origin.map { "本机 · \($0.city)" } ?? "本机", .white.opacity(0.88), false),
        ]
        func tag(_ role: String, _ code: String, _ g: GeoCountryInfo) -> String {
            code == g.iso ? "\(role) · \(g.chineseName)" : "\(role) · \(code) · \(g.chineseName)"
        }
        if let pt1 = route.pt1, let entry {
            let code = entryNetwork.map { GuardGeoEngine.ownerShortName($0.organization) } ?? entry.iso
            nodes.append(("h1", pt1, code, -2, 13, tag("前置", code, entry), .white.opacity(0.92), false))
        }
        if let pt2 = route.pt2, let exit {
            let code = exitNetwork.map { GuardGeoEngine.ownerShortName($0.organization) } ?? exit.iso
            nodes.append(("h2", pt2, code, 0, 14, tag("落地", code, exit), accent, true))
        }

        var hovered: (id: String, p: RoutePoint, code: String, ox: Double, oy: Double, tag: String, col: Color, big: Bool)? = nil
        for nd in nodes {
            guard nd.p.z > -0.05 else { continue }
            let isH: Bool
            if let hp = cam.hoverPoint {
                isH = hypot(Double(hp.x) - nd.p.x, Double(hp.y) - nd.p.y) < 26
            } else { isH = false }
            if isH { hovered = nd }
            guard hoverLayer ? isH : true else { continue }

            // On the light layer only the hovered pin is redrawn, a little larger.
            let outerR = nd.big ? 4.8 : 3.4
            let innerR = (nd.big ? 2.9 : 2.1) * (hoverLayer ? 1.24 : 1.0)
            ctx.fill(Path(ellipseIn: CGRect(x: nd.p.x - outerR, y: nd.p.y - outerR, width: outerR * 2, height: outerR * 2)), with: .color(theme.night))
            ctx.fill(Path(ellipseIn: CGRect(x: nd.p.x - innerR, y: nd.p.y - innerR, width: innerR * 2, height: innerR * 2)), with: .color(nd.col))
            guard !hoverLayer else { continue }

            let lbl = Text(nd.code)
                .font(.system(size: nd.big ? 9.5 : 8.0, weight: .bold, design: .monospaced))
                .foregroundStyle(nd.big ? accent : .white.opacity(0.72))
            ctx.draw(lbl, at: CGPoint(x: nd.p.x + nd.ox, y: nd.p.y + nd.oy))
        }
        guard hoverLayer else { return }

        if let h = hovered {
            if cam.reticleTarget != h.id { cam.reticleTarget = h.id; cam.reticleOpen = 0 }
            cam.reticleOpen += (1.0 - cam.reticleOpen) * 0.28
            let nx = h.p.x, ny = h.p.y
            let half = 13.0 - cam.reticleOpen * 4.5
            let len = 3.5
            let corners: [(Double, Double)] = [(-1,-1),(1,-1),(1,1),(-1,1)]
            var rp = Path()
            for (sx, sy) in corners {
                rp.move(to: CGPoint(x: nx + sx * half, y: ny + sy * (half - len)))
                rp.addLine(to: CGPoint(x: nx + sx * half, y: ny + sy * half))
                rp.addLine(to: CGPoint(x: nx + sx * (half - len), y: ny + sy * half))
            }
            ctx.stroke(rp, with: .color(h.col.opacity(cam.reticleOpen)), lineWidth: 1.1)

            // 45° ATC Leader Callout
            let dirX: Double = nx > Double(size.width) * 0.56 ? -1 : 1
            let ex = nx + dirX * 18, ey = max(50, ny - 18)
            var lp = Path()
            lp.move(to: CGPoint(x: nx + dirX * half, y: ny - half))
            lp.addLine(to: CGPoint(x: ex, y: ey))
            lp.addLine(to: CGPoint(x: ex + dirX * 8, y: ey))
            ctx.stroke(lp, with: .color(h.col.opacity(cam.reticleOpen)), lineWidth: 0.9)

            let resolved = ctx.resolve(Text(h.tag).font(.system(size: 8.5, weight: .semibold, design: .monospaced)).foregroundStyle(.white))
            let tSize = resolved.measure(in: CGSize(width: 220, height: 22))
            let bw = tSize.width + 12, bh: Double = 18
            let bx = dirX > 0 ? ex + 8 : ex - 8 - bw
            let boxRect = CGRect(x: bx, y: ey - bh / 2, width: bw, height: bh)
            let boxPath = Path(roundedRect: boxRect, cornerRadius: 5)
            ctx.fill(boxPath, with: .color(Color(red: 0.04, green: 0.055, blue: 0.085).opacity(0.94 * cam.reticleOpen)))
            ctx.stroke(boxPath, with: .color(.white.opacity(0.22 * cam.reticleOpen)), lineWidth: 0.75)
            ctx.draw(resolved, at: CGPoint(x: boxRect.midX, y: boxRect.midY))
        } else {
            cam.reticleTarget = nil
            cam.reticleOpen = 0
        }
    }
}

// MARK: - Boarding Pass Telemetry, Tactile Cockpit Key & Master Switch

/// IPv4 row with in-place Copy -> Checkmark spring morph, diagonal shimmer sweep, and animated frosted privacy veil.
struct FlightDeckIPRow: View {
    let ip: String?
    @Binding var privacyMode: Bool
    let onCopy: () -> Void

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var copied = false
    @GuardViewState private var hovered = false
    @GuardViewState private var copyCount = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text("固定出口 IP")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.44))
                Button {
                    GuardHaptics.levelChange()
                    GuardSoundEngine.flap()
                    withAnimation(motion ? GuardTokens.snappy : nil) { privacyMode.toggle() }
                } label: {
                    PrivacyEyeGlyph(hidden: privacyMode)
                        .foregroundStyle(.white.opacity(0.58))
                }
                .buttonStyle(.plain)
                .help(privacyMode ? "恢复显示出口 IP (⌥⌘P)" : "开启隐私遮罩 (⌥⌘P)")
            }

            Button {
                guard let ip, !ip.isEmpty else { return }
                GuardHaptics.confirm()
                GuardSoundEngine.copyConfirm()
                onCopy()
                withAnimation(motion ? GuardTokens.snappy : nil) { copied = true }
                if !privacyMode { copyCount += 1 }
                Task {
                    try? await Task.sleep(nanoseconds: 1_550_000_000)
                    withAnimation(motion ? GuardTokens.snappy : nil) { copied = false }
                }
            } label: {
                HStack(spacing: 6) {
                    if let ip {
                        // Flap-board digits: privacy flips them all to • at once (nothing lingers); turning it
                        // off reveals them one by one; a copy re-flips the address as confirmation.
                        SolariFlapCode(
                            code: privacyMode ? String(ip.map { $0 == "." ? "." : "•" }) : ip,
                            fontSize: 14.5,
                            weight: .semibold,
                            replay: copyCount,
                            parallel: privacyMode
                        )
                        .opacity(privacyMode ? 0.7 : 1)
                    } else {
                        Text("未确认")
                            .font(.system(size: 14.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.42))
                    }

                    if ip != nil {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(copied ? theme.accent : .white.opacity(hovered ? 0.85 : 0.36))
                            .contentTransition(motion ? .symbolEffect(.replace) : .identity)
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(hovered ? Color.white.opacity(0.05) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(ip == nil)
            .onHover { hovered = $0 }
            .help(ip != nil ? "点击原位复制固定出口 IPv4" : "启用或检查配置后锁定固定出口")
        }
    }
}

/// Tactile Cockpit Overhead Switch with 2-stage press depression and center-out LED bar expansion.
struct CockpitAwakeKey: View {
    let isOn: Bool
    let isGuarded: Bool
    let disabled: Bool
    let action: () -> Void

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hovered = false

    var body: some View {
        let lit = isOn && isGuarded
        let ledColor: Color = lit ? theme.accent : (isOn ? Color.white.opacity(0.76) : .clear)
        let topGrad: Color = lit ? theme.accent.opacity(0.16) : (isOn ? Color.white.opacity(0.10) : Color.white.opacity(hovered ? 0.09 : 0.055))
        let botGrad: Color = lit ? theme.accent.opacity(0.06) : Color.white.opacity(0.025)
        let borderCol: Color = lit ? theme.accent.opacity(0.44) : (isOn ? Color.white.opacity(0.24) : Color.white.opacity(hovered ? 0.22 : 0.11))

        Button {
            GuardHaptics.levelChange()
            GuardSoundEngine.toggle(on: !isOn)
            action()
        } label: {
            HStack(spacing: 6) {
                // Sun when the Mac stays awake, moon when it may sleep: the glyph turns over as it switches.
                Image(systemName: isOn ? "sun.max.fill" : "moon.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isOn ? ledColor : .white.opacity(0.45))
                    .shadow(color: lit ? theme.accent.opacity(0.95) : .clear, radius: 5)
                    .contentTransition(motion ? .symbolEffect(.replace) : .identity)
                    .rotationEffect(.degrees(isOn && motion ? 360 : 0))
                    .animation(motion ? GuardTokens.smooth : nil, value: isOn)
                Text("防休眠")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isOn ? .white.opacity(lit ? 0.96 : 0.84) : .white.opacity(hovered ? 0.88 : 0.56))
            }
            .padding(.horizontal, 9.5)
            .padding(.vertical, 6)
            .background(
                LinearGradient(colors: [topGrad, botGrad], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(borderCol, lineWidth: 0.85)
            )
            .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
        }
        .buttonStyle(CockpitKeyPressStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.48 : 1)
        .animation(motion ? GuardTokens.snappy : nil, value: isOn)
        .onHover { hovered = $0 }
        .help(isOn ? (isGuarded ? "保护中防空闲休眠已生效" : "已预设防空闲休眠（启用保护后生效）") : "点击开启保护期间防系统空闲休眠")
    }
}

struct CockpitKeyPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .offset(y: configuration.isPressed ? 1 : 0)
            .pressFeedback(configuration.isPressed)
    }
}

/// Flight Deck v3 Master Switch: Porcelain/Gold/Cobalt Takeoff CTA + Weighted 0.55s Hold-to-Release with Tension Micro-Tremor.
struct FlightDeckMasterSwitch: View {
    let phase: String
    let isStarting: Bool
    let busy: Bool
    let canArm: Bool
    let canPause: Bool
    let connected: Bool
    let startTitle: String
    let onArm: () -> Void
    let onPause: () -> Void
    let onReconnect: () -> Void
    /// 0…1 while the pause stub is being slid (drives the perforation tear and the route retracting).
    var onReleaseProgress: ((CGFloat) -> Void)? = nil
    /// A pause request is in flight.
    var pausing = false

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var shakeTrigger = 0
    @GuardViewState private var hovered = false
    @GuardViewState private var hoverX: CGFloat = 0.5
    @GuardViewState private var hoverSheenX: CGFloat = -1.2
    @GuardViewState private var releaseBurst = false

    private var isGuarded: Bool { phase == "GUARDED" }
    private var isEmergency: Bool { ["BLOCKED", "COOLDOWN", "ERROR", "UNAVAILABLE"].contains(phase) }
    private var isPausedOrLocked: Bool { ["PAUSED", "ORDINARY_LOCKED"].contains(phase) }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack {
                if !connected {
                    buttonBody(
                        fill: AnyShapeStyle(Color.white.opacity(hovered ? 0.11 : 0.07)),
                        stroke: Color.white.opacity(0.16),
                        textColor: .white.opacity(0.92),
                        title: "重新连接本机后台",
                        shadowColor: .clear
                    )
                    .onTapGesture {
                        onReconnect()
                    }
                } else if isStarting {
                    // Atomic fail-closed startup verification (daemon executes arm() transactionally); show clean live status without a false cancel affordance.
                    buttonBody(
                        fill: AnyShapeStyle(theme.accent.opacity(0.12)),
                        stroke: theme.accent.opacity(0.38),
                        textColor: .white.opacity(0.92),
                        title: "正在检查线路与隔离…",
                        shadowColor: .clear,
                        showSpinner: true
                    )
                } else if isPausedOrLocked {
                    let enabled = canArm && !busy
                    Button {
                        guard enabled else {
                            // Like a rejected password on the Mac: a short shake + muted reject cue instead of silence.
                            GuardHaptics.reject()
                            GuardSoundEngine.reject()
                            if motion { shakeTrigger += 1 }
                            return
                        }
                        GuardHaptics.confirm()
                        GuardSoundEngine.tick()
                        onArm()
                    } label: {
                        buttonBody(
                            fill: enabled
                                ? AnyShapeStyle(LinearGradient(colors: theme.ctaGradient.map { $0.opacity(hovered ? 1.0 : 0.94) }, startPoint: .top, endPoint: .bottom))
                                : AnyShapeStyle(Color.white.opacity(0.08)),
                            stroke: enabled ? Color.white.opacity(hovered ? 0.50 : 0.34) : Color.white.opacity(0.08),
                            textColor: enabled ? theme.ctaText : .white.opacity(0.38),
                            title: startTitle,
                            shadowColor: enabled ? theme.accent.opacity(hovered ? 0.38 : 0.16) : .clear,
                            shadowRadius: hovered ? 16 : 9,
                            magneticX: hovered ? hoverX * w : nil
                        )
                    }
                    .buttonStyle(CockpitKeyPressStyle())
                    .disabled(busy)
                    .animation(motion ? GuardTokens.tap : nil, value: hovered)
                    // After a pause, the held orange slide gives way to this button growing into place.
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                    .keyframeAnimator(initialValue: 0.0, trigger: shakeTrigger) { content, x in
                        content.offset(x: x)
                    } keyframes: { _ in
                        KeyframeTrack {
                            CubicKeyframe(-7, duration: 0.06)
                            CubicKeyframe(6, duration: 0.07)
                            CubicKeyframe(-4, duration: 0.07)
                            CubicKeyframe(2, duration: 0.06)
                            CubicKeyframe(0, duration: 0.06)
                        }
                    }
                } else if isGuarded {
                    SlideToPause(height: 46, onProgress: { onReleaseProgress?($0) }, pausing: pausing, action: onPause)
                        .disabled(!canPause || busy)
                        .transition(.opacity)
                } else {
                    // Checking / Sleep Hold / Emergency Cooldown
                    let title: String = {
                        if isStarting { return "正在检查线路与隔离…" }
                        if phase == "SLEEP_HOLD" { return "暂停保护并解冻应用" }
                        return "暂停保护"
                    }()
                    Button {
                        onPause()
                    } label: {
                        buttonBody(
                            fill: AnyShapeStyle(isEmergency ? theme.danger.opacity(0.22) : Color.white.opacity(0.075)),
                            stroke: isEmergency ? theme.danger.opacity(0.55) : Color.white.opacity(0.14),
                            textColor: isEmergency ? Color(red: 1.0, green: 0.84, blue: 0.86) : .white.opacity(0.90),
                            title: title,
                            shadowColor: .clear,
                            showSpinner: isStarting
                        )
                    }
                    .buttonStyle(CockpitKeyPressStyle())
                    .disabled(!canPause || busy)
                }
            }
            .animation(motion ? GuardTokens.smooth : nil, value: phase)
            .overlay {
                if releaseBurst && motion {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .stroke(Color.orange.opacity(0.0), lineWidth: 2.0)
                        .scaleEffect(1.06)
                        .allowsHitTesting(false)
                }
            }
            .onContinuousHover { hp in
                switch hp {
                case .active(let pt):
                    if !hovered && motion {
                        hoverSheenX = -1.2
                        withAnimation(.easeOut(duration: 0.62)) { hoverSheenX = 1.45 }
                    }
                    hovered = true
                    hoverX = max(0, min(1, pt.x / max(1, w)))
                case .ended:
                    hovered = false
                }
            }
        }
        .frame(height: 46)
    }

    private func buttonBody(fill: AnyShapeStyle, stroke: Color, textColor: Color, title: String, shadowColor: Color, shadowRadius: CGFloat = 14, magneticX: CGFloat? = nil, showSpinner: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return ZStack {
            shape.fill(fill)
            if let mx = magneticX {
                RadialGradient(
                    colors: [Color.white.opacity(0.28), .clear],
                    center: UnitPoint(x: mx / 360.0, y: 0),
                    startRadius: 2,
                    endRadius: 95
                )
                .clipShape(shape)
                .allowsHitTesting(false)

                if motion {
                    GeometryReader { geo in
                        LinearGradient(
                            colors: [.clear, Color.white.opacity(0.24), .clear],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .frame(width: geo.size.width * 0.36)
                        .offset(x: geo.size.width * hoverSheenX)
                    }
                    .clipShape(shape)
                    .allowsHitTesting(false)
                }
            }
            HStack(spacing: 8) {
                if showSpinner {
                    LiveSignalBarsGlyph(active: true, emergency: false)
                }
                Text(title)
                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                    .tracking(0.4)
                    .foregroundStyle(textColor)
            }
        }
        .frame(height: 46)
        .overlay(
            shape.strokeBorder(stroke, lineWidth: 0.9)
        )
        .shadow(color: shadowColor, radius: shadowRadius, y: 4)
    }
}

/// Cryptographic Verified Exit Hero Card (Apple Wallet / Family / Stripe Identity craft — replaces tilted customs stamp).
struct VerifiedExitSealCard: View {
    let geo: GeoCountryInfo?
    let ip: String
    var onCopy: (() -> Void)? = nil

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var locked = false
    @GuardViewState private var shockwave = false
    @GuardViewState private var sheenX: CGFloat = -1.2
    @GuardViewState private var copied = false

    private var medallionView: some View {
        ZStack {
            // One-shot radial sonar lock-in wave
            if motion {
                Circle()
                    .stroke(theme.accent.opacity(shockwave ? 0.0 : 0.72), lineWidth: 1.5)
                    .frame(width: shockwave ? 66 : 36, height: shockwave ? 66 : 36)
                    .allowsHitTesting(false)
            }
            // Outer subtle halo ring
            Circle()
                .fill(theme.accent.opacity(0.11))
                .frame(width: 46, height: 46)
                .overlay(
                    Circle().strokeBorder(theme.accent.opacity(locked ? 0.55 : 0.18), lineWidth: 1.0)
                )
            // Inner badge disc + path-trimmed checkmark
            Circle()
                .fill(
                    LinearGradient(
                        colors: [theme.accent.opacity(0.28), theme.accent.opacity(0.12)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 32, height: 32)
            AnimatedCheckGlyph(drawn: locked)
                .stroke(theme.accent, style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                .frame(width: 14, height: 14)
                .shadow(color: theme.accent.opacity(0.75), radius: 5)
        }
        .frame(width: 48, height: 48)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        HStack(spacing: 14) {
            medallionView

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("出口已确认")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .tracking(1.1)
                        .foregroundStyle(theme.accent.opacity(0.90))
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        if let geo { CountryFlagBadge(iso: geo.iso, width: 13, height: 9) }
                        Text(geo.map { "\($0.iso) · \($0.chineseName)" } ?? "位置未知")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.86))
                    }
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(Color.white.opacity(0.07), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6))
                }

                Button {
                    guard let onCopy else { return }
                    onCopy()
                    withAnimation(motion ? GuardTokens.snappy : nil) { copied = true }
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        withAnimation(motion ? GuardTokens.snappy : nil) { copied = false }
                    }
                } label: {
                    HStack(spacing: 7) {
                        Text(ip)
                            .font(.system(size: 20, weight: .bold, design: .monospaced))
                            .tracking(0.4)
                            .foregroundStyle(.white.opacity(0.97))
                            .shadow(color: theme.accent.opacity(0.28), radius: 8)
                        if onCopy != nil {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(copied ? theme.accent : .white.opacity(0.38))
                                .contentTransition(motion ? .symbolEffect(.replace) : .identity)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("点击复制固定出口 IP")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape.fill(
                LinearGradient(
                    colors: [theme.passTop, theme.passBottom],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                RadialGradient(
                    colors: [theme.accent.opacity(0.16), .clear],
                    center: UnitPoint(x: 0.14, y: 0.5),
                    startRadius: 4,
                    endRadius: 150
                )
                .clipShape(shape)
            )
        }
        .overlay {
            if motion {
                GeometryReader { geo in
                    LinearGradient(
                        colors: [.clear, Color.white.opacity(0.16), theme.accent.opacity(0.22), .clear],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .frame(width: geo.size.width * 0.45)
                    .offset(x: geo.size.width * sheenX)
                }
                .clipShape(shape)
                .allowsHitTesting(false)
            }
        }
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [theme.accent.opacity(0.55), Color.white.opacity(0.14), theme.accent.opacity(0.22)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 1.0
            )
        )
        .shadow(color: theme.accent.opacity(0.12), radius: 14, y: 4)
        .scaleEffect(locked ? 1.0 : 0.96)
        .opacity(locked ? 1.0 : 0.0)
        .onAppear {
            guard motion else { locked = true; return }
            withAnimation(GuardTokens.smooth) {
                locked = true
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 90_000_000)
                withAnimation(.easeOut(duration: 0.68)) {
                    shockwave = true
                    sheenX = 1.45
                }
                GuardHaptics.confirm()
            }
        }
    }
}

/// Interactive 3D-Tilt Holographic Titanium Hardware Card About View (Apple Card / poke-holo / Arc craft).
struct PassportAboutView: View {
    @ObservedObject var live: LiveStore
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hoverNorm = CGPoint(x: 0.5, y: 0.5)
    @GuardViewState private var cardHovered = false
    @GuardViewState private var hoveredISO: String? = nil
    @GuardViewState private var copiedSummary = false

    private struct VerifiedExitMedal: Identifiable {
        let id: String
        let iso: String
        let countryName: String
        let callsign: String?
        let ip: String?
    }

    private var verifiedMedals: [VerifiedExitMedal] {
        var result: [VerifiedExitMedal] = []
        var seen: Set<String> = []
        if let geo = live.exitGeo {
            let landingName = live.snapshot?.chain?.last ?? ""
            let tag = GuardGeoEngine.smartHopHeadline(iso: geo.iso, displayName: landingName, sameCountry: true)
            let callsign = (tag != geo.iso && tag != "--") ? tag : nil
            let key = "\(geo.iso)-\(live.snapshot?.expectedIP ?? "")"
            seen.insert(key)
            result.append(VerifiedExitMedal(id: geo.iso, iso: geo.iso, countryName: geo.chineseName, callsign: callsign, ip: live.snapshot?.expectedIP))
        }
        for preset in live.presets {
            guard let geo = GuardGeoEngine.locate(ip: preset.expectedIP) else { continue }
            let key = "\(geo.iso)-\(preset.expectedIP)"
            guard !seen.contains(key), !result.contains(where: { $0.id == geo.iso }) else { continue }
            seen.insert(key)
            let landingName = preset.chain.last ?? preset.name
            let tag = GuardGeoEngine.smartHopHeadline(iso: geo.iso, displayName: landingName, sameCountry: true)
            let callsign = (tag != geo.iso && tag != "--") ? tag : nil
            result.append(VerifiedExitMedal(id: geo.iso, iso: geo.iso, countryName: geo.chineseName, callsign: callsign, ip: preset.expectedIP))
        }
        return Array(result.prefix(6))
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.16.1"
    }

    private var revLabel: String {
        live.snapshot?.recoveryRevision.map { "REV \($0)" } ?? "REV --"
    }

    private var appIconImage: NSImage? {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        let installed = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/线路保护.app/Contents/Resources/AppIcon.icns")
        if let img = NSImage(contentsOf: installed) {
            return img
        }
        return NSApp?.applicationIconImage
    }

    var body: some View {
        VStack(spacing: 12) {
            hardwareIdentityCard
                .padding(.top, 4)

            bottomTelemetryStrip
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var hardwareIdentityCard: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let tiltX: Double = (cardHovered && motion) ? Double((0.5 - hoverNorm.y) * 12.0) : 0.0
        let tiltY: Double = (cardHovered && motion) ? Double((hoverNorm.x - 0.5) * 14.0) : 0.0

        VStack(alignment: .leading, spacing: 12) {
            // Top Row: Native macOS AppIcon (no redundant double border!) + Title + Spec Pill
            HStack(alignment: .center, spacing: 11) {
                if let nsImg = appIconImage {
                    Image(nsImage: nsImg)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 56, height: 56)
                        .shadow(color: theme.accent.opacity(0.22), radius: 10, y: 2)
                } else {
                    MorphingShieldGlyph(guarded: true, emergency: false, size: 34)
                        .frame(width: 52, height: 52)
                }

                VStack(alignment: .leading, spacing: 2.5) {
                    Text("线路保护")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white.opacity(0.96))
                    Text("ROUTEGUARD · v\(appVersion)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .tracking(0.7)
                        .foregroundStyle(theme.accent.opacity(0.92))
                    Text("固定双跳线路保护")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.48))
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 4) {
                    Text(revLabel)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.86))
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.08), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6))
                }
            }

            // Brushed metallic separator
            Rectangle()
                .fill(
                    LinearGradient(
                        colors: [.clear, Color.white.opacity(0.16), theme.accent.opacity(0.28), Color.white.opacity(0.12), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(height: 0.8)

            // Bottom Row: Single-line laser-engraved exit medal(s) left + clean monospaced IP right (zero stacked redundancy)
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 5) {
                    let single = verifiedMedals.count == 1
                    ForEach(verifiedMedals) { medal in
                        let isH = hoveredISO == medal.id
                        HStack(spacing: 4) {
                            CountryFlagBadge(iso: medal.iso, width: 14, height: 9.5)
                            Text(single ? (medal.callsign.map { "\(medal.iso) · \($0)" } ?? medal.iso) : medal.iso)
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.94))
                        }
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 4)
                        .background(theme.accent.opacity(isH ? 0.22 : 0.11), in: Capsule())
                        .overlay(Capsule().strokeBorder(theme.accent.opacity(isH ? 0.65 : 0.32), lineWidth: 0.75))
                        .scaleEffect(isH ? 1.05 : 1.0)
                        .animation(motion ? GuardTokens.tactile : nil, value: isH)
                        .onHover { inside in
                            if inside { hoveredISO = medal.id }
                            else if hoveredISO == medal.id { hoveredISO = nil }
                        }
                    }
                }
                Spacer(minLength: 6)
                if let activeMedal = verifiedMedals.first(where: { $0.id == hoveredISO }) ?? verifiedMedals.first {
                    HStack(spacing: 5) {
                        if verifiedMedals.count > 1 && hoveredISO != nil {
                            Text(activeMedal.countryName)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.68))
                        }
                        if let ip = activeMedal.ip, !ip.isEmpty {
                            Text(ip)
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.accent.opacity(0.92))
                        } else {
                            Text(activeMedal.countryName)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(theme.accent.opacity(0.92))
                        }
                    }
                    .lineLimit(1)
                    .transition(.opacity)
                }
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 14)
        .background {
            ZStack {
                LinearGradient(
                    colors: [theme.passTop, theme.night, theme.passBottom],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                // Subtle engraved orbital rings eliminating black dead space
                Canvas { ctx, size in
                    let center = CGPoint(x: size.width * 0.86, y: size.height * 0.56)
                    for r in stride(from: 28.0, through: 112.0, by: 28.0) {
                        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                        ctx.stroke(Path(ellipseIn: rect), with: .color(theme.accent.opacity(0.065)), lineWidth: 0.8)
                    }
                }
                // Brushed diagonal metallic sheen
                LinearGradient(
                    colors: [.clear, Color.white.opacity(0.055), .clear, theme.accent.opacity(0.09), .clear],
                    startPoint: UnitPoint(x: hoverNorm.x - 0.5, y: 0),
                    endPoint: UnitPoint(x: hoverNorm.x + 0.5, y: 1)
                )
                // Holographic foil cursor highlight
                if cardHovered {
                    RadialGradient(
                        colors: [theme.accent.opacity(0.24), Color.white.opacity(0.11), .clear],
                        center: UnitPoint(x: hoverNorm.x, y: hoverNorm.y),
                        startRadius: 4,
                        endRadius: 170
                    )
                }
            }
            .clipShape(shape)
        }
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(cardHovered ? 0.36 : 0.20),
                        theme.accent.opacity(cardHovered ? 0.48 : 0.22),
                        Color.white.opacity(0.08),
                    ],
                    startPoint: UnitPoint(x: hoverNorm.x, y: 0),
                    endPoint: UnitPoint(x: 1 - hoverNorm.x, y: 1)
                ),
                lineWidth: 1.0
            )
        )
        .shadow(color: .black.opacity(0.55), radius: 16, y: 8)
        .shadow(color: theme.accent.opacity(cardHovered ? 0.16 : 0.06), radius: 14, y: 2)
        .rotation3DEffect(.degrees(tiltX), axis: (x: 1, y: 0, z: 0), perspective: 0.55)
        .rotation3DEffect(.degrees(tiltY), axis: (x: 0, y: 1, z: 0), perspective: 0.55)
        .animation(motion ? GuardTokens.tactile : nil, value: hoverNorm)
        .animation(motion ? GuardTokens.snappy : nil, value: cardHovered)
        .contentShape(shape)
        .onContinuousHover { phase in
            switch phase {
            case .active(let pt):
                cardHovered = true
                hoverNorm = CGPoint(
                    x: max(0, min(1, pt.x / 360.0)),
                    y: max(0, min(1, pt.y / 160.0))
                )
            case .ended:
                cardHovered = false
                hoverNorm = CGPoint(x: 0.5, y: 0.5)
            }
        }
    }

    @ViewBuilder
    private var bottomTelemetryStrip: some View {
        GuardCard(padding: 11) {
            HStack(spacing: 10) {
                LiveSignalBarsGlyph(active: live.connected, emergency: !live.connected, animating: false)
                VStack(alignment: .leading, spacing: 1) {
                    Text(live.connected ? "后台服务运行中" : "本机后台未连接")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.90))
                    Text(live.connected ? "\(revLabel) · 保护已就绪" : "请检查系统 LaunchDaemon 状态")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                Button {
                    let summary = "RouteGuard v\(appVersion) · \(revLabel) · phase=\(live.phase) · checks=\(live.passedChecksCount)/\(live.totalChecksCount)"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(summary, forType: .string)
                    withAnimation(motion ? GuardTokens.snappy : nil) { copiedSummary = true }
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        withAnimation(motion ? GuardTokens.snappy : nil) { copiedSummary = false }
                    }
                } label: {
                    Label(copiedSummary ? "已复制" : "复制摘要", systemImage: copiedSummary ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.medium))
                }
                .buttonStyle(GlassSecondaryButtonStyle(compact: true))
            }
        }
    }
}

/// Miniature high-contrast live geodesic arc + encrypted packet stream for the 340pt Menu Bar Popover.
struct MiniFlightArcBanner: View {
    let active: Bool
    let emergency: Bool
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var visible = false

    var body: some View {
        let col: Color = emergency ? theme.danger : theme.accent
        let standbyArcCol = Color(red: 0.72, green: 0.84, blue: 0.98)
        let live = motion && visible
        VStack(spacing: 4) {
            TimelineView(.animation(minimumInterval: live ? (active ? (1.0 / 30.0) : (1.0 / 16.0)) : 2.0, paused: !live)) { tl in
                let now = tl.date.timeIntervalSinceReferenceDate
                let t = live && active ? (now * 0.46).truncatingRemainder(dividingBy: 1.0) : (active ? 0.62 : 0.5)
                let breath = live ? (0.65 + 0.35 * sin(now * 2.1)) : 0.85
                Canvas { ctx, size in
                    let w = Double(size.width), h = Double(size.height)
                    let a = CGPoint(x: 7, y: h - 5)
                    let b = CGPoint(x: w - 7, y: h - 5)
                    let c = CGPoint(x: w * 0.5, y: 1.5)
                    func q(_ u: Double) -> CGPoint {
                        let m = 1 - u
                        return CGPoint(x: m*m*a.x + 2*m*u*c.x + u*u*b.x, y: m*m*a.y + 2*m*u*c.y + u*u*b.y)
                    }

                    var base = Path()
                    base.move(to: a); base.addQuadCurve(to: b, control: c)
                    if active {
                        ctx.stroke(base, with: .color(col.opacity(0.24)), style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                        ctx.stroke(base, with: .color(col.opacity(0.85)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    } else {
                        ctx.stroke(
                            base,
                            with: .color(standbyArcCol.opacity(0.32 + 0.16 * breath)),
                            style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [3.2, 3.2])
                        )
                    }

                    // Glowing endpoints
                    ctx.fill(Path(ellipseIn: CGRect(x: a.x - 4.2, y: a.y - 4.2, width: 8.4, height: 8.4)), with: .color(.white.opacity(0.16)))
                    ctx.fill(Path(ellipseIn: CGRect(x: a.x - 2.1, y: a.y - 2.1, width: 4.2, height: 4.2)), with: .color(.white.opacity(0.92)))

                    let exitHaloCol = active || emergency ? col : standbyArcCol
                    ctx.fill(Path(ellipseIn: CGRect(x: b.x - 5.0, y: b.y - 5.0, width: 10.0, height: 10.0)), with: .color(exitHaloCol.opacity(0.24 * breath)))
                    ctx.fill(Path(ellipseIn: CGRect(x: b.x - 2.4, y: b.y - 2.4, width: 4.8, height: 4.8)), with: .color(exitHaloCol))

                    // Cruising chevron + contrail
                    let cur = q(t), nxt = q(min(1, t + 0.04))
                    let ang = atan2(nxt.y - cur.y, nxt.x - cur.x)
                    if active {
                        var trail = Path()
                        for i in 0...8 {
                            let tt = max(0, t - Double(8 - i) * 0.032)
                            let p = q(tt)
                            if i == 0 { trail.move(to: p) } else { trail.addLine(to: p) }
                        }
                        ctx.stroke(trail, with: .color(.white.opacity(0.68)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    }
                    ctx.drawLayer { jl in
                        jl.translateBy(x: cur.x, y: cur.y)
                        jl.rotate(by: .radians(ang))
                        var jp = Path()
                        jp.move(to: CGPoint(x: 4.8, y: 0))
                        jp.addLine(to: CGPoint(x: -2.6, y: -3.4))
                        jp.addLine(to: CGPoint(x: -1.1, y: 0))
                        jp.addLine(to: CGPoint(x: -2.6, y: 3.4))
                        jp.closeSubpath()
                        jl.fill(jp, with: .color(active ? .white : exitHaloCol.opacity(0.75 + 0.25 * breath)))
                    }
                }
            }
            .frame(width: 90, height: 20)
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }
}

/// One Switch × NotchNook × macOS Control Center tactile squircle button style for Menu Bar quick-control tiles.
struct MenuBarTileButtonStyle: ButtonStyle {
    var active: Bool = false
    var tint: Color = .teal
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        configuration.label
            .background {
                shape
                    .fill(active ? tint.opacity(hovered ? 0.16 : 0.12) : Color.white.opacity(hovered ? 0.075 : 0.045))
                    .overlay(
                        LinearGradient(
                            colors: [Color.white.opacity(hovered ? 0.09 : 0.05), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .clipShape(shape)
                    )
            }
            .overlay(
                shape.strokeBorder(
                    active ? tint.opacity(hovered ? 0.56 : 0.40) : Color.white.opacity(hovered ? 0.20 : 0.10),
                    lineWidth: active ? 0.95 : 0.75
                )
            )
            .shadow(color: active ? tint.opacity(0.14) : .clear, radius: 8, y: 2)
            .offset(y: hovered && !configuration.isPressed && motion ? -1.0 : 0)
            .pressFeedback(configuration.isPressed)
            .animation(motion ? GuardTokens.tap : nil, value: hovered)
            .onHover { hovered = $0 }
    }
}

/// Dato × Raycast refined Menu Bar footer action pill with icon + smooth hover tint.
struct MenuBarFooterPillStyle: ButtonStyle {
    var destructive: Bool = false
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let hoverBg: Color = destructive ? Color.red.opacity(0.16) : Color.white.opacity(0.09)
        configuration.label
            .foregroundStyle(
                hovered
                    ? (destructive ? Color(red: 1.0, green: 0.52, blue: 0.54) : Color.white.opacity(0.96))
                    : Color.white.opacity(0.62)
            )
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(hovered ? hoverBg : Color.clear, in: shape)
            .pressFeedback(configuration.isPressed, small: true)
            .animation(motion ? GuardTokens.tap : nil, value: hovered)
            .onHover { hovered = $0 }
    }
}

// MARK: - Craft v4 Motion Icons, Telemetry Matrix, Interactive Pulse Chart & Isolation Diagram

/// Vector checkmark whose stroke smoothly trims in from 0 -> 1 on reveal (Jakub Krehel / Family icon morph craft).
struct AnimatedCheckGlyph: Shape {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    init(drawn: Bool, lineWidth: CGFloat = 1.8) {
        self.progress = drawn ? 1.0 : 0.0
    }

    func path(in rect: CGRect) -> Path {
        var full = Path()
        full.move(to: CGPoint(x: rect.minX + rect.width * 0.14, y: rect.minY + rect.height * 0.54))
        full.addLine(to: CGPoint(x: rect.minX + rect.width * 0.42, y: rect.minY + rect.height * 0.82))
        full.addLine(to: CGPoint(x: rect.minX + rect.width * 0.88, y: rect.minY + rect.height * 0.22))
        return full.trimmedPath(from: 0, to: max(0.001, min(1.0, progress)))
    }
}

/// 4-bar fluid packet activity waveform equalizer for Menu Bar & Live Tunnel telemetry.
struct LiveSignalBarsGlyph: View {
    let active: Bool
    let emergency: Bool
    var tint: Color? = nil
    /// Moves only while something is actually in progress; lit-but-still when steady. Defaults to `active`.
    var animating: Bool? = nil
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion

    private var moving: Bool { motion && active && (animating ?? true) }

    private static let activeStaticHeights: [CGFloat] = [6.0, 11.0, 8.0, 10.0]
    private static let idleHeights: [CGFloat] = [3.5, 5.0, 4.0, 3.0]

    private func barHeight(index i: Int, time t: TimeInterval) -> CGFloat {
        guard active else { return Self.idleHeights[i] }
        guard moving else { return Self.activeStaticHeights[i] }
        let speed: Double = emergency ? 7.5 : 4.2
        let phase: Double = t * speed + Double(i) * 1.15
        return CGFloat(4.5 + 7.5 * (0.5 + 0.5 * sin(phase)))
    }

    var body: some View {
        let col: Color = tint ?? (emergency ? theme.danger : (active ? theme.accent : Color.white.opacity(0.32)))
        TimelineView(.animation(minimumInterval: moving ? (1.0 / 24.0) : 1.5, paused: !moving)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<4, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1.2, style: .continuous)
                        .fill(col.opacity(active ? 0.92 : 0.45))
                        .frame(width: 2.3, height: barHeight(index: i, time: t))
                }
            }
            .frame(height: 12, alignment: .bottom)
        }
    }
}

/// Custom vector shield emblem with animated specular sweep & active lock ring.
struct MorphingShieldGlyph: View {
    let guarded: Bool
    let emergency: Bool
    var size: CGFloat = 18
    var pulsing: Bool = false
    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var visible = false

    var body: some View {
        let col = emergency ? theme.danger : (guarded ? theme.accent : Color.white.opacity(0.45))
        let livePulse = guarded && motion && pulsing && visible
        ZStack {
            if livePulse {
                TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !livePulse)) { tl in
                    let p = CGFloat((tl.date.timeIntervalSinceReferenceDate * 0.55).truncatingRemainder(dividingBy: 1.0))
                    Circle()
                        .stroke(col.opacity(Double(1.0 - p) * 0.42), lineWidth: 1.0)
                        .frame(width: size * (0.95 + 0.55 * p), height: size * (0.95 + 0.55 * p))
                }
                .allowsHitTesting(false)
            }
            Image(systemName: emergency ? "exclamationmark.shield.fill" : (guarded ? "checkmark.shield.fill" : "shield"))
                .font(.system(size: size * 0.68, weight: .semibold))
                .foregroundStyle(col)
                .contentTransition(motion ? .symbolEffect(.replace) : .identity)
        }
        .frame(width: size * 1.3, height: size * 1.3)
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }
}

/// 24-cell interactive telemetry LED matrix (10 Route / 9 Isolation / 5 Browser) with sequential scan wave & hover inspect.
struct TelemetryMatrixCell: Identifiable {
    let id: String
    let label: String
    let groupTitle: String
    let groupShortTitle: String
    let groupIndex: Int
    let passed: Bool?
    /// When the backend finished this check; orders the light-up when new results arrive.
    var checkedAt: Double? = nil
}

struct TelemetryMatrixGrid: View {
    let cells: [TelemetryMatrixCell]
    let isScanning: Bool
    let isGuarded: Bool
    var onSelectGroup: ((Int) -> Void)? = nil

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hoveredID: String? = nil
    @GuardViewState private var appeared = false

    private var hoveredCell: TelemetryMatrixCell? {
        guard let hoveredID else { return nil }
        return cells.first { $0.id == hoveredID }
    }

    private func cellsInGroup(_ g: Int) -> [TelemetryMatrixCell] {
        cells.filter { $0.groupIndex == g }
    }

    @ViewBuilder
    private func matrixCellView(cell: TelemetryMatrixCell, globalIdx: Int, wavePos: Double, completionRank: Int) -> some View {
        let dist: Double = abs(Double(globalIdx) - wavePos)
        let scanBoost: Double = (isScanning && dist < 2.2) ? max(0.0, 1.0 - dist / 2.2) : 0.0
        let isHover: Bool = (hoveredID == cell.id)
        let baseColor: Color = cell.passed == false ? theme.danger : (cell.passed == true ? theme.accent : Color.white)
        let restingAlpha: Double = cell.passed != nil ? (isHover ? 1.0 : 0.82) : (isHover ? 0.22 : 0.075)
        let fillColor: Color = scanBoost > 0.68
            ? Color.white.opacity(0.92)
            : (scanBoost > 0.15 ? theme.accent.opacity(0.48 + 0.52 * scanBoost) : baseColor.opacity(restingAlpha))
        let strokeColor: Color = isHover
            ? Color.white.opacity(0.88)
            : (scanBoost > 0.25 ? Color.white.opacity(0.72) : (cell.passed != nil ? baseColor.opacity(0.42) : Color.white.opacity(0.24)))
        let strokeW: CGFloat = isHover ? 1.0 : 0.75
        let shadowColor: Color = (scanBoost > 0.2 || isHover) ? (cell.passed == false ? theme.danger : theme.accent).opacity(0.65) : .clear
        let scale: CGFloat = appeared ? (isHover ? 1.24 : CGFloat(1.0 + 0.12 * scanBoost)) : 0.72

        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
            .fill(fillColor)
            .frame(width: 22, height: 11)
            .overlay(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .strokeBorder(strokeColor, lineWidth: strokeW)
            )
            .shadow(color: shadowColor, radius: isHover ? 5 : 4)
            .scaleEffect(scale)
            .opacity(appeared ? 1.0 : 0.0)
            .animation(motion ? GuardTokens.tactile : nil, value: isHover)
            // New results light up one by one in the order the checks really finished.
            .animation(motion ? GuardTokens.snappy.delay(Double(completionRank) * 0.035) : nil, value: cell.passed)
            .animation(motion ? GuardTokens.snappy.delay(Double(completionRank) * 0.035) : nil, value: cell.checkedAt)
            .animation(motion ? GuardTokens.snappy.delay(Double(globalIdx) * 0.012) : nil, value: appeared)
            .onHover { inside in
                if inside {
                    if hoveredID != cell.id { GuardHaptics.scrubDetent() }
                    hoveredID = cell.id
                } else if hoveredID == cell.id {
                    hoveredID = nil
                }
            }
            .onTapGesture {
                GuardHaptics.confirm()
                GuardSoundEngine.tick()
                onSelectGroup?(cell.groupIndex)
            }
    }

    var body: some View {
        let failedCount = cells.filter { $0.passed == false }.count
        // One row per check group, in group order; each cell's sweep index runs across all rows.
        let groupIndices = Array(Set(cells.map(\.groupIndex))).sorted()
        let completionOrder = cells.sorted { ($0.checkedAt ?? .infinity) < ($1.checkedAt ?? .infinity) }.map(\.id)

        GuardCard(padding: 12, accent: failedCount > 0 ? theme.danger : (isGuarded ? theme.accent : nil)) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    LiveSignalBarsGlyph(active: isGuarded || isScanning, emergency: failedCount > 0, animating: isScanning)
                    if let hovered = hoveredCell {
                        Text("\(hovered.groupTitle) · \(hovered.label)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.94))
                            .lineLimit(1)
                            .transition(.opacity)
                        Spacer(minLength: 4)
                        let badgeText = hovered.passed == true ? "通过" : (hovered.passed == false ? "异常" : "待检")
                        let badgeColor: Color = hovered.passed == true ? theme.accent : (hovered.passed == false ? theme.danger : .secondary)
                        Text(badgeText)
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(badgeColor)
                    } else {
                        Text(isScanning ? "正在逐项检查…" : "检查结果")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                    }
                }
                .animation(motion ? GuardTokens.tap : nil, value: hoveredID)

                TimelineView(.animation(minimumInterval: (motion && isScanning) ? (1.0 / 30.0) : 2.0, paused: !(motion && isScanning))) { tl in
                    let wavePos: Double = (isScanning && motion)
                        ? ((tl.date.timeIntervalSinceReferenceDate * 14.0).truncatingRemainder(dividingBy: 28.0) - 2.0)
                        : -10.0

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(groupIndices, id: \.self) { gIdx in
                            let row = cellsInGroup(gIdx)
                            let gOffset = cells.filter { $0.groupIndex < gIdx }.count
                            let rowPassed = row.filter { $0.passed == true }.count
                            let rowFailed = row.contains { $0.passed == false }
                            HStack(spacing: 6) {
                                Text(row.first?.groupShortTitle ?? "")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.50))
                                    .frame(width: 34, alignment: .leading)

                                HStack(spacing: 4.5) {
                                    ForEach(Array(row.enumerated()), id: \.element.id) { localIdx, cell in
                                        matrixCellView(cell: cell, globalIdx: gOffset + localIdx, wavePos: wavePos, completionRank: completionOrder.firstIndex(of: cell.id) ?? 0)
                                    }
                                }
                                Spacer(minLength: 4)
                                Text("\(rowPassed)/\(row.count)")
                                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(rowFailed ? theme.danger : (rowPassed == row.count && row.count > 0 ? theme.accent : Color.white.opacity(0.42)))
                            }
                        }
                    }
                }
            }
        }
        .onAppear { appeared = true }
    }
}


/// Zero-leak mini topology graphic for ApplicationsView showing [Protected Apps] ===> [TUN Isolation Shield] ===> [Flag + Exit IP].
/// The one flowing light for every line that carries traffic (step bar, tunnel card; the globe draws the
/// same comet in its canvas): a clear tail, the accent colour, and a white head with a soft glow.
struct CometBeam: View {
    var color: Color
    /// Loops while true (and the window is in front).
    var running: Bool
    var period: Double = 1.4
    /// Pause between passes while looping, so traffic reads as packets rather than a spinner.
    var rest: Double = 0
    var thickness: CGFloat = 2
    @Environment(\.guardMotion) private var motion
    @Environment(\.controlActiveState) private var controlActive

    var body: some View {
        let live = motion && running && controlActive != .inactive
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !live)) { tl in
            Canvas { ctx, size in
                guard live else { return }
                let now = tl.date.timeIntervalSinceReferenceDate
                let raw = now.truncatingRemainder(dividingBy: period + rest) / period
                guard raw <= 1 else { return }
                // Eases out of the start and into the end of the line.
                let p = raw * raw * (3 - 2 * raw)
                let w = Double(size.width), y = Double(size.height) / 2, tail = w * 0.45
                let head = -tail * 0.2 + (w + tail * 1.2) * p
                var line = Path()
                line.move(to: CGPoint(x: max(0, head - tail), y: y))
                line.addLine(to: CGPoint(x: min(w, head), y: y))
                let shading = GraphicsContext.Shading.linearGradient(
                    Gradient(stops: [.init(color: color.opacity(0), location: 0), .init(color: color, location: 0.62), .init(color: .white, location: 1)]),
                    startPoint: CGPoint(x: head - tail, y: y),
                    endPoint: CGPoint(x: head, y: y)
                )
                // Halo as a wide faint stroke under the line (a blur filter would be rasterised on the CPU every frame).
                var halo = ctx
                halo.opacity = 0.28
                halo.stroke(line, with: shading, style: StrokeStyle(lineWidth: thickness * 3.5, lineCap: .round))
                ctx.stroke(line, with: shading, style: StrokeStyle(lineWidth: thickness, lineCap: .round))
            }
        }
        .allowsHitTesting(false)
    }
}

struct IsolationTunnelDiagram: View {
    let apps: [ProtectedApplication]
    let exitGeo: GeoCountryInfo?
    let guarded: Bool
    var hoveredAppName: String? = nil

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion

    var body: some View {
        let boosted = hoveredAppName != nil
        GuardCard(padding: 11, accent: guarded ? theme.accent : nil) {
            VStack(spacing: 8.5) {
                // Lane 1: Protected Apps -> UID/TUN Physical Isolation -> Fixed Exit
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        if !apps.isEmpty {
                            OverlappingAppStack(apps: apps, guarded: guarded, chipSize: 21)
                        } else {
                            Image(systemName: "app.dashed")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(hoveredAppName ?? "\(apps.count) 项目标")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.94))
                                .lineLimit(1)
                            Text(boosted ? "悬停联动脉冲" : (guarded ? "UID 物理隔离" : "待启用隔离"))
                                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(guarded || boosted ? theme.accent : .secondary)
                        }
                    }

                    // Center: Animated Encrypted Data Stream
                    ZStack {
                        Canvas { ctx, size in
                            let midY = size.height / 2
                            var line = Path()
                            line.move(to: CGPoint(x: 2, y: midY))
                            line.addLine(to: CGPoint(x: size.width - 2, y: midY))
                            ctx.stroke(
                                line,
                                with: .color(guarded ? theme.accent.opacity(boosted ? 0.88 : 0.58) : Color.white.opacity(0.18)),
                                style: StrokeStyle(lineWidth: boosted ? 2.0 : 1.4, lineCap: .round, dash: guarded ? [] : [3, 3])
                            )
                        }
                        CometBeam(
                            color: theme.accent,
                            running: guarded || boosted,
                            period: boosted ? 0.9 : 1.6,
                            rest: boosted ? 0.25 : 1.4,
                            thickness: boosted ? 2.2 : 1.8
                        )
                    }
                    .frame(height: 16)

                    // Right: Locked Exit Endpoint
                    HStack(spacing: 5) {
                        MorphingShieldGlyph(guarded: guarded, emergency: false, size: 14)
                        VStack(alignment: .trailing, spacing: 1) {
                            HStack(spacing: 4) {
                                if let exitGeo { CountryFlagBadge(iso: exitGeo.iso, width: 13, height: 9) }
                                Text(exitGeo?.iso ?? "--")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(guarded ? theme.accent : .white.opacity(0.76))
                            }
                            Text(guarded ? "TUN 零泄露" : "固定出口")
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                HairlineDivider()

                // Lane 2: Everyday Unprotected Apps -> Original Clash Rules (Zero Interference)
                HStack(spacing: 7) {
                    HStack(spacing: 4) {
                        Image(systemName: "safari")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.42))
                        Text("其余日常应用")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.48))
                    }
                    Canvas { ctx, size in
                        let midY = size.height / 2
                        var p = Path()
                        p.move(to: CGPoint(x: 2, y: midY))
                        p.addLine(to: CGPoint(x: size.width - 2, y: midY))
                        ctx.stroke(p, with: .color(Color.white.opacity(0.18)), style: StrokeStyle(lineWidth: 1.0, dash: [3.5, 3.5]))
                    }
                    .frame(height: 10)
                    Text("保留原 Clash 分流")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.46))
                }
            }
        }
        .animation(motion ? GuardTokens.tap : nil, value: boosted)
    }
}

// MARK: - Craft v5 Focus Search, Actionable Empty State & Visual Theme Swatch Picker

/// Raycast × Linear luminous focus-ring search input with animated accent icon & clear affordance.
struct FocusedSearchField: View {
    let placeholder: String
    @Binding var text: String
    var badgeText: String? = nil
    var badgeTint: Color = .secondary
    var isFocused: FocusState<Bool>.Binding

    @Environment(\.flightDeckTheme) private var theme
    @Environment(\.guardMotion) private var motion

    var body: some View {
        let active = isFocused.wrappedValue
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption.weight(.semibold))
                .foregroundStyle(active ? theme.accent : .secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .tint(theme.accent)
                .font(.callout)
                .focused(isFocused)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .transition(.scale(scale: 0.5).combined(with: .opacity))
            } else if let badgeText {
                StatusPill(text: badgeText, tint: badgeTint)
                    .transition(.opacity)
            }
        }
        .animation(motion ? GuardTokens.snappy : nil, value: text.isEmpty)
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(Color.white.opacity(active ? 0.075 : 0.05), in: shape)
        .overlay(
            shape.strokeBorder(
                active ? theme.accent.opacity(0.56) : Color.white.opacity(0.10),
                lineWidth: active ? 1.0 : 0.75
            )
        )
        // Focus: a soft outer ring grows out from the field.
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(theme.accent.opacity(active ? 0.22 : 0), lineWidth: 3)
                .padding(-3)
                .scaleEffect(active ? 1 : 0.97)
        )
        .shadow(color: active ? theme.accent.opacity(0.16) : .clear, radius: 8, y: 1)
        .animation(motion ? GuardTokens.snappy : nil, value: active)
    }
}

/// Raycast × Arc actionable dark empty state with muted dashed vector icon, query echo & 1-click reset pill.
struct ActionableEmptyState: View {
    let symbol: String
    let title: String
    let subtitle: String
    var actionTitle: String? = nil
    var onAction: (() -> Void)? = nil

    @Environment(\.flightDeckTheme) private var theme

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .strokeBorder(Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 1, dash: [3.5, 3.5]))
                    .frame(width: 44, height: 44)
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(0.42))
            }
            VStack(spacing: 3) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.86))
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let actionTitle, let onAction {
                Button {
                    onAction()
                } label: {
                    Label(actionTitle, systemImage: "arrow.counterclockwise")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(GlassSecondaryButtonStyle(compact: true))
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 16)
    }
}

/// Arc × Raycast visual miniature theme swatch cards for choosing 极夜白瓷 / 曜石黑金 / 深海湛蓝.
struct ThemeSwatchPicker: View {
    @Binding var selection: String
    @Environment(\.guardMotion) private var motion
    @GuardViewState private var hoveredID: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            ForEach(FlightDeckTheme.allCases) { item in
                swatchCard(item)
            }
        }
    }

    @ViewBuilder
    private func swatchCard(_ item: FlightDeckTheme) -> some View {
        let isSelected = selection == item.rawValue
        let isHovered = hoveredID == item.rawValue
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)

        Button {
            withAnimation(motion ? GuardTokens.snappy : nil) { selection = item.rawValue }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                // Miniature dark globe-stage + accent orb preview
                ZStack(alignment: .topTrailing) {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [item.passTop, item.night],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .overlay(
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(item.accent)
                                    .frame(width: 9, height: 9)
                                    .shadow(color: item.accent.opacity(0.8), radius: 4)
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(Color.white.opacity(0.28))
                                    .frame(width: 24, height: 3.5)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 7)
                        )
                        .frame(height: 28)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(item.accent.opacity(isSelected ? 0.55 : 0.18), lineWidth: 0.7)
                        )

                    if isSelected {
                        ZStack {
                            Circle().fill(item.accent).frame(width: 13, height: 13)
                            AnimatedCheckGlyph(drawn: true)
                                .stroke(item.ctaText, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                                .frame(width: 6.5, height: 6.5)
                        }
                        .offset(x: -3, y: 3)
                    }
                }

                Text(item.displayName)
                    .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .white : .secondary)
                    .lineLimit(1)
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? item.accent.opacity(0.12) : Color.white.opacity(isHovered ? 0.065 : 0.035),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    isSelected ? item.accent.opacity(0.62) : Color.white.opacity(isHovered ? 0.18 : 0.09),
                    lineWidth: isSelected ? 1.05 : 0.75
                )
            )
            .scaleEffect(isHovered && !isSelected && motion ? 1.02 : 1.0)
            .animation(motion ? GuardTokens.tap : nil, value: isHovered)
        }
        .buttonStyle(CockpitKeyPressStyle())
        .onHover { hoveredID = $0 ? item.rawValue : (hoveredID == item.rawValue ? nil : hoveredID) }
    }
}

import Foundation
import IOKit
import IOKit.pwr_mgt

let base = "/Library/Application Support/LocalRouteGuard"
let run = "/var/run/local.routeguard"
var rootPort: io_connect_t = 0
var notifier: io_object_t = 0
var port: IONotificationPortRef?
// Establish volatile objects and, when armed, a verified PF fence before
// publishing readiness. Do not depend on launchd ordering the two daemons.
let bootstrap = Process()
bootstrap.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
bootstrap.arguments = ["-I", base + "/boot_runtime.py"]
do { try bootstrap.run(); bootstrap.waitUntilExit() } catch { exit(3) }
guard bootstrap.terminationStatus == 0 else { exit(3) }
// Act only while the daemon has fence rules loaded (protected traffic may flow).
// Blocked, cooldown and ordinary-locked states need no sleep or lease interlock.
func blockBeforeSleep(_ reason: String = "sleep") -> Bool {
    if !FileManager.default.fileExists(atPath: base + "/fence-active") { return true }
    // Serialise with the daemon's transitions. No user-supplied command or path.
    let fd = open(base + "/transition.lock", O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { return false }
    flock(fd, LOCK_EX)
    defer { flock(fd, LOCK_UN); close(fd) }
    if !FileManager.default.fileExists(atPath: base + "/fence-active") { return true }
    var success = true
    for args in [["-a", "com.apple/000.local.routeguard", "-f", base + "/block.pf"], ["-F", "states"]] {
        let task = Process(); task.executableURL = URL(fileURLWithPath: "/sbin/pfctl"); task.arguments = args
        task.standardOutput = FileHandle.nullDevice; task.standardError = FileHandle.nullDevice
        do { try task.run(); task.waitUntilExit(); if task.terminationStatus != 0 { success = false } } catch { success = false }
    }
    if !FileManager.default.fileExists(atPath: run + "/sleep-trip") {
        try? Data((reason + "\n").utf8).write(to: URL(fileURLWithPath: run + "/sleep-trip"), options: .atomic)
    }
    return success
}
let callback: IOServiceInterestCallback = { _, _, message, argument in
    let token = Int(bitPattern: argument)
    if message == GuardCanSleep {
        IOAllowPowerChange(rootPort, token)
    } else if message == GuardWillSleep {
        if blockBeforeSleep() { IOAllowPowerChange(rootPort, token) }
        else { IOCancelPowerChange(rootPort, token) }
    } else if message == GuardHasPoweredOn {
        let stamp = String(format: "%.3f\n", Date().timeIntervalSince1970)
        try? Data(stamp.utf8).write(to: URL(fileURLWithPath: run + "/wake-at"), options: .atomic)
    }
}
rootPort = IORegisterForSystemPower(nil, &port, callback, &notifier)
guard rootPort != 0, let port, let source = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() else { exit(2) }
CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
try Data("ready\n".utf8).write(to: URL(fileURLWithPath: run + "/sleep-ready"), options: .atomic)
var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
    guard FileManager.default.fileExists(atPath: base + "/fence-active") else { return }
    let now = Double(mach_continuous_time()) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    let value = (try? String(contentsOfFile: run + "/lease", encoding: .utf8))
        .flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
    if now - value > 12 || value > now + 1 { _ = blockBeforeSleep("monitor-lease-expired") }
}
RunLoop.current.add(timer, forMode: .common)
CFRunLoopRun()

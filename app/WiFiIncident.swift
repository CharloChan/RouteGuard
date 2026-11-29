import Foundation

enum WiFiIncident {
    /// Only the fault's short time window and the two selected system messages are read.
    static func observations(at fault: Date) throws -> [String] {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let log = Process()
        log.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        log.arguments = [
            "show", "--style", "ndjson", "--info",
            "--start", format.string(from: fault.addingTimeInterval(-12)),
            "--end", format.string(from: min(Date(), fault.addingTimeInterval(4))),
            "--predicate",
            "(process == \"airportd\" AND eventMessage BEGINSWITH \"[corewifi] LQM: \") OR (process == \"configd\" AND eventMessage ENDSWITH \": Wi-Fi roam\")"
        ]
        let output = Pipe()
        log.standardOutput = output
        log.standardError = FileHandle.nullDevice
        try log.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        log.waitUntilExit()
        guard log.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        struct Entry: Decodable { let timestamp: String; let eventMessage: String }
        var events: [(stamp: String, message: String)] = []
        let decoder = JSONDecoder()
        for line in data.split(separator: 10) {
            guard let row = try? decoder.decode(Entry.self, from: Data(line)) else { continue }
            let clock = String(row.timestamp.dropFirst(11).prefix(8))
            if row.eventMessage.hasSuffix(": Wi-Fi roam") {
                events.append((clock, "Wi-Fi 漫游"))
                continue
            }
            var failed: Int?
            var retransmitted: Int?
            for field in row.eventMessage.split(separator: " ") {
                if field.hasPrefix("txFail=") { failed = Int(field.dropFirst(7)) }
                if field.hasPrefix("txRetrans=") { retransmitted = Int(field.dropFirst(10)) }
            }
            if let failed, failed > 0 {
                var text = "无线发送失败 " + String(failed) + " 次"
                if let retransmitted { text += "，重传 " + String(retransmitted) + " 次" }
                events.append((clock, text))
            }
        }
        return events.map { $0.stamp + "  " + $0.message }
    }
}

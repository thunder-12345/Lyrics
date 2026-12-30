import Foundation
import os

enum TimingLogger {
    private static let osLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Lyrics", category: "timing")

    static func log(_ message: String) {
        osLog.notice("\(message, privacy: .public)")
        DiagnosticLog.shared.append(message)
    }

    static func elapsedMS(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }
}

/// On-disk copy of the log, readable from the app's Diagnostics screen.
/// Failures usually happen in the car, with no debugger attached.
final class DiagnosticLog {
    static let shared = DiagnosticLog()

    let fileURL: URL
    private let maxBytes: Int
    private let queue = DispatchQueue(label: "lyrics.diagnostic-log", qos: .utility)
    private let formatter = ISO8601DateFormatter()

    init(directory: URL? = nil, maxBytes: Int = 256 * 1024) {
        let dir = directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("lyrics_diagnostics.log")
        self.maxBytes = maxBytes
    }

    func append(_ message: String) {
        let date = Date()
        queue.async { [self] in
            let singleLine = message.replacingOccurrences(of: "\n", with: " ")
            let entry = Data("\(formatter.string(from: date)) \(singleLine)\n".utf8)
            guard let handle = try? FileHandle(forWritingTo: fileURL) else {
                try? entry.write(to: fileURL)
                return
            }
            let size = (try? handle.seekToEnd()) ?? 0
            try? handle.write(contentsOf: entry)
            try? handle.close()
            if size + UInt64(entry.count) > UInt64(maxBytes) { trim() }
        }
    }

    func contents() -> String {
        queue.sync {
            (try? Data(contentsOf: fileURL)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }

    func clear() {
        queue.sync { try? FileManager.default.removeItem(at: fileURL) }
    }

    /// Keeps the newest half, starting on a whole line.
    private func trim() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let tail = data.suffix(maxBytes / 2)
        guard let newline = tail.firstIndex(of: UInt8(ascii: "\n")) else { return }
        try? Data(tail[tail.index(after: newline)...]).write(to: fileURL, options: .atomic)
    }
}

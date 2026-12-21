import Foundation

enum AppLogger {
    static let logPath = "/tmp/maakloei-app.log"

    enum Level: String {
        case info = "INFO"
        case warning = "WARN"
        case error = "ERROR"
    }

    private static let maxLogBytes: UInt64 = 2 * 1024 * 1024
    private static let keepLogBytes: Int = 1 * 1024 * 1024
    private static let queue = DispatchQueue(label: "maakloei.app.logger", qos: .utility)
    private static let formatter = ISO8601DateFormatter()

    static func info(_ message: String) {
        log(message, level: .info)
    }

    static func warning(_ message: String) {
        log(message, level: .warning)
    }

    static func error(_ message: String) {
        log(message, level: .error)
    }

    static func log(_ message: String, level: Level = .info) {
        let now = Date()
        queue.async {
            let timestamp = formatter.string(from: now)
            let line = "[\(timestamp)] [\(level.rawValue)] \(message)\n"
            let url = URL(fileURLWithPath: logPath)
            guard let data = line.data(using: .utf8) else { return }
            let fm = FileManager.default
            if fm.fileExists(atPath: logPath),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                let endOffset = (try? handle.seekToEnd()) ?? 0
                try? handle.write(contentsOf: data)
                if endOffset + UInt64(data.count) > maxLogBytes {
                    rotateIfNeeded(url: url)
                }
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private static func rotateIfNeeded(url: URL) {
        guard let allData = try? Data(contentsOf: url),
              allData.count > keepLogBytes else { return }
        let suffix = allData.suffix(keepLogBytes)
        if let newlineIdx = suffix.firstIndex(of: UInt8(ascii: "\n")) {
            let trimmed = Data(suffix[suffix.index(after: newlineIdx)...])
            try? trimmed.write(to: url, options: .atomic)
        } else {
            try? Data(suffix).write(to: url, options: .atomic)
        }
    }
}

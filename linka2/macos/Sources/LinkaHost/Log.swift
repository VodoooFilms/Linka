import Foundation
import os

public enum Log {
    public static let logger = Logger(subsystem: "app.linka.host", category: "host")
    public static func info(_ message: String) { logger.info("[linka] \(message, privacy: .public)") }
    public static func error(_ message: String) { logger.error("[linka] \(message, privacy: .public)") }
    public static func debug(_ message: String) { logger.debug("[linka] \(message, privacy: .public)") }

    private static let eventLogURL: URL? = {
        let fm = FileManager.default
        guard let library = fm.urls(for: .libraryDirectory, in: .userDomainMask).first else { return nil }
        let dir = library.appendingPathComponent("Logs/Linka", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("display.log")
    }()
    private static let eventQueue = DispatchQueue(label: "linka.event-log")

    /// Info log plus a persistent one-line file entry in
    /// ~/Library/Logs/Linka/display.log. Unified-log info entries are evicted
    /// within minutes; display-protection evidence must survive for review.
    public static func event(_ message: String) {
        info(message)
        let line = "\(ISO8601DateFormatter().string(from: Date())) [pid \(ProcessInfo.processInfo.processIdentifier)] \(message)\n"
        eventQueue.async {
            guard let url = eventLogURL else { return }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = (attrs[.size] as? NSNumber)?.intValue, size > 512 * 1024 {
                try? FileManager.default.removeItem(at: url)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}

extension Data {
    public var hexString: String { map { String(format: "%02x", $0) }.joined() }
    public init?(hexString: String) {
        let trimmed = hexString.lowercased()
        guard trimmed.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(trimmed.count / 2)
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let next = trimmed.index(index, offsetBy: 2)
            guard let byte = UInt8(trimmed[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }
}

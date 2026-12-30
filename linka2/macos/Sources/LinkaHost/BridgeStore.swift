import Foundation
import LinkaProtocol

/// In-memory, bounded Bridge feed shared by the Mac app and the active
/// HostSession (Linka 1.0 parity: temporary local exchange, cleared by hand or
/// when the Mac app quits). Thread-safe: HostSession mutates it on the session
/// queue while the Mac UI reads snapshots on the main thread.
public final class BridgeStore {
    public struct AddResult {
        public let item: BridgeItem
        public let evicted: [Data]
    }

    public enum StoreError: Error, CustomStringConvertible {
        case invalid(String)
        public var description: String {
            switch self { case .invalid(let message): return message }
        }
    }

    private let lock = NSLock()
    private var stored: [BridgeItem] = []
    private var storedBytes = 0
    private var owner: Data?

    /// Keep the feed across reconnects, never across different authenticated phones.
    /// Unclaimed items composed on the Mac before first sync belong to the first phone.
    @discardableResult
    public func attach(device: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        defer { owner = device }
        guard let owner, owner != device else { return false }
        stored.removeAll()
        storedBytes = 0
        return true
    }

    public init() {}

    public func snapshot() -> [BridgeItem] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    public var totalBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return storedBytes
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return stored.count
    }

    /// Validates an item before it is queued or stored. Returns a user-facing
    /// message, or nil when valid. Mirrors Android `BridgeRules.errorFor`.
    public static func validate(_ item: BridgeItem) -> String? {
        guard item.id.count == 16 else { return "Invalid bridge item." }
        guard !item.content.isEmpty else { return "Empty bridge item." }
        if item.content.count > BridgeLimits.maxItemBytes {
            let mb = Double(item.content.count) / (1024.0 * 1024.0)
            return String(format: "File too large (%.1fMB). Maximum is 25MB.", mb)
        }
        if item.kind == .text, String(data: item.content, encoding: .utf8) == nil {
            return "Invalid text message."
        }
        return nil
    }

    /// Cleans filenames/mimes so every UI and save panel receives safe values.
    public static func sanitized(_ item: BridgeItem) -> BridgeItem {
        var out = item
        if out.kind == .text {
            out.filename = ""
            out.mime = "text/plain"
            return out
        }
        out.filename = sanitizeFilename(out.filename, kind: out.kind)
        let mime = out.mime.trimmingCharacters(in: .whitespacesAndNewlines)
        if mime.isEmpty || mime.utf8.count > 100 {
            out.mime = out.kind == .image ? "image/png" : "application/octet-stream"
        } else {
            out.mime = mime
        }
        return out
    }

    public static func sanitizeFilename(_ raw: String, kind: BridgeKind) -> String {
        var name = raw.replacingOccurrences(of: "\\", with: "/")
        if let slash = name.lastIndex(of: "/") { name = String(name[name.index(after: slash)...]) }
        name = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "." || name == ".." {
            name = kind == .image ? "image.png" : "file"
        }
        if name.utf8.count > 180 {
            let ext = (name as NSString).pathExtension
            let suffix = ext.isEmpty || ext.utf8.count > 32 ? "" : "." + ext
            let room = 180 - suffix.utf8.count
            var prefix = ""
            for scalar in name.unicodeScalars {
                if prefix.utf8.count + scalar.utf8.count > room { break }
                prefix.unicodeScalars.append(scalar)
            }
            name = prefix + suffix
            if name == "." || name == ".." { name = "file" }
        }
        return name
    }

    /// Appends a validated item, evicting the oldest entries until the count
    /// (30) and total-size (64 MiB) limits hold. The new item itself fits, so
    /// at least it always remains.
    public func add(_ item: BridgeItem) -> Result<AddResult, StoreError> {
        if let error = Self.validate(item) { return .failure(.invalid(error)) }
        let clean = Self.sanitized(item)
        lock.lock(); defer { lock.unlock() }
        if stored.contains(where: { $0.id == clean.id }) {
            return .failure(.invalid("Duplicate bridge item."))
        }
        stored.append(clean)
        storedBytes += clean.content.count
        var evicted: [Data] = []
        while stored.count > BridgeLimits.maxItems || storedBytes > BridgeLimits.maxTotalBytes {
            let old = stored.removeFirst()
            storedBytes -= old.content.count
            evicted.append(old.id)
        }
        return .success(AddResult(item: clean, evicted: evicted))
    }

    public func remove(id: Data) {
        lock.lock(); defer { lock.unlock() }
        guard let index = stored.firstIndex(where: { $0.id == id }) else { return }
        storedBytes -= stored[index].content.count
        stored.remove(at: index)
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        stored.removeAll()
        storedBytes = 0
    }
}

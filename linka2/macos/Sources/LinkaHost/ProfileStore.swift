import Foundation
import LinkaProtocol

/// Per-device persisted state (PLAN §4): last mode, placement, quality preset and
/// trackpad feel — everything local, nothing leaves this Mac.
public struct DeviceProfile: Codable, Equatable {
    public var deviceName: String
    public var lastMode: AppMode
    public var side: String        // "left" | "right" — where the phone sits
    public var orientation: String // "portrait" | "landscape" | "auto"
    public var preset: String      // "eco" | "balanced" | "fluid"
    public var trackpadGain: Double

    public init(deviceName: String = "", lastMode: AppMode = .controlView, side: String = "right",
                orientation: String = "auto", preset: String = "eco", trackpadGain: Double = 1.25) {
        self.deviceName = deviceName; self.lastMode = lastMode; self.side = side
        self.orientation = orientation; self.preset = preset; self.trackpadGain = trackpadGain
    }
}

private struct StoreFile: Codable {
    var hostIdHex: String
    var profiles: [String: DeviceProfile]
    var secrets: [String: String]
}

/// JSON-backed profile + pairing store. One file, atomic writes, injected dir for tests.
public final class ProfileStore {
    public let directory: URL
    private var file: StoreFile
    private let lock = NSLock()

    public init(directory: URL) {
        self.directory = directory
        let url = directory.appendingPathComponent("linka-store.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(StoreFile.self, from: data) {
            file = decoded
        } else {
            file = StoreFile(hostIdHex: randomBytes(16).hexString, profiles: [:], secrets: [:])
            persistLocked() // hostId must be stable across runs even before first pairing
        }
    }

    public convenience init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.init(directory: base.appendingPathComponent("Linka", isDirectory: true))
    }

    public var hostId: Data { lock.lock(); defer { lock.unlock() }; return Data(hexString: file.hostIdHex) ?? Data(count: 16) }

    public func profile(for deviceId: Data) -> DeviceProfile {
        lock.lock(); defer { lock.unlock() }
        return file.profiles[deviceId.hexString] ?? DeviceProfile()
    }

    public func save(_ profile: DeviceProfile, for deviceId: Data) {
        lock.lock(); defer { lock.unlock() }
        file.profiles[deviceId.hexString] = profile
        persistLocked()
    }

    public func pairSecret(for deviceId: Data) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard let hex = file.secrets[deviceId.hexString] else { return nil }
        return Data(hexString: hex)
    }

    public func setPairSecret(_ secret: Data, for deviceId: Data) {
        lock.lock(); defer { lock.unlock() }
        file.secrets[deviceId.hexString] = secret.hexString
        persistLocked()
    }

    private func persistLocked() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("linka-store.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        if let data = try? encoder.encode(file) {
            try? data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

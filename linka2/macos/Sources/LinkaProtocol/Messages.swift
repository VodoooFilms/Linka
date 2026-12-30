import CoreGraphics
import Foundation

public enum Proto {
    public static let port = 37920
    public static let serviceType = "_linka._tcp"
    public static let magic = "LNKA"
    public static let sasInfo = "linka/2 sas"
    public static let keysInfo = "linka/2 keys"
}

public enum Channel: UInt8 {
    case control = 0
    case video = 1
    case cursor = 2
    case input = 3
}

public enum ControlType: UInt8 {
    case helloC = 0x01, helloH = 0x02, authH = 0x03, authC = 0x04, authFail = 0x05
    case sasOk = 0x06, pair = 0x07, reveal = 0x08
    case deviceInfo = 0x10, configReq = 0x11, config = 0x12, modeSet = 0x13
    case ping = 0x14, pong = 0x15, stats = 0x16, keyframeReq = 0x17
    case notice = 0x18, clipboard = 0x19, bye = 0x1A
    // Bridge (file/text/image transfer) — appended in v1 minor, unknown
    // control types are ignored by older peers.
    case bridgeItem = 0x1B, bridgeClear = 0x1C, bridgeSyncReq = 0x1D
    case bridgeReject = 0x1E, bridgeRemove = 0x1F
    case bridgeCaptureReq = 0x22, bridgeCaptureDone = 0x23, bridgeCaptureErr = 0x24
    case bridgeMonitorsReq = 0x25, bridgeMonitors = 0x26, bridgeReceipt = 0x27
}

public enum VideoType: UInt8 { case frame = 0x20, ack = 0x21 }
public enum CursorType: UInt8 { case pos = 0x30, shape = 0x31 }
public enum InputType: UInt8 { case touch = 0x50, key = 0x52, text = 0x53, scroll = 0x54, mouse = 0x55, relative = 0x56 }

public enum AuthMode: UInt8 { case none = 0, sas = 1, paired = 2 }
public enum Link: UInt8 { case loopback = 0, network = 1, usbAccessory = 2 }
public enum Codec: UInt8 { case h264 = 1, hevc = 2 }

/// Product mode negotiated per stream. Persisted per device ("last mode").
public enum AppMode: UInt8, Codable, Sendable {
    case extend = 0        // Mode 1: virtual second display, physical mouse drives
    case controlView = 1   // Mode 2: 360p mirror of main display + relative trackpad

    public var label: String {
        switch self {
        case .extend: return "Extender"
        case .controlView: return "Controlar con vista"
        }
    }
}

public enum FrameFlag {
    public static let hidpi: UInt8 = 1 << 0
    public static let clientCursor: UInt8 = 1 << 1
    public static let mirror: UInt8 = 1 << 2
}

public enum HostCap {
    public static let scopedPointer: UInt32 = 1 << 5
    public static let window: UInt32 = 1 << 4
    public static let virtualDisplay: UInt32 = 1 << 0
    public static let clipboard: UInt32 = 1 << 1
    public static let trackpadInput: UInt32 = 1 << 2
    public static let mirrorOnlyFallback: UInt32 = 1 << 3
}

// MARK: - Handshake bodies

public struct HelloC {
    public var deviceId: Data       // 16 bytes
    public var deviceName: String
    public var link: Link
    public var authRequired: Bool
    public var clientPub: Data      // 65 bytes uncompressed P-256
    public var clientCommit: Data   // 32 bytes SHA256(client_nonce)

    public func encode() -> Data {
        var w = ByteWriter()
        w.raw(Array(Proto.magic.utf8)); w.u16(1); w.u16(0)
        w.raw(deviceId); w.str(deviceName); w.u8(link.rawValue)
        w.u8(authRequired ? 1 : 0); w.raw(clientPub); w.raw(clientCommit)
        return w.data
    }
    public init(deviceId: Data, deviceName: String, link: Link, authRequired: Bool, clientPub: Data, clientCommit: Data) {
        self.deviceId = deviceId; self.deviceName = deviceName; self.link = link
        self.authRequired = authRequired; self.clientPub = clientPub; self.clientCommit = clientCommit
    }
    public init(body: Data) throws {
        var r = ByteReader(body)
        let magic = try r.raw(4)
        guard String(bytes: magic, encoding: .utf8) == Proto.magic else { throw WireError.invalidUtf8 }
        let major = try r.u16(); _ = try r.u16()
        guard major == 1 else { throw WireError.invalidUtf8 }
        deviceId = try r.raw(16); deviceName = try r.str()
        link = Link(rawValue: try r.u8()) ?? .network
        authRequired = try r.u8() != 0
        clientPub = try r.raw(65); clientCommit = try r.raw(32)
    }
}

public struct HelloH {
    public var hostId: Data
    public var hostName: String
    public var hostOs: String
    public var authMode: AuthMode
    public var hostPub: Data
    public var hostNonce: Data

    public func encode() -> Data {
        var w = ByteWriter()
        w.raw(Array(Proto.magic.utf8)); w.u16(1); w.u16(0)
        w.raw(hostId); w.str(hostName); w.str(hostOs); w.u8(authMode.rawValue)
        w.raw(hostPub); w.raw(hostNonce)
        return w.data
    }
    public init(hostId: Data, hostName: String, hostOs: String, authMode: AuthMode, hostPub: Data, hostNonce: Data) {
        self.hostId = hostId; self.hostName = hostName; self.hostOs = hostOs
        self.authMode = authMode; self.hostPub = hostPub; self.hostNonce = hostNonce
    }
    public init(body: Data) throws {
        var r = ByteReader(body)
        let magic = try r.raw(4)
        guard String(bytes: magic, encoding: .utf8) == Proto.magic else { throw WireError.invalidUtf8 }
        let major = try r.u16(); _ = try r.u16()
        guard major == 1 else { throw WireError.invalidUtf8 }
        hostId = try r.raw(16); hostName = try r.str(); hostOs = try r.str()
        authMode = AuthMode(rawValue: try r.u8()) ?? .sas
        hostPub = try r.raw(65); hostNonce = try r.raw(32)
    }
}

// MARK: - Session bodies

public struct DeviceInfo {
    public var screenW: UInt16; public var screenH: UInt16
    public var xdpi: Float; public var ydpi: Float; public var maxRefresh: Float
    public var codecs: UInt32          // bit0 H.264
    public var maxDecodeW: UInt16; public var maxDecodeH: UInt16
    public var model: String; public var osVersion: String

    public func encode() -> Data {
        var w = ByteWriter()
        w.u16(screenW); w.u16(screenH); w.f32(xdpi); w.f32(ydpi); w.f32(maxRefresh)
        w.u32(codecs); w.u16(maxDecodeW); w.u16(maxDecodeH); w.str(model); w.str(osVersion)
        return w.data
    }
    public init(body: Data) throws {
        var r = ByteReader(body)
        screenW = try r.u16(); screenH = try r.u16(); xdpi = try r.f32(); ydpi = try r.f32()
        maxRefresh = try r.f32(); codecs = try r.u32(); maxDecodeW = try r.u16(); maxDecodeH = try r.u16()
        model = try r.str(); osVersion = try r.str()
    }
    public init(screenW: UInt16, screenH: UInt16, xdpi: Float, ydpi: Float, maxRefresh: Float,
                codecs: UInt32, maxDecodeW: UInt16, maxDecodeH: UInt16, model: String, osVersion: String) {
        self.screenW = screenW; self.screenH = screenH; self.xdpi = xdpi; self.ydpi = ydpi
        self.maxRefresh = maxRefresh; self.codecs = codecs; self.maxDecodeW = maxDecodeW
        self.maxDecodeH = maxDecodeH; self.model = model; self.osVersion = osVersion
    }
}

public struct ConfigReq {
    public var width: UInt16; public var height: UInt16
    public var refreshHz: UInt16
    public var codec: UInt8
    public var bitrateKbps: UInt32
    public var quality: UInt8
    public var flags: UInt8
    public var appMode: AppMode

    public init(width: UInt16, height: UInt16, refreshHz: UInt16, codec: UInt8, bitrateKbps: UInt32,
                quality: UInt8, flags: UInt8, appMode: AppMode) {
        self.width = width; self.height = height; self.refreshHz = refreshHz; self.codec = codec
        self.bitrateKbps = bitrateKbps; self.quality = quality; self.flags = flags; self.appMode = appMode
    }

    public func encode() -> Data {
        var w = ByteWriter()
        w.u16(width); w.u16(height); w.u16(refreshHz); w.u8(codec); w.u32(bitrateKbps)
        w.u8(quality); w.u8(flags); w.u8(appMode.rawValue)
        return w.data
    }
    public init(body: Data) throws {
        var r = ByteReader(body)
        width = try r.u16(); height = try r.u16(); refreshHz = try r.u16(); codec = try r.u8()
        bitrateKbps = try r.u32(); quality = try r.u8(); flags = try r.u8()
        appMode = AppMode(rawValue: try r.u8()) ?? .controlView
    }
}

public struct Config {
    public var streamId: UInt32
    public var width: UInt16; public var height: UInt16; public var refreshHz: UInt16
    public var codec: UInt8
    public var bitrateKbps: UInt32
    public var flags: UInt8
    public var appMode: AppMode
    public var logicalW: UInt16; public var logicalH: UInt16
    public var hostCaps: UInt32

    public init(streamId: UInt32, width: UInt16, height: UInt16, refreshHz: UInt16, codec: UInt8,
                bitrateKbps: UInt32, flags: UInt8, appMode: AppMode, logicalW: UInt16, logicalH: UInt16, hostCaps: UInt32) {
        self.streamId = streamId; self.width = width; self.height = height; self.refreshHz = refreshHz
        self.codec = codec; self.bitrateKbps = bitrateKbps; self.flags = flags; self.appMode = appMode
        self.logicalW = logicalW; self.logicalH = logicalH; self.hostCaps = hostCaps
    }

    public func encode() -> Data {
        var w = ByteWriter()
        w.u32(streamId); w.u16(width); w.u16(height); w.u16(refreshHz); w.u8(codec); w.u32(bitrateKbps)
        w.u8(flags); w.u8(appMode.rawValue); w.u16(logicalW); w.u16(logicalH); w.u32(hostCaps)
        return w.data
    }
    public init(body: Data) throws {
        var r = ByteReader(body)
        streamId = try r.u32(); width = try r.u16(); height = try r.u16(); refreshHz = try r.u16()
        codec = try r.u8(); bitrateKbps = try r.u32(); flags = try r.u8()
        appMode = AppMode(rawValue: try r.u8()) ?? .controlView
        logicalW = try r.u16(); logicalH = try r.u16(); hostCaps = try r.u32()
    }
}

public struct PingPong {
    public var seq: UInt32; public var timeUs: UInt64
    public init(seq: UInt32, timeUs: UInt64) { self.seq = seq; self.timeUs = timeUs }
    public func encode() -> Data { var w = ByteWriter(); w.u32(seq); w.u64(timeUs); return w.data }
    public init(body: Data) throws { var r = ByteReader(body); seq = try r.u32(); timeUs = try r.u64() }
}

public struct Stats {
    public var framesDecoded: UInt32; public var framesDropped: UInt32
    public var avgDecodeUs: UInt32; public var rttUs: UInt32; public var bytesReceived: UInt32
    public init(body: Data) throws {
        var r = ByteReader(body)
        framesDecoded = try r.u32(); framesDropped = try r.u32(); avgDecodeUs = try r.u32()
        rttUs = try r.u32(); bytesReceived = try r.u32()
    }
}

public struct Notice {
    public var code: UInt16; public var message: String
    public func encode() -> Data { var w = ByteWriter(); w.u16(code); w.str(message); return w.data }
    public init(code: UInt16, message: String) { self.code = code; self.message = message }
    public init(body: Data) throws { var r = ByteReader(body); code = try r.u16(); message = try r.str() }
}

// MARK: - Bridge bodies

public enum BridgeSource: UInt8 { case phone = 0, pc = 1 }
public enum BridgeKind: UInt8 { case text = 0, image = 1, file = 2 }

public enum BridgeLimits {
    /// Per-file/image/text limit. Fits comfortably inside one encrypted frame
    /// (32 MiB frame cap, 16-byte GCM tag) without base64 inflation.
    public static let maxItemBytes = 25 * 1024 * 1024
    public static let maxItems = 30
    /// Keeps the shared in-memory feed bounded (two 25 MB files + small items).
    public static let maxTotalBytes = 64 * 1024 * 1024
}

/// One temporary Bridge item (text, image or file) exchanged between the Mac
/// and the phone. `content` is raw UTF-8 for text, raw image/file bytes
/// otherwise (never base64 or data URLs).
public struct BridgeItem: Equatable {
    public var id: Data            // 16 bytes
    public var source: BridgeSource
    public var kind: BridgeKind
    public var timestampMs: UInt64
    public var filename: String
    public var mime: String
    public var content: Data

    public init(id: Data, source: BridgeSource, kind: BridgeKind, timestampMs: UInt64,
                filename: String, mime: String, content: Data) {
        self.id = id; self.source = source; self.kind = kind; self.timestampMs = timestampMs
        self.filename = filename; self.mime = mime; self.content = content
    }

    public func encode() -> Data {
        var w = ByteWriter()
        w.raw(id); w.u8(source.rawValue); w.u8(kind.rawValue); w.u64(timestampMs)
        w.str(filename); w.str(mime); w.blob(content)
        return w.data
    }

    public init(body: Data) throws {
        var r = ByteReader(body)
        id = try r.raw(16)
        guard let source = BridgeSource(rawValue: try r.u8()),
              let kind = BridgeKind(rawValue: try r.u8()) else { throw WireError.tooLarge }
        self.source = source; self.kind = kind
        timestampMs = try r.u64()
        filename = try r.str(); mime = try r.str(); content = try r.blob()
    }
}

public struct BridgeReject {
    public var id: Data
    public var message: String
    public init(id: Data, message: String) { self.id = id; self.message = message }
    public func encode() -> Data { var w = ByteWriter(); w.raw(id); w.str(message); return w.data }
    public init(body: Data) throws { var r = ByteReader(body); id = try r.raw(16); message = try r.str() }
}

public struct BridgeMonitors {
    public struct Display: Equatable {
        public var id: UInt32
        public var label: String
        public init(id: UInt32, label: String) { self.id = id; self.label = label }
    }
    public var displays: [Display]
    public init(displays: [Display]) { self.displays = displays }
    public func encode() -> Data {
        var w = ByteWriter()
        w.u8(UInt8(min(displays.count, 8)))
        for d in displays.prefix(8) { w.u32(d.id); w.str(d.label) }
        return w.data
    }
    public init(body: Data) throws {
        var r = ByteReader(body)
        let n = Int(try r.u8())
        var out: [Display] = []
        for _ in 0..<min(n, 8) { out.append(Display(id: try r.u32(), label: try r.str())) }
        displays = out
    }
}

// MARK: - Input bodies

public struct TouchContact {
    public var id: UInt8; public var action: UInt8   // 0 down, 1 move, 2 up, 3 cancel
    public var x: UInt16; public var y: UInt16
    public var pressure: UInt16; public var size: UInt16
}

public enum TouchBody {
    public static func contacts(_ body: Data) throws -> [TouchContact] {
        var r = ByteReader(body)
        let n = Int(try r.u8())
        var out: [TouchContact] = []
        for _ in 0..<n {
            out.append(TouchContact(id: try r.u8(), action: try r.u8(), x: try r.u16(), y: try r.u16(),
                                     pressure: try r.u16(), size: try r.u16()))
        }
        return out
    }
}

public struct MouseEvent {
    public var action: UInt8  // 0 move, 1 down, 2 up
    public var button: UInt8  // 0 left, 1 right, 2 middle
    public var x: UInt16; public var y: UInt16
    public init(body: Data) throws {
        var r = ByteReader(body)
        action = try r.u8(); button = try r.u8(); x = try r.u16(); y = try r.u16()
    }
}

public struct ScrollEvent {
    public var x: UInt16; public var y: UInt16
    public var dx: Int16; public var dy: Int16
    public var phase: UInt8   // 0 begin, 1 change, 2 end, 3 momentum
    public init(body: Data) throws {
        var r = ByteReader(body)
        x = try r.u16(); y = try r.u16(); dx = try r.i16(); dy = try r.i16(); phase = try r.u8()
    }
}

public struct KeyEvent {
    public var action: UInt8  // 0 up, 1 down
    public var hidUsage: UInt16
    public var modifiers: UInt16  // bit0 ctrl, bit1 shift, bit2 alt, bit3 meta
    public init(body: Data) throws {
        var r = ByteReader(body)
        action = try r.u8(); hidUsage = try r.u16(); modifiers = try r.u16()
    }
}

/// Normalize a 0..1 fraction to the wire u16 coordinate space.
public func normalize(_ v: Float) -> UInt16 {
    UInt16(min(65535, max(0, Int((v * 65535).rounded()))))
}
public func denormalize(_ v: UInt16) -> Double { Double(v) / 65535.0 }

/// Relative motion is independent of frame size and starts at the Mac pointer.
public struct RelativePointer {
    public let stream: UInt32
    public let action, button: UInt8
    public let dx, dy: Double
    public init(body: Data) throws {
        var r = ByteReader(body)
        stream = try r.u32()
        action = try r.u8()
        button = try r.u8()
        dx = Double(try r.f32())
        dy = Double(try r.f32())
        guard r.isAtEnd, action <= 2, button <= 2, dx.isFinite, dy.isFinite else { throw WireError.tooLarge }
    }

    public func destination(from current: CGPoint, in rect: CGRect) -> CGPoint {
        let x = current.x + (action == 0 ? dx * rect.width : 0)
        let y = current.y + (action == 0 ? dy * rect.height : 0)
        return CGPoint(x: min(max(x, rect.minX), rect.maxX - 1), y: min(max(y, rect.minY), rect.maxY - 1))
    }
}

import Foundation

/// Linka Protocol v1 wire primitives: little-endian scalars, length-prefixed
/// strings/blobs, and length-prefixed frames. See shared/PROTOCOL.md.
public enum WireError: Error {
    case truncated
    case tooLarge
    case invalidUtf8
}

public struct ByteWriter {
    public private(set) var data = Data()
    public init() {}
    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func u16(_ v: UInt16) { data.append(contentsOf: v.littleEndian.bytes) }
    public mutating func i16(_ v: Int16) { u16(UInt16(bitPattern: v)) }
    public mutating func u32(_ v: UInt32) { data.append(contentsOf: v.littleEndian.bytes) }
    public mutating func u64(_ v: UInt64) { data.append(contentsOf: v.littleEndian.bytes) }
    public mutating func f32(_ v: Float) { data.append(contentsOf: v.bitPattern.littleEndian.bytes) }
    public mutating func raw(_ b: [UInt8]) { data.append(contentsOf: b) }
    public mutating func raw(_ d: Data) { data.append(d) }
    public mutating func str(_ s: String) {
        let b = Array(s.utf8)
        u16(UInt16(b.count))
        raw(b)
    }
    public mutating func blob(_ d: Data) {
        u32(UInt32(d.count))
        raw(d)
    }
    public mutating func bytes16(_ d: Data) { raw(d.prefix(16)) }
}

public struct ByteReader {
    private let bytes: [UInt8]
    private var pos = 0
    public init(_ data: Data) { bytes = [UInt8](data) }
    public var remaining: Int { bytes.count - pos }
    public var isAtEnd: Bool { remaining == 0 }

    public mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw WireError.truncated }
        defer { pos += 1 }
        return bytes[pos]
    }
    public mutating func u16() throws -> UInt16 {
        guard remaining >= 2 else { throw WireError.truncated }
        defer { pos += 2 }
        return UInt16(bytes: Array(bytes[pos..<pos + 2]))
    }
    public mutating func i16() throws -> Int16 { Int16(bitPattern: try u16()) }
    public mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw WireError.truncated }
        defer { pos += 4 }
        return UInt32(bytes: Array(bytes[pos..<pos + 4]))
    }
    public mutating func u64() throws -> UInt64 {
        guard remaining >= 8 else { throw WireError.truncated }
        defer { pos += 8 }
        return UInt64(bytes: Array(bytes[pos..<pos + 8]))
    }
    public mutating func f32() throws -> Float { Float(bitPattern: try u32()) }
    public mutating func raw(_ n: Int) throws -> Data {
        guard n >= 0, remaining >= n else { throw WireError.truncated }
        defer { pos += n }
        return Data(bytes[pos..<pos + n])
    }
    public mutating func str() throws -> String {
        let n = Int(try u16())
        let b = try raw(n)
        guard let s = String(data: b, encoding: .utf8) else { throw WireError.invalidUtf8 }
        return s
    }
    public mutating func blob() throws -> Data { try raw(Int(try u32())) }
}

extension UInt16 {
    var bytes: [UInt8] { [UInt8(truncatingIfNeeded: self), UInt8(truncatingIfNeeded: self >> 8)] }
    init(bytes: [UInt8]) { self = UInt16(bytes[0]) | UInt16(bytes[1]) << 8 }
}
extension UInt32 {
    var bytes: [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: self >> (8 * $0)) } }
    init(bytes: [UInt8]) { self = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[$1]) << (8 * $1) } }
}
extension UInt64 {
    var bytes: [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: self >> (8 * $0)) } }
    init(bytes: [UInt8]) { self = (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[$1]) << (8 * $1) } }
}

/// One protocol frame: `u32 length | u8 channel | u8 type | body`.
public struct Frame: Equatable {
    public var channel: UInt8
    public var type: UInt8
    public var body: Data
    public init(channel: UInt8, type: UInt8, body: Data = Data()) {
        self.channel = channel
        self.type = type
        self.body = body
    }
}

/// Incremental frame splitter for a byte stream.
public struct FrameSplitter {
    public static let maxLength = 33_554_432
    private var buffer = Data()
    public init() {}

    /// Append bytes; returns complete frames. Throws when a length prefix is absurd.
    public mutating func feed(_ data: Data) throws -> [Frame] {
        buffer.append(data)
        var frames: [Frame] = []
        while buffer.count >= 4 {
            let lenBytes = [UInt8](buffer.prefix(4))
            let length = UInt32(bytes: lenBytes)
            if length > FrameSplitter.maxLength { throw WireError.tooLarge }
            guard length >= 2, buffer.count >= 4 + Int(length) else { break }
            let bodyStart = 4 + 2
            let bodyEnd = 4 + Int(length)
            let payload = buffer.subdata(in: bodyStart..<bodyEnd)
            frames.append(Frame(channel: buffer[4], type: buffer[5], body: payload))
            buffer.removeSubrange(0..<bodyEnd)
        }
        return frames
    }
}

public enum Framing {
    public static func encode(_ frame: Frame) -> Data {
        var w = ByteWriter()
        w.u32(UInt32(2 + frame.body.count))
        w.u8(frame.channel)
        w.u8(frame.type)
        w.raw(frame.body)
        return w.data
    }
}

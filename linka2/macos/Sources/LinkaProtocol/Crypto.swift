import CryptoKit
import Foundation

public enum CryptoError: Error {
    case badPublicKey
    case agreementFailed
    case decryptFailed
    case badMac
}

/// HKDF-SHA256 (RFC 5869) on top of CryptoKit HMAC.
public func hkdfSHA256(ikm: Data, salt: Data, info: Data, length: Int) -> Data {
    let prk = HMAC<SHA256>.authenticationCode(for: ikm, using: SymmetricKey(data: salt))
    var out = Data()
    var block = Data()
    var counter: UInt8 = 1
    while out.count < length {
        var msg = block
        msg.append(info)
        msg.append(counter)
        block = Data(HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: prk)))
        out.append(block)
        counter &+= 1
    }
    return out.prefix(length)
}

public func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

public func sasCode(transcript: Data) -> String {
    var input = Data(Proto.sasInfo.utf8)
    input.append(transcript)
    let digest = SHA256.hash(data: input)
    let bytes = [UInt8](digest.prefix(4))
    let value = UInt32(bytes: bytes) % 1_000_000
    return String(format: "%06u", value)
}

public struct SessionKeys {
    public var hostToClient: SymmetricKey
    public var clientToHost: SymmetricKey
    public var confirm: SymmetricKey

    public init(okm: Data) {
        hostToClient = SymmetricKey(data: okm.prefix(32))
        clientToHost = SymmetricKey(data: okm.subdata(in: 32..<64))
        confirm = SymmetricKey(data: okm.subdata(in: 64..<96))
    }

    public func macHost(transcript: Data) -> Data {
        var msg = Data("host".utf8); msg.append(transcript)
        return Data(HMAC<SHA256>.authenticationCode(for: msg, using: confirm))
    }
    public func macClient(transcript: Data) -> Data {
        var msg = Data("client".utf8); msg.append(transcript)
        return Data(HMAC<SHA256>.authenticationCode(for: msg, using: confirm))
    }
}

/// Derive session keys from an ECDH agreement + pairing secret (mode 2 only).
public func deriveKeys(sharedSecretZ: Data, pairSecret: Data?, transcript: Data) -> SessionKeys {
    var ikm = sharedSecretZ
    if let pairSecret { ikm.append(pairSecret) }
    let okm = hkdfSHA256(ikm: ikm, salt: transcript, info: Data(Proto.keysInfo.utf8), length: 96)
    return SessionKeys(okm: okm)
}

/// Per-direction AES-256-GCM frame cipher (nonce = u64 seq LE || 4 zero bytes).
public struct FrameCipher {
    public private(set) var seq: UInt64 = 0
    private let key: SymmetricKey
    public init(key: SymmetricKey) { self.key = key }

    public mutating func seal(channel: UInt8, type: UInt8, body: Data) -> Data {
        let nonce = makeNonce(seq)
        seq &+= 1
        let sealed = try! AES.GCM.seal(body, using: key, nonce: nonce, authenticating: Data([channel, type]))
        return sealed.ciphertext + sealed.tag
    }

    public mutating func open(channel: UInt8, type: UInt8, body: Data) throws -> Data {
        guard body.count >= 16 else { throw CryptoError.decryptFailed }
        let ciphertext = body.prefix(body.count - 16)
        let tag = body.suffix(16)
        let box = try AES.GCM.SealedBox(nonce: makeNonce(seq), ciphertext: ciphertext, tag: tag)
        let plain = try AES.GCM.open(box, using: key, authenticating: Data([channel, type]))
        seq &+= 1
        return plain
    }

    private func makeNonce(_ seq: UInt64) -> AES.GCM.Nonce {
        var nonceData = Data(seq.littleEndian.bytes)
        nonceData.append(contentsOf: [0, 0, 0, 0])
        return try! AES.GCM.Nonce(data: nonceData)
    }
}

public typealias ECPrivateKey = P256.KeyAgreement.PrivateKey

public func newEphemeralKey() -> ECPrivateKey { ECPrivateKey() }

public func publicKeyBytes(_ key: ECPrivateKey) -> Data {
    key.publicKey.x963Representation
}

public func sharedSecretZ(privateKey: ECPrivateKey, peerPublicBytes: Data) throws -> Data {
    guard let peer = try? P256.KeyAgreement.PublicKey(x963Representation: peerPublicBytes) else {
        throw CryptoError.badPublicKey
    }
    let shared: SharedSecret
    do {
        shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
    } catch {
        throw CryptoError.agreementFailed
    }
    return shared.withUnsafeBytes { Data($0) }
}

public func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for (x, y) in zip(a, b) { diff |= x ^ y }
    return diff == 0
}

public func randomBytes(_ n: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: n)
    let status = SecRandomCopyBytes(kSecRandomDefault, n, &bytes)
    precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
    return Data(bytes)
}

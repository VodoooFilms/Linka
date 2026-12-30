import Foundation

public enum HandshakeEvent {
    case send(Frame)
    case needSasConfirmation(code: String)
    case completed(keys: SessionKeys, authMode: AuthMode, peerId: Data, peerName: String, pairSecretToSend: Data?)
    case failed(reason: UInt8)
}

public enum FailReason {
    public static let badVersion: UInt8 = 1
    public static let authRequired: UInt8 = 2
    public static let unknownHost: UInt8 = 3
    public static let badMac: UInt8 = 4
    public static let userRejected: UInt8 = 5
    public static let busy: UInt8 = 6
    public static let badCommit: UInt8 = 7
}

func controlFrame(_ type: ControlType, _ body: Data = Data()) -> Frame {
    Frame(channel: Channel.control.rawValue, type: type.rawValue, body: body)
}

func authFailFrame(_ reason: UInt8) -> Frame {
    controlFrame(.authFail, Data([reason]))
}

func transcriptOf(helloCBody: Data, helloHBody: Data, revealBody: Data) -> Data {
    var input = helloCBody
    input.append(helloHBody)
    input.append(revealBody)
    return sha256(input)
}

/// Host side of the handshake. Feed frames with `onHelloC` / `onReveal` /
/// `onSasOk` / `onAuthC`, answer SAS prompts with `userConfirmed`.
public final class HostHandshake {
    public enum State { case awaitingHelloC, awaitingReveal, awaitingUser, awaitingSasOk, awaitingAuthC, done, failed }
    public private(set) var state: State = .awaitingHelloC
    public private(set) var authMode: AuthMode = .sas
    public private(set) var deviceId = Data()
    public private(set) var deviceName = ""
    public private(set) var keys: SessionKeys?

    private let hostId: Data
    private let hostName: String
    private let hostOs: String
    private let privateKey: ECPrivateKey
    private let hostNonce: Data
    private let pairSecretLookup: (Data) -> Data?
    // QR2 uses the QR secret as a one-time PSK. Only the marker goes on the wire.
    private let pairingTokenProvider: (() -> Data?)?
    private var qrSecret: Data?
    public var needsPair: Bool { authMode == .sas || qrSecret != nil }

    private var helloCBody = Data()
    private var helloHBody = Data()
    private var helloC: HelloC?

    public init(hostId: Data, hostName: String, hostOs: String,
                privateKey: ECPrivateKey = newEphemeralKey(),
                hostNonce: Data = randomBytes(32),
                pairSecretLookup: @escaping (Data) -> Data?,
                pairingTokenProvider: (() -> Data?)? = nil) {
        self.hostId = hostId; self.hostName = hostName; self.hostOs = hostOs
        self.privateKey = privateKey; self.hostNonce = hostNonce
        self.pairSecretLookup = pairSecretLookup
        self.pairingTokenProvider = pairingTokenProvider
    }

    public func onHelloC(body: Data) -> [HandshakeEvent] {
        guard state == .awaitingHelloC, let hello = try? HelloC(body: body) else {
            state = .failed; return [.send(authFailFrame(FailReason.badVersion)), .failed(reason: FailReason.badVersion)]
        }
        helloC = hello; helloCBody = body
        deviceId = hello.deviceId; deviceName = hello.deviceName
        guard hello.authRequired else { return fail(FailReason.authRequired) }
        let suffix = body.dropFirst(hello.encode().count)
        if suffix == Data("QR2".utf8) {
            guard let token = pairingTokenProvider?(), token.count == 32 else { return fail(FailReason.unknownHost) }
            qrSecret = token
            authMode = .paired
        } else if let secret = pairSecretLookup(hello.deviceId), secret.count == 32 {
            authMode = .paired
        } else {
            // Only the developer CLI accepts pairing by a manually compared code.
            guard pairingTokenProvider == nil else { return fail(FailReason.unknownHost) }
            authMode = .sas
        }
        let helloH = HelloH(hostId: hostId, hostName: hostName, hostOs: hostOs, authMode: authMode,
                            hostPub: publicKeyBytes(privateKey), hostNonce: hostNonce)
        helloHBody = helloH.encode()
        state = .awaitingReveal
        return [.send(controlFrame(.helloH, helloHBody))]
    }

    public func onReveal(body: Data) -> [HandshakeEvent] {
        guard state == .awaitingReveal, let hello = helloC else { return fail(FailReason.badCommit) }
        guard constantTimeEqual(sha256(body), hello.clientCommit) else { return fail(FailReason.badCommit) }
        let transcript = transcriptOf(helloCBody: helloCBody, helloHBody: helloHBody, revealBody: body)
        do {
            let z = try sharedSecretZ(privateKey: privateKey, peerPublicBytes: hello.clientPub)
            let psk = authMode == .paired ? (qrSecret ?? pairSecretLookup(hello.deviceId)) : nil
            keys = deriveKeys(sharedSecretZ: z, pairSecret: psk, transcript: transcript)
        } catch {
            return fail(FailReason.badVersion)
        }
        pendingTranscript = transcript
        pendingAuthH = keys!.macHost(transcript: transcript)
        if authMode == .sas {
            state = .awaitingUser
            return [.needSasConfirmation(code: sasCode(transcript: transcript))]
        }
        state = .awaitingAuthC
        return [.send(controlFrame(.authH, pendingAuthH!))]
    }

    public func userConfirmed(_ ok: Bool) -> [HandshakeEvent] {
        guard state == .awaitingUser else { return [] }
        if !ok { return fail(FailReason.userRejected) }
        state = .awaitingSasOk
        return [.send(controlFrame(.sasOk)), .send(controlFrame(.authH, pendingAuthH!))]
    }

    public func onSasOk() -> [HandshakeEvent] {
        if state == .awaitingSasOk { state = .awaitingAuthC }
        return []
    }

    public func onAuthC(body: Data) -> [HandshakeEvent] {
        guard state == .awaitingAuthC || state == .awaitingSasOk, let keys, let hello = helloC else { return fail(FailReason.badMac) }
        guard constantTimeEqual(keys.macClient(transcript: pendingTranscript), body) else { return fail(FailReason.badMac) }
        state = .done
        return [.completed(keys: keys, authMode: authMode, peerId: hello.deviceId, peerName: hello.deviceName, pairSecretToSend: nil)]
    }

    // Stored during onReveal so later steps don't need every body again.
    private var pendingAuthH: Data?
    private var pendingTranscript = Data()

    private func fail(_ reason: UInt8) -> [HandshakeEvent] {
        state = .failed
        return [.send(authFailFrame(reason)), .failed(reason: reason)]
    }

    /// PAIR frame (first encrypted client frame in mode 1) body checker helper.
    public static func acceptPair(body: Data) -> Data? {
        body.count == 32 ? body : nil
    }
}

/// Client side of the handshake.
public final class ClientHandshake {
    public enum State { case idle, awaitingHelloH, awaitingUser, awaitingAuthH, done, failed }
    public private(set) var state: State = .idle
    public private(set) var authMode: AuthMode = .sas
    public private(set) var hostId = Data()
    public private(set) var hostName = ""
    public private(set) var keys: SessionKeys?
    public private(set) var pairSecretToStore: Data?

    private let deviceId: Data
    private let deviceName: String
    private let link: Link
    private let privateKey: ECPrivateKey
    private let clientNonce: Data
    private let storedPairSecret: Data?
    private let makePairSecret: () -> Data

    private var helloCBody = Data()
    private var helloHBody = Data()
    private var transcript = Data()

    public init(deviceId: Data, deviceName: String, link: Link,
                privateKey: ECPrivateKey = newEphemeralKey(),
                clientNonce: Data = randomBytes(32),
                storedPairSecret: Data?,
                makePairSecret: @escaping () -> Data = { randomBytes(32) }) {
        self.deviceId = deviceId; self.deviceName = deviceName; self.link = link
        self.privateKey = privateKey; self.clientNonce = clientNonce
        self.storedPairSecret = storedPairSecret
        self.makePairSecret = makePairSecret
    }

    public var authRequired: Bool { link == .network }

    public func start() -> Frame {
        let hello = HelloC(deviceId: deviceId, deviceName: deviceName, link: link,
                           authRequired: authRequired, clientPub: publicKeyBytes(privateKey),
                           clientCommit: sha256(clientNonce))
        helloCBody = hello.encode()
        state = .awaitingHelloH
        return controlFrame(.helloC, helloCBody)
    }

    public func onHelloH(body: Data) -> [HandshakeEvent] {
        guard state == .awaitingHelloH, let hello = try? HelloH(body: body) else {
            state = .failed; return [.send(authFailFrame(FailReason.badVersion)), .failed(reason: FailReason.badVersion)]
        }
        if hello.authMode == .none && authRequired {
            state = .failed; return [.send(authFailFrame(FailReason.authRequired)), .failed(reason: FailReason.authRequired)]
        }
        if hello.authMode == .paired && storedPairSecret == nil {
            state = .failed; return [.send(authFailFrame(FailReason.unknownHost)), .failed(reason: FailReason.unknownHost)]
        }
        helloHBody = body
        hostId = hello.hostId; hostName = hello.hostName
        authMode = hello.authMode
        transcript = transcriptOf(helloCBody: helloCBody, helloHBody: helloHBody, revealBody: clientNonce)
        do {
            let z = try sharedSecretZ(privateKey: privateKey, peerPublicBytes: hello.hostPub)
            let psk = authMode == .paired ? storedPairSecret : nil
            keys = deriveKeys(sharedSecretZ: z, pairSecret: psk, transcript: transcript)
        } catch {
            state = .failed; return [.send(authFailFrame(FailReason.badVersion)), .failed(reason: FailReason.badVersion)]
        }
        if authMode == .sas {
            state = .awaitingUser
            return [.send(controlFrame(.reveal, clientNonce)), .needSasConfirmation(code: sasCode(transcript: transcript))]
        }
        state = .awaitingAuthH
        return [.send(controlFrame(.reveal, clientNonce))]
    }

    public func userConfirmed(_ ok: Bool) -> [HandshakeEvent] {
        guard state == .awaitingUser else { return [] }
        if !ok {
            state = .failed
            return [.send(authFailFrame(FailReason.userRejected)), .failed(reason: FailReason.userRejected)]
        }
        state = .awaitingAuthH
        return [.send(controlFrame(.sasOk))]
    }

    public func onSasOk() -> [HandshakeEvent] { [] }

    public func onAuthH(body: Data) -> [HandshakeEvent] {
        guard state == .awaitingAuthH, let keys else { return [] }
        guard constantTimeEqual(keys.macHost(transcript: transcript), body) else {
            state = .failed
            return [.send(authFailFrame(FailReason.badMac)), .failed(reason: FailReason.badMac)]
        }
        state = .done
        var pairToSend: Data?
        if authMode == .sas {
            pairToSend = makePairSecret()
            pairSecretToStore = pairToSend
        }
        return [
            .send(controlFrame(.authC, keys.macClient(transcript: transcript))),
            .completed(keys: keys, authMode: authMode, peerId: hostId, peerName: hostName, pairSecretToSend: pairToSend),
        ]
    }
}

import CryptoKit
import Foundation
import CoreGraphics
import LinkaHost
import LinkaProtocol

// linka-check — self-contained assertion harness: `swift run linka-check`.
// Exits non-zero on any failure. Covers wire, crypto vectors (shared/vectors.json),
// the SAS + paired handshakes in-process, mode grants and the profile store.

var checks = 0
var failures = 0

func check(_ condition: Bool, _ message: String) {
    checks += 1
    if !condition {
        failures += 1
        print("  FAIL: \(message)")
    }
}

func run(_ name: String, _ body: () throws -> Void) {
    print("• \(name)")
    do { try body() } catch {
        failures += 1
        print("  FAIL: threw \(error)")
    }
}

extension Data {
    init(hex: String) {
        var bytes = [UInt8]()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            bytes.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        self = Data(bytes)
    }
}

func symmetricKeyBytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

func vectors() throws -> [String: Any] {
    let file = URL(fileURLWithPath: #filePath)
    let root = file.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appendingPathComponent("shared/vectors.json"))
    return try JSONSerialization.jsonObject(with: data) as! [String: Any]
}

func sentFrame(_ events: [HandshakeEvent], type: UInt8? = nil) -> Frame? {
    events.compactMap { if case .send(let f) = $0 { return f }; return nil }
        .first { type == nil || $0.type == type }
}
func sasCodeOf(_ events: [HandshakeEvent]) -> String? {
    events.compactMap { if case .needSasConfirmation(let c) = $0 { return c }; return nil }.first
}

// MARK: - Wire & framing

run("wire + framing round trip") {
    var w = ByteWriter()
    w.u8(0xAB); w.u16(513); w.i16(-2); w.u32(70000); w.u64(1 << 40); w.f32(59.94)
    w.str("héllo"); w.blob(Data([1, 2, 3]))
    var r = ByteReader(w.data)
    check(try r.u8() == 0xAB, "u8"); check(try r.u16() == 513, "u16"); check(try r.i16() == -2, "i16")
    check(try r.u32() == 70000, "u32"); check(try r.u64() == 1 << 40, "u64")
    check(abs(try r.f32() - 59.94) < 0.001, "f32")
    check(try r.str() == "héllo", "str"); check(try r.blob() == Data([1, 2, 3]), "blob")
    check(r.isAtEnd, "at end")

    let frame = Frame(channel: 1, type: 0x20, body: Data([9, 9, 9]))
    var splitter = FrameSplitter()
    check(try splitter.feed(Framing.encode(frame)) == [frame], "frame decode")
    var splitter2 = FrameSplitter()
    let encoded = Framing.encode(frame)
    check(try splitter2.feed(encoded.prefix(3)).isEmpty, "split feed part 1")
    check(try splitter2.feed(encoded.dropFirst(3)) == [frame], "split feed part 2")
}

// MARK: - Crypto vectors

run("crypto vectors vs shared/vectors.json") {
    let v = try vectors()
    func hex(_ k: String) -> Data { Data(hex: v[k] as! String) }
    let clientPriv = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex("clientPrivHex"))
    let hostPriv = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex("hostPrivHex"))
    check(clientPriv.publicKey.x963Representation == hex("clientPubHex"), "client pub")
    check(hostPriv.publicKey.x963Representation == hex("hostPubHex"), "host pub")

    let clientNonce = Data(repeating: 0xAA, count: 32)
    let helloC = HelloC(deviceId: Data((0..<16).map { UInt8($0) }), deviceName: "Pixel 8",
                        link: .network, authRequired: true,
                        clientPub: hex("clientPubHex"), clientCommit: sha256(clientNonce))
    check(helloC.encode() == hex("helloCBodyHex"), "HELLO_C body")
    let helloH = HelloH(hostId: Data((100..<116).map { UInt8($0) }), hostName: "MacBook", hostOs: "macOS 26",
                        authMode: .sas, hostPub: hex("hostPubHex"), hostNonce: Data(repeating: 0xBB, count: 32))
    check(helloH.encode() == hex("helloHBodyHex"), "HELLO_H body")

    var transcriptInput = helloC.encode(); transcriptInput.append(helloH.encode()); transcriptInput.append(clientNonce)
    let transcript = sha256(transcriptInput)
    check(transcript == hex("transcriptHex"), "transcript")
    check(sasCode(transcript: transcript) == (v["sasCode"] as! String), "sas from vectors")
    check(sasCode(transcript: transcript) == "695936", "sas fixed value")

    let z = try sharedSecretZ(privateKey: clientPriv, peerPublicBytes: hex("hostPubHex"))
    check(z == hex("sharedSecretHex"), "shared secret Z")
    let keys = deriveKeys(sharedSecretZ: z, pairSecret: nil, transcript: transcript)
    check(symmetricKeyBytes(keys.hostToClient) == hex("kH2CHex"), "k_h2c")
    check(symmetricKeyBytes(keys.clientToHost) == hex("kC2HHex"), "k_c2h")
    check(symmetricKeyBytes(keys.confirm) == hex("kConfirmHex"), "k_confirm")
    check(keys.macHost(transcript: transcript) == hex("hostMacHex"), "host mac")
    check(keys.macClient(transcript: transcript) == hex("clientMacHex"), "client mac")

    var seal = FrameCipher(key: keys.hostToClient)
    var open = FrameCipher(key: keys.hostToClient)
    let body = Data("hola".utf8)
    let sealed = seal.seal(channel: 1, type: 0x20, body: body)
    check(try open.open(channel: 1, type: 0x20, body: sealed) == body, "frame cipher round trip")
}

// MARK: - Handshakes in-process

run("handshake SAS (mode 1) end-to-end") {
    let deviceId = Data((0..<16).map { UInt8($0) })
    let hostId = Data((100..<116).map { UInt8($0) })
    let pairSecret = Data(repeating: 7, count: 32)
    let client = ClientHandshake(deviceId: deviceId, deviceName: "Pixel", link: .network,
                                 storedPairSecret: nil, makePairSecret: { pairSecret })
    let host = HostHandshake(hostId: hostId, hostName: "MacBook", hostOs: "macOS",
                             pairSecretLookup: { _ in nil })

    let helloHFrame = sentFrame(host.onHelloC(body: client.start().body))!
    let clientEvents = client.onHelloH(body: helloHFrame.body)
    let revealFrame = sentFrame(clientEvents)!
    let clientCode = sasCodeOf(clientEvents)

    let hostEvents = host.onReveal(body: revealFrame.body)
    check(sasCodeOf(hostEvents) == clientCode, "SAS codes match")
    check(clientCode?.count == 6, "SAS is 6 digits")

    _ = client.userConfirmed(true)
    let authH = sentFrame(host.userConfirmed(true), type: ControlType.authH.rawValue)!
    _ = host.onSasOk()

    let clientDone = client.onAuthH(body: authH.body)
    let authC = sentFrame(clientDone, type: ControlType.authC.rawValue)!
    let clientSecret = clientDone.compactMap { event -> Data? in
        if case .completed(_, _, _, _, let secret) = event { return secret }; return nil
    }.first ?? nil
    check(clientSecret == pairSecret, "client generated pair secret")

    let hostDone = host.onAuthC(body: authC.body)
    let completed = hostDone.compactMap { event -> (SessionKeys, AuthMode, Data)? in
        if case .completed(let k, let m, let id, _, _) = event { return (k, m, id) }; return nil
    }.first
    check(completed != nil, "host completed")
    check(completed?.1 == .sas, "host mode is SAS")
    check(completed?.2 == deviceId, "host peer id")
    check(completed.map { symmetricKeyBytes($0.0.hostToClient) } == client.keys.map { symmetricKeyBytes($0.hostToClient) }, "keys h2c match")
    check(completed.map { symmetricKeyBytes($0.0.clientToHost) } == client.keys.map { symmetricKeyBytes($0.clientToHost) }, "keys c2h match")
}

run("handshake paired (mode 2) skips SAS") {
    let secret = Data(repeating: 9, count: 32)
    let client = ClientHandshake(deviceId: Data(repeating: 1, count: 16), deviceName: "Pixel",
                                 link: .network, storedPairSecret: secret)
    let host = HostHandshake(hostId: Data(repeating: 2, count: 16), hostName: "Mac", hostOs: "macOS",
                             pairSecretLookup: { _ in secret })
    let helloH = sentFrame(host.onHelloC(body: client.start().body))!
    let clientEvents = client.onHelloH(body: helloH.body)
    check(sasCodeOf(clientEvents) == nil, "client: no SAS prompt")
    let reveal = sentFrame(clientEvents)!
    let hostEvents = host.onReveal(body: reveal.body)
    check(sasCodeOf(hostEvents) == nil, "host: no SAS prompt")
    let authH = sentFrame(hostEvents)!
    let done = client.onAuthH(body: authH.body)
    check(done.contains { if case .completed = $0 { return true }; return false }, "client completes paired")
}

// MARK: - Mode grants

run("mode grants (360p ControlView, Extend, fallbacks)") {
    func req(appMode: AppMode, w: UInt16 = 0, h: UInt16 = 0, hz: UInt16 = 0, flags: UInt8 = 0) -> ConfigReq {
        ConfigReq(width: w, height: h, refreshHz: hz, codec: 1, bitrateKbps: 0, quality: 50, flags: flags, appMode: appMode)
    }
    let env = HostEnvironment(virtualDisplayAvailable: true, mainDisplayPoints: (1920, 1080))
    let control = ModeGrants.grant(req: req(appMode: .controlView, w: 640, h: 640), info: nil, env: env, streamId: 1)
    check(control.width == 640 && control.height == 360, "ControlView is 640x360")
    check(control.fps == 20, "ControlView fps 20")
    check(control.mirror, "ControlView mirrors")
    check(control.flags & FrameFlag.clientCursor == FrameFlag.clientCursor, "ControlView clientCursor")
    check(control.hostCaps & HostCap.trackpadInput == HostCap.trackpadInput, "ControlView trackpad cap")
    check(control.bitrateKbps > 300, "ControlView bitrate sane")

    let extend = ModeGrants.grant(req: req(appMode: .extend, hz: 30, flags: FrameFlag.hidpi), info: nil, env: env, streamId: 1)
    check(extend.width == 1920 && extend.height == 1080, "Extend native size")
    check(extend.fps == 30, "Extend fps 30")
    check(extend.useVirtualDisplay, "Extend uses virtual display")
    check(extend.logicalW == 960, "Extend hidpi logical")

    let noVirtual = HostEnvironment(virtualDisplayAvailable: false, mainDisplayPoints: (1920, 1080))
    let fallback = ModeGrants.grant(req: req(appMode: .extend, hz: 30), info: nil, env: noVirtual, streamId: 1)
    check(!fallback.mirror && !fallback.useVirtualDisplay, "no silent mirror")
    check(fallback.flags & FrameFlag.mirror == 0, "no mirror flag")
    check(fallback.notices.contains { $0.code == 3 }, "fallback NOTICE 3")

    let info = DeviceInfo(screenW: 2560, screenH: 1440, xdpi: 160, ydpi: 160, maxRefresh: 60,
                          codecs: 1, maxDecodeW: 1920, maxDecodeH: 1080, model: "Pixel", osVersion: "16")
    let clamped = ModeGrants.grant(req: req(appMode: .extend, hz: 30), info: info, env: env, streamId: 1)
    check(clamped.width == 1920 && clamped.height == 1080, "Extend clamped to decoder")
    check(clamped.notices.contains { $0.code == 4 }, "clamp NOTICE 4")
}

run("QR2 and saved pairing are independent of capture permission") {
    let token = Data(repeating: 0x5A, count: 32)
    let priv = newEphemeralKey(), nonce = randomBytes(32)
    var hello = HelloC(deviceId: randomBytes(16), deviceName: "Teléfono", link: .network,
        authRequired: true, clientPub: publicKeyBytes(priv), clientCommit: sha256(nonce))
    func makeHost() -> HostHandshake {
        HostHandshake(hostId: randomBytes(16), hostName: "Mac", hostOs: "macOS",
            pairSecretLookup: { _ in nil }, pairingTokenProvider: { token })
    }
    let host = makeHost()
    var body = hello.encode()
    body.append(Data("QR2".utf8))
    let reply = sentFrame(host.onHelloC(body: body))!
    let remote = try HelloH(body: reply.body)
    check(remote.authMode == .paired && host.needsPair, "fresh QR uses proof and persists a new pairing")
    let transcript = sha256(body + reply.body + nonce)
    let z = try sharedSecretZ(privateKey: priv, peerPublicBytes: remote.hostPub)
    let keys = deriveKeys(sharedSecretZ: z, pairSecret: token, transcript: transcript)
    let auth = sentFrame(host.onReveal(body: nonce))
    check(auth?.body == keys.macHost(transcript: transcript), "QR proof matches")
    _ = host.onAuthC(body: keys.macClient(transcript: transcript))
    check(host.state == .done, "QR session completes")
    let unknown = makeHost()
    _ = unknown.onHelloC(body: hello.encode())
    check(unknown.state == .failed, "unknown phone needs a QR")
    hello.authRequired = false
    let unauthenticated = makeHost()
    _ = unauthenticated.onHelloC(body: hello.encode())
    check(unauthenticated.state == .failed, "network never disables authentication")
}

run("monitor rotation, preview isolation and long sessions") {
    let env = HostEnvironment(virtualDisplayAvailable: true, mainDisplayPoints: (1920,1080))
    let phone = DeviceInfo(screenW: 720, screenH: 1600, xdpi: 300, ydpi: 300, maxRefresh: 60,
        codecs: 1, maxDecodeW: 3840, maxDecodeH: 3840, model: "Android", osVersion: "16")
    func grant(_ mode: AppMode, _ info: DeviceInfo) -> Grant {
        let req = ConfigReq(width: 0, height: 0, refreshHz: 60, codec: 1, bitrateKbps: 0,
            quality: 75, flags: 0, appMode: mode)
        return ModeGrants.grant(req: req, info: info, env: env, streamId: 1)
    }
    var wide = phone
    wide.screenW = 1600
    wide.screenH = 720
    let monitor = grant(.extend, phone)
    check(monitor.width == 720 && monitor.height == 1600 && monitor.fps == 30 && !monitor.mirror, "native upright")
    check(monitor.bitrateKbps == 5760 && monitor.flags & FrameFlag.clientCursor == 0, "monitor color pipeline")
    let rotated = grant(.extend, wide)
    check(rotated.width == 1600 && rotated.height == 720, "native landscape")
    let pad = grant(.controlView, wide)
    check(pad.width == 640 && pad.height == 360 && pad.fps == 20 && pad.bitrateKbps == 768, "light preview")
    for mode in [AppMode.controlView, .extend] {
        for owned in [false,true] {
            check(ModeGrants.needsRotation(mode: mode, owned: owned, current: (720,1600), phone: (1600,720))
                == (mode == .extend && owned), "rotation requires owned display")
        }
    }
    check(!ModeGrants.needsRotation(mode: .extend, owned: true, current: (720,1600), phone: (720,1550)), "skip transient insets")
    check((0..<10000).allSatisfy { i in
        let g = grant(i % 2 == 0 ? .extend : .controlView, i % 4 < 2 ? phone : wide)
        return i % 2 == 0 ? g.useVirtualDisplay && g.fps == 30 : g.mirror && g.fps == 20
    }, "repeated negotiation keeps modes separate")
}

run("monitor policy (no physical changes)") {
    func state(_ mode: Int32 = 20, preferred: Int32? = 20, mirrored: Bool = false,
               online: Set<UInt32> = [3], main: UInt32 = 3) -> DisplaySafety {
        DisplaySafety(id: main, mode: mode, defaultMode: preferred,
            bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            pixels: CGSize(width: 1920, height: 1080), refresh: 60, mirrored: mirrored, online: online)
    }
    for candidate in [true,false] {
        check(SavedArrangement.compatible(state(preferred:18),candidates:[candidate]) == candidate, "restore saved axis")
    }
    check(SavedArrangement.compatible(state(),candidates:[]) == nil, "no saved match")
    check(SavedArrangement.compatible(state(),candidates:[true,false]) == nil, "conflicting layouts")
    check(SavedArrangement.compatible(state(mirrored:true),candidates:[false]) == nil, "no mirrored reconnect")
    check(SavedArrangement.compatible(state(online:[3,4]),candidates:[true]) == nil, "no additional display")
    check(!state(preferred: 18).allowsCreation, "1920x1080 mode 20 vs default 1280x1024 mode 18")
    check(!state(preferred: nil).allowsCreation, "unknown default fails closed")
    check(!state(mirrored: true).allowsCreation, "no mirrored output")
    check(!state(online: [3,5]).allowsCreation, "no ambiguous topology")
    check(state().accepts(state(online: [3,4]), virtual: 4), "distinct isolated display")
    check(!state().accepts(state(18, online: [3,4]), virtual: 4), "drop if mode changed")
    check(!state().accepts(state(online: [3,4], main: 4), virtual: 4), "drop if primary changed")
    check(!state().accepts(state(online: [3,4]), virtual: 3), "never accept main as virtual")
    check(KeyMap.keyCode(hidUsage: 6) == 8 && KeyMap.keyCode(hidUsage: 0x1D) == 6, "C and Z key mapping")
}

// MARK: - Profile store

run("profile store persistence") {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linka-check-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let deviceId = Data(repeating: 0x42, count: 16)
    let secret = Data(repeating: 0x24, count: 32)

    let store = ProfileStore(directory: dir)
    var profile = store.profile(for: deviceId)
    profile.lastMode = .extend
    profile.side = "left"
    profile.trackpadGain = 1.6
    store.save(profile, for: deviceId)
    store.setPairSecret(secret, for: deviceId)
    let hostId = store.hostId

    let reopened = ProfileStore(directory: dir)
    check(reopened.hostId == hostId && hostId.count == 16, "host id stable")
    check(reopened.profile(for: deviceId).lastMode == .extend, "lastMode persisted")
    check(reopened.profile(for: deviceId).side == "left", "side persisted")
    check(abs(reopened.profile(for: deviceId).trackpadGain - 1.6) < 0.001, "gain persisted")
    check(reopened.pairSecret(for: deviceId) == secret, "pair secret persisted")
    check(reopened.pairSecret(for: Data(repeating: 1, count: 16)) == nil, "unknown device has no secret")
}

run("phone orientation, system rotation and relative trackpad") {
    check(PhoneOrientation.auto.size(width: 720, height: 1600) == (720, 1600), "follow sensor")
    check(PhoneOrientation.portrait.size(width: 1600, height: 720) == (720, 1600), "portrait override")
    check(PhoneOrientation.landscape.size(width: 720, height: 1600) == (1600, 720), "landscape override")
    let layout = DisplayLayout(pixels: CGSize(width: 1440, height: 3200),
                               desktop: CGSize(width: 1600, height: 720), angle: 90)
    check(layout.width == 3200 && layout.height == 1440 && layout.logicalW == 1600, "rotated HiDPI")
    let rect = CGRect(x: -800, y: 0, width: 800, height: 400)
    let start = CGPoint(x: -300, y: 200)
    func packet(_ action: UInt8, _ dx: Float) throws -> RelativePointer {
        var w = ByteWriter()
        w.u32(42); w.u8(action); w.u8(0); w.f32(dx); w.f32(-0.25)
        return try RelativePointer(body: w.data)
    }
    let move = try packet(0, 0.125)
    check(move.stream == 42 && move.destination(from: start, in: rect) == CGPoint(x: -200, y: 100), "cursor delta")
    let click = try packet(1, 0.125)
    check(click.destination(from: start, in: rect) == start, "tap without jump")
    let edge = try packet(0, 1)
    check(edge.destination(from: start, in: rect).x == -1, "stay inside display")
    check((try? packet(0, .nan)) == nil, "invalid delta")
}

run("automatic capture recovery") {
    var recovery = CaptureRecovery()
    let delays = (0..<8).map { _ in recovery.nextDelay() }
    check(delays == [0.5, 1, 2, 4, 8, 15, 15, 15], "slow down retries during persistent failures")
    recovery.reset()
    check(recovery.nextDelay() == 0.5, "recover quickly after a successful stream")
}

run("virtual display bootstrap") {
    check(VirtualDisplay.canRegister(primary: false, online: false, mirrored: true, registered: false), "bootstrap offline object with transient mirror flag")
    check(!VirtualDisplay.canRegister(primary: false, online: true, mirrored: true, registered: false), "protect live mirror")
    check(!VirtualDisplay.canRegister(primary: true, online: false, mirrored: false, registered: false), "protect main even at creation")
    check(!VirtualDisplay.canRegister(primary: false, online: false, mirrored: true, registered: true), "protect previously registered mirror")
    check(VirtualDisplay.canRegister(primary: false, online: true, mirrored: false, registered: true), "allow independent rotation")
}

run("virtual profile stability") {
    let portraitMM = VirtualDisplay.physicalSize(width: 720, height: 1600)
    let landscapeMM = VirtualDisplay.physicalSize(width: 1600, height: 720)
    check(abs(portraitMM.width / portraitMM.height - 0.45) < 0.0001, "portrait descriptor keeps phone aspect")
    check(landscapeMM.width == portraitMM.height && landscapeMM.height == portraitMM.width, "landscape descriptor mirrors dimensions")
    check(VirtualDisplay.startupSize(width:720,height:1600,lastLandscape:true) == (1600,720), "reconnect landscape first")
    check(VirtualDisplay.startupSize(width:1600,height:720,lastLandscape:false) == (720,1600), "reconnect portrait first")
    check(VirtualDisplay.startupSize(width:720,height:1600,lastLandscape:nil) == (720,1600), "new profile follows device")
    func serial(_ w: Int, _ h: Int, _ alt: Bool, _ mode: ModeSignature = .fullHD) -> UInt32 {
        VirtualDisplay.profileSerial(host: 123, main: mode, width: w, height: h, alternate: alt)
    }
    for alt in [false, true] {
        let id = serial(720, 1600, alt)
        check(id != 0 && id != serial(720, 1600, !alt), "distinct recovery profile")
        check(id != serial(720, 1600, alt, .sxgaFallback), "separate physical resolutions")
        check((0..<100).allSatisfy { serial($0 % 2 == 0 ? 720 : 1600, $0 % 2 == 0 ? 1600 : 720, alt) == id }, "rotation and reconnect preserve identity")
    }
}

run("virtual modes and read-only main display protection") {
    let portrait = CGSize(width: 720, height: 1600)
    let landscape = CGSize(width: 1600, height: 720)
    check(VirtualDisplay.orientations(width: 720, height: 1600) == [portrait, landscape], "portrait first")
    check(VirtualDisplay.orientations(width: 1600, height: 720) == [landscape, portrait], "landscape first")
    check(VirtualDisplay.orientations(width: 800, height: 800).count == 1, "one square mode")
    let full = ModeSignature.fullHD
    let sxga = ModeSignature.sxgaFallback
    let scaled = ModeSignature(width: 960, height: 540, pixelWidth: 1920, pixelHeight: 1080, refresh: 60)
    let other = ModeSignature(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refresh: 59.94)
    check(full.matches(ModeSignature(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refresh: 60.0)), "same resolution matches")
    check(full.matches(other), "59.94 and 60 refresh are equivalent")
    check(!full.matches(scaled), "HiDPI 960x540 points is not 1080p points")
    check(!full.matches(sxga), "1280x1024 is detected as a drop")
    check(!ModeSignature(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refresh: 50).matches(full), "different refresh rates do not match")
    let guard1080 = MainDisplayGuard(id: 1, signature: full)
    check(guard1080.accepts(.init(id: 1, signature: other)), "stable after pairing")
    check(!guard1080.accepts(.init(id: 1, signature: sxga)), "reject SXGA during rotation")
    check(!guard1080.accepts(.init(id: 2, signature: full)), "reject primary replacement")
    check(!guard1080.accepts(nil), "missing mode is not a successful transition")
    check(!guard1080.accepts(.init(id: 1, signature: scaled)), "reject logical scaling")
}

run("bridge protocol, limits and store") {
    // Fixed cross-platform vector (also asserted by Android BridgeTest).
    let id = Data((0..<16).map { UInt8($0) })
    let item = BridgeItem(id: id, source: .phone, kind: .text, timestampMs: 1_700_000_000_000,
                          filename: "", mime: "text/plain", content: Data("hola".utf8))
    let expected = Data(hex: "000102030405060708090a0b0c0d0e0f00000068e5cf8b01000000000a00746578742f706c61696e04000000686f6c61")
    check(item.encode() == expected, "bridge item vector encodes exactly")
    let decoded = try BridgeItem(body: expected)
    check(decoded.encode() == expected, "bridge item round trip")
    check(decoded.id == id && decoded.source == .phone && decoded.kind == .text, "bridge header fields")
    check(decoded.timestampMs == 1_700_000_000_000 && decoded.mime == "text/plain", "bridge metadata fields")
    check(decoded.content == Data("hola".utf8), "bridge raw content")
    // Minor versioning: appended trailing fields are ignored, not fatal.
    var extended = expected; extended.append(contentsOf: [1, 2, 3])
    check((try? BridgeItem(body: extended))?.content == Data("hola".utf8), "trailing bridge fields ignored")
    var bad = expected; bad[17] = 9
    check((try? BridgeItem(body: bad)) == nil, "unknown bridge source rejected")

    let reject = BridgeReject(id: id, message: "File too large")
    check((try? BridgeReject(body: reject.encode()))?.message == "File too large", "bridge reject round trip")
    let monitors = BridgeMonitors(displays: [.init(id: 3, label: "Monitor 1"), .init(id: 50, label: "Monitor 2")])
    check((try? BridgeMonitors(body: monitors.encode()))?.displays == monitors.displays, "bridge monitors round trip")

    // 25 MiB limit: 5x the old 5 MB ceiling, raw binary in one encrypted frame.
    check(BridgeLimits.maxItemBytes == 25 * 1024 * 1024, "limit raised to 25 MiB")
    check(BridgeLimits.maxItemBytes + 1024 + 64 < FrameSplitter.maxLength, "max bridge item fits a 32 MiB frame")
    check(BridgeStore.validate(item) == nil, "valid text accepted")
    let empty = BridgeItem(id: id, source: .pc, kind: .file, timestampMs: 1, filename: "a", mime: "", content: Data())
    check(BridgeStore.validate(empty) == "Empty bridge item.", "empty item rejected")
    let huge = BridgeItem(id: id, source: .phone, kind: .file, timestampMs: 1, filename: "big.bin",
                          mime: "application/octet-stream", content: Data(count: BridgeLimits.maxItemBytes + 1))
    check(BridgeStore.validate(huge) == "File too large (25.0MB). Maximum is 25MB.", "over-25MiB rejected")
    let badText = BridgeItem(id: id, source: .phone, kind: .text, timestampMs: 1, filename: "",
                             mime: "text/plain", content: Data([0xFF, 0xFE]))
    check(BridgeStore.validate(badText) == "Invalid text message.", "invalid UTF-8 text rejected")
    check(BridgeStore.sanitizeFilename("../../etc/passwd", kind: .file) == "passwd", "path traversal stripped")
    check(BridgeStore.sanitizeFilename("C:\\Users\\a\\foto.png", kind: .image) == "foto.png", "windows path stripped")
    check(BridgeStore.sanitizeFilename("   ", kind: .image) == "image.png", "empty image fallback")
    check(BridgeStore.sanitizeFilename("", kind: .file) == "file", "empty file fallback")

    let store = BridgeStore()
    func make(_ n: UInt8, bytes: Int = 4) -> BridgeItem {
        BridgeItem(id: Data(repeating: n, count: 16), source: .pc, kind: .file, timestampMs: UInt64(n),
                   filename: "f\(n).bin", mime: "application/octet-stream", content: Data(repeating: n, count: bytes))
    }
    for i in 1...BridgeLimits.maxItems {
        if case .failure = store.add(make(UInt8(i))) { check(false, "add item \(i)") } else { check(true, "add item \(i)") }
    }
    check(store.count == 30, "30 items kept")
    let evicting = store.add(make(31))
    guard case .success(let added) = evicting else { check(false, "31st accepted"); return }
    check(store.count == 30 && added.evicted == [Data(repeating: 1, count: 16)], "31st evicts oldest")
    check(store.snapshot().first?.id == Data(repeating: 2, count: 16), "oldest removed from snapshot")
    if case .failure = store.add(make(31)) { check(true, "duplicate id rejected") } else { check(false, "duplicate id rejected") }
    check(store.count == 30, "rejected duplicate does not change feed")

    let big = BridgeStore()
    let one = BridgeItem(id: Data(repeating: 1, count: 16), source: .pc, kind: .file, timestampMs: 1,
                         filename: "a", mime: "", content: Data(count: 25 * 1024 * 1024))
    let two = BridgeItem(id: Data(repeating: 2, count: 16), source: .pc, kind: .file, timestampMs: 2,
                         filename: "b", mime: "", content: Data(count: 25 * 1024 * 1024))
    let three = BridgeItem(id: Data(repeating: 3, count: 16), source: .pc, kind: .file, timestampMs: 3,
                           filename: "c", mime: "", content: Data(count: 15 * 1024 * 1024))
    _ = big.add(one); _ = big.add(two)
    guard case .success(let third) = big.add(three) else { check(false, "third accepted"); return }
    check(third.evicted == [one.id] && big.count == 2, "64 MiB total cap evicts oldest")
    check(big.totalBytes == 40 * 1024 * 1024, "total bytes tracked after eviction")
    big.remove(id: two.id)
    check(big.count == 1 && big.snapshot().first?.id == three.id, "remove by id")
    big.clear()
    check(big.count == 0 && big.totalBytes == 0, "clear empties store")
}

run("Bridge privacy and filename limits") {
    let feed = BridgeStore()
    let a = Data(repeating: 1, count: 16), b = Data(repeating: 2, count: 16)
    _ = feed.add(BridgeItem(id: a, source: .pc, kind: .text, timestampMs: 1, filename: "", mime: "", content: Data("private".utf8)))
    check(!feed.attach(device: a) && feed.count == 1, "initial sync retains queued Mac data")
    check(!feed.attach(device: a) && feed.count == 1, "same phone reconnect")
    check(feed.attach(device: b) && feed.count == 0 && feed.totalBytes == 0, "different phone cannot read old feed")
    for name in [String(repeating: "📎", count: 120) + ".pdf", "a." + String(repeating: "b", count: 250)] {
        check(BridgeStore.sanitizeFilename(name, kind: .file).utf8.count <= 180, "bounded UTF-8 name")
    }
}

run("bridge host session end-to-end (loopback)", bridgeSessionEndToEnd)

run("idle text refresh") {
    check(HostSession.needsIdleRefresh(mode: .extend, repeats: 0), "fresh full frame after motion")
    check(!HostSession.needsIdleRefresh(mode: .extend, repeats: 1), "no repeated full frames while idle")
    check(!HostSession.needsIdleRefresh(mode: .controlView, repeats: 0), "trackpad stays lightweight")
}

print("")
if failures == 0 {
    print("linka-check: \(checks) checks passed")
} else {
    print("linka-check: \(failures) FAILURE(S) in \(checks) checks")
    exit(1)
}

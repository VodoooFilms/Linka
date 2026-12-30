import Foundation
import LinkaHost
import LinkaProtocol
import Network

/// Minimal client that speaks the real wire protocol over loopback: used to
/// exercise HostSession's Bridge handlers (sync, phone/mac items, reject,
/// monitors, clear) without any UI, virtual display or video pipeline.
private final class LoopbackBridgeClient {
    final class Box: @unchecked Sendable {
        var data: Data?
        var ended = false
    }

    let connection: NWConnection
    let queue = DispatchQueue(label: "linka.check.bridge-client")
    var splitter = FrameSplitter()
    var inbox: [Frame] = []
    var encCipher: FrameCipher?
    var decCipher: FrameCipher?
    var encrypted = false
    var ended = false

    init(port: UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                  using: NWParameters(tls: nil, tcp: tcp))
    }

    func start() -> Bool {
        let ready = DispatchSemaphore(value: 0)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed, .cancelled: ready.signal()
            default: break
            }
        }
        connection.start(queue: queue)
        return ready.wait(timeout: .now() + 5) == .success
    }

    func sendWire(_ frame: Frame, encrypted: Bool) {
        var wire = frame
        if encrypted, var cipher = encCipher {
            wire.body = cipher.seal(channel: frame.channel, type: frame.type, body: frame.body)
            encCipher = cipher
        }
        let done = DispatchSemaphore(value: 0)
        connection.send(content: Framing.encode(wire), completion: .contentProcessed { _ in done.signal() })
        _ = done.wait(timeout: .now() + 5)
    }

    private func readMore(timeout: TimeInterval) -> [Frame] {
        let sem = DispatchSemaphore(value: 0)
        let box = Box()
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
            box.data = data
            box.ended = isComplete || error != nil
            sem.signal()
        }
        guard sem.wait(timeout: .now() + timeout) == .success else { return [] }
        if box.ended { ended = true }
        guard let data = box.data, !data.isEmpty else { return [] }
        return (try? splitter.feed(data)) ?? []
    }

    /// Next decrypted frame (answers host PINGs so the 10 s watchdog stays
    /// quiet); non-matching control frames are kept in `inbox`.
    func waitControl(_ type: ControlType, timeout: TimeInterval = 8) -> Frame? {
        if let index = inbox.firstIndex(where: { $0.channel == Channel.control.rawValue && $0.type == type.rawValue }) {
            return inbox.remove(at: index)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while !ended {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            let raw = readMore(timeout: remaining)
            if raw.isEmpty { continue }
            for frame in raw {
                let plain: Frame
                if encrypted, var cipher = decCipher {
                    guard let body = try? cipher.open(channel: frame.channel, type: frame.type, body: frame.body) else {
                        check(false, "client decrypt failed")
                        return nil
                    }
                    decCipher = cipher
                    plain = Frame(channel: frame.channel, type: frame.type, body: body)
                } else {
                    plain = frame
                }
                guard plain.channel == Channel.control.rawValue,
                      let incoming = ControlType(rawValue: plain.type) else {
                    inbox.append(plain)
                    continue
                }
                if incoming == .ping {
                    if let ping = try? PingPong(body: plain.body) {
                        sendWire(Frame(channel: Channel.control.rawValue, type: ControlType.pong.rawValue,
                                       body: ping.encode()), encrypted: encrypted)
                    }
                    continue
                }
                inbox.append(plain)
            }
            // Drain the entire TCP batch before returning a match. Otherwise
            // coalesced frames disappear and the next sequence is out of step.
            if let index = inbox.firstIndex(where: { $0.channel == Channel.control.rawValue && $0.type == type.rawValue }) {
                return inbox.remove(at: index)
            }
        }
        return nil
    }
}

private func waitUntil(_ timeout: TimeInterval = 4, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(20_000)
    }
    return condition()
}

/// Drives a real HostSession over TCP 127.0.0.1 with a paired phone and checks
/// the whole Bridge protocol path (25 MiB limit, feed semantics, no echo).
func bridgeSessionEndToEnd() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linka-check-e2e-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ProfileStore(directory: dir)
    let deviceId = Data((0..<16).map { UInt8($0) })
    let secret = Data(repeating: 0x5A, count: 32)
    store.setPairSecret(secret, for: deviceId)
    let bridgeStore = BridgeStore()
    let pairingToken = Data(repeating: 0x44, count: 32)

    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    let params = NWParameters(tls: nil, tcp: tcp)
    params.allowLocalEndpointReuse = true
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: params)
    let listenerReady = DispatchSemaphore(value: 0)
    // HostSession keeps itself alive through its connection handlers.
    var hostSession: HostSession?
    listener.stateUpdateHandler = { state in
        if case .ready = state { listenerReady.signal() }
    }
    listener.newConnectionHandler = { connection in
        let session = HostSession(connection: connection, store: store, hostName: "Test Mac",
                                  confirmSas: { _, completion in completion(true) },
                                  pairingTokenProvider: { pairingToken }, bridge: bridgeStore)
        hostSession = session
        session.start()
    }
    listener.start(queue: DispatchQueue(label: "linka.check.bridge-listener"))
    defer { listener.cancel() }
    check(listenerReady.wait(timeout: .now() + 5) == .success, "bridge host listener ready")
    guard let port = listener.port?.rawValue else { check(false, "bridge listener port"); return }

    let client = LoopbackBridgeClient(port: port)
    defer { client.connection.cancel() }
    check(client.start(), "bridge client connected")
    _ = waitUntil { hostSession != nil }

    // Paired handshake (no SAS prompt): HELLO_C → HELLO_H → REVEAL → AUTH_H → AUTH_C.
    let hs = ClientHandshake(deviceId: deviceId, deviceName: "Loopback Phone", link: .network,
                             storedPairSecret: secret)
    client.sendWire(hs.start(), encrypted: false)
    guard let helloH = client.waitControl(.helloH) else { check(false, "helloH received"); return }
    let helloEvents = hs.onHelloH(body: helloH.body)
    guard let reveal = sentFrame(helloEvents, type: ControlType.reveal.rawValue) else { check(false, "reveal produced"); return }
    check(!helloEvents.contains { if case .needSasConfirmation = $0 { return true }; return false }, "paired handshake skips SAS")
    client.sendWire(reveal, encrypted: false)
    guard let authH = client.waitControl(.authH) else { check(false, "authH received"); return }
    let doneEvents = hs.onAuthH(body: authH.body)
    guard let authC = sentFrame(doneEvents, type: ControlType.authC.rawValue), let keys = hs.keys else {
        check(false, "client handshake completes"); return
    }
    guard case .done = hs.state else { check(false, "client state done"); return }
    client.encrypted = true
    client.encCipher = FrameCipher(key: keys.clientToHost)
    client.decCipher = FrameCipher(key: keys.hostToClient)
    // AUTH_C is the last plaintext frame; both sides switch to encryption after it.
    client.sendWire(authC, encrypted: false)

    let info = DeviceInfo(screenW: 1080, screenH: 2400, xdpi: 400, ydpi: 400, maxRefresh: 60,
                          codecs: 1, maxDecodeW: 3840, maxDecodeH: 3840, model: "Loopback", osVersion: "15")
    client.sendWire(Frame(channel: Channel.control.rawValue, type: ControlType.deviceInfo.rawValue,
                          body: info.encode()), encrypted: true)

    // A Mac item created before the phone opens Bridge waits in the shared store.
    check(hostSession?.sendBridgeItem(kind: .text, filename: "", mime: "text/plain",
                                      content: Data("from mac before sync".utf8)) == nil, "mac pre-sync item accepted")
    check(waitUntil { bridgeStore.count == 1 }, "mac pre-sync item stored")
    check(hostSession?.sendBridgeItem(kind: .file, filename: "../../evil.bin", mime: "",
                                      content: Data([1, 2, 3, 4])) == nil, "mac file accepted")
    check(waitUntil { bridgeStore.count == 2 }, "mac file stored")
    check(bridgeStore.snapshot().last?.filename == "evil.bin", "host sanitizes mac filename")

    // Phone opens Bridge: SYNC_REQ returns every stored item, oldest first.
    client.sendWire(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeSyncReq.rawValue), encrypted: true)
    guard let first = client.waitControl(.bridgeItem),
          let firstItem = try? BridgeItem(body: first.body) else { check(false, "sync item 1 received"); return }
    check(firstItem.source == .pc && firstItem.kind == .text &&
          String(data: firstItem.content, encoding: .utf8) == "from mac before sync", "sync item 1 is mac text")
    guard let second = client.waitControl(.bridgeItem),
          let secondItem = try? BridgeItem(body: second.body) else { check(false, "sync item 2 received"); return }
    check(secondItem.source == .pc && secondItem.kind == .file && secondItem.filename == "evil.bin" &&
          secondItem.content == Data([1, 2, 3, 4]), "sync item 2 is sanitized mac file")

    check(client.waitControl(.bridgeReceipt)?.body.isEmpty == true, "sync completion")
    client.sendWire(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeSyncReq.rawValue), encrypted: true)
    check(client.waitControl(.bridgeItem)?.body == first.body, "reopen Bridge restores first item")
    check(client.waitControl(.bridgeItem)?.body == second.body, "reopen Bridge restores second item")
    check(client.waitControl(.bridgeReceipt)?.body.isEmpty == true, "reopen Bridge completes")
    client.sendWire(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeCaptureReq.rawValue, body: Data([1])), encrypted: true)
    check(client.waitControl(.bridgeCaptureErr) != nil, "invalid capture never defaults to main display")

    // Once attached, a Mac item is pushed live.
    check(hostSession?.sendBridgeItem(kind: .text, filename: "", mime: "text/plain",
                                      content: Data("live from mac".utf8)) == nil, "mac live item accepted")
    guard let live = client.waitControl(.bridgeItem),
          let liveItem = try? BridgeItem(body: live.body) else { check(false, "live mac item pushed"); return }
    check(liveItem.source == .pc && String(data: liveItem.content, encoding: .utf8) == "live from mac",
          "live mac item content")
    check(waitUntil { bridgeStore.count == 3 }, "live mac item stored")

    // Phone → host: stored with source forced to phone, and never echoed back.
    let phoneId = Data(repeating: 0xA1, count: 16)
    let phoneText = BridgeItem(id: phoneId, source: .pc, kind: .text, timestampMs: 1_700_000_000_000,
                               filename: "", mime: "text/plain", content: Data("hola desde android".utf8))
    client.sendWire(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeItem.rawValue,
                          body: phoneText.encode()), encrypted: true)
    check(waitUntil { bridgeStore.count == 4 }, "phone item stored on host")
    check(client.waitControl(.bridgeReceipt)?.body == phoneId, "text acknowledged after storage")
    let stored = bridgeStore.snapshot().last
    check(stored?.id == phoneId && stored?.source == .phone &&
          stored?.content == Data("hola desde android".utf8), "phone item source normalized to phone")
    // A PING/PONG round trip after the item proves the host already processed
    // it and chose not to echo a BRIDGE_ITEM back.
    client.sendWire(Frame(channel: Channel.control.rawValue, type: ControlType.ping.rawValue,
                          body: PingPong(seq: 7, timeUs: 1).encode()), encrypted: true)
    check(client.waitControl(.pong) != nil, "pong after phone item")
    check(!client.inbox.contains { $0.channel == Channel.control.rawValue && $0.type == ControlType.bridgeItem.rawValue },
          "phone item is not echoed back")

    // 25 MiB: exactly at the limit is accepted and stored.
    let bigId = Data(repeating: 0xB2, count: 16)
    let big = BridgeItem(id: bigId, source: .phone, kind: .file, timestampMs: 1_700_000_000_001,
                         filename: "big.bin", mime: "application/octet-stream",
                         content: Data(count: BridgeLimits.maxItemBytes))
    client.sendWire(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeItem.rawValue,
                          body: big.encode()), encrypted: true)
    check(waitUntil(8) { bridgeStore.snapshot().contains { $0.id == bigId } }, "25 MiB phone item stored")
    check(bridgeStore.snapshot().first { $0.id == bigId }?.content.count == BridgeLimits.maxItemBytes,
          "25 MiB content intact")

    check(client.waitControl(.bridgeReceipt)?.body == bigId, "file acknowledged after storage")

    // Over 25 MiB: host rejects with BRIDGE_REJECT and keeps the feed unchanged.
    let hugeId = Data(repeating: 0xC3, count: 16)
    let countBefore = bridgeStore.count
    let huge = BridgeItem(id: hugeId, source: .phone, kind: .file, timestampMs: 1_700_000_000_002,
                          filename: "huge.bin", mime: "application/octet-stream",
                          content: Data(count: BridgeLimits.maxItemBytes + 1))
    client.sendWire(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeItem.rawValue,
                          body: huge.encode()), encrypted: true)
    guard let rejectFrame = client.waitControl(.bridgeReject),
          let reject = try? BridgeReject(body: rejectFrame.body) else { check(false, "over-limit rejected"); return }
    check(reject.id == hugeId && reject.message == "File too large (25.0MB). Maximum is 25MB.",
          "reject carries id and 25MB message")
    check(bridgeStore.count == countBefore, "rejected item not stored")

    // Invalid UTF-8 text is rejected too.
    let badId = Data(repeating: 0xD4, count: 16)
    let bad = BridgeItem(id: badId, source: .phone, kind: .text, timestampMs: 1_700_000_000_003,
                         filename: "", mime: "text/plain", content: Data([0xFF, 0xFE]))
    client.sendWire(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeItem.rawValue,
                          body: bad.encode()), encrypted: true)
    guard let badRejectFrame = client.waitControl(.bridgeReject),
          let badReject = try? BridgeReject(body: badRejectFrame.body) else { check(false, "bad text rejected"); return }
    check(badReject.id == badId && badReject.message == "Invalid text message.", "bad text reject message")

    // Monitor list (read-only display enumeration; no capture is started).
    client.sendWire(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeMonitorsReq.rawValue), encrypted: true)
    guard let monitorsFrame = client.waitControl(.bridgeMonitors),
          let monitors = try? BridgeMonitors(body: monitorsFrame.body) else { check(false, "monitors reply"); return }
    check(!monitors.displays.isEmpty && monitors.displays.first?.label == "Monitor 1" && monitors.displays.first!.id != 0,
          "monitor list labels first display")

    // Mac Clear empties the store and notifies the attached phone.
    hostSession?.clearBridge()
    check(waitUntil { bridgeStore.count == 0 }, "mac clear empties host store")
    check(client.waitControl(.bridgeClear) != nil, "phone receives bridge clear")

    client.connection.cancel()
    listener.cancel()
    _ = waitUntil(1) { false }
}

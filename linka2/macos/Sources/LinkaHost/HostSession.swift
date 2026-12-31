import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import LinkaProtocol
import Network

import ApplicationServices
import ScreenCaptureKit

/// One client session: handshake → encrypted channels → mode pipeline.
/// Video is subordinate to input: at most 3 frames in flight, input frames
/// are drained before video frames on the send queue.
public final class HostSession {
    public typealias SasConfirmer = (String, @escaping (Bool) -> Void) -> Void

    private let connection: NWConnection
    private let store: ProfileStore
    private let bridge: BridgeStore
    private var virtualDisplay: VirtualDisplay?
    private var setupDisplay: VirtualDisplay?
    private var setupPlan: ExtendSetupPlan?
    private var setupOffer: ExtendSetupOffer?
    private var setupPollWork: DispatchWorkItem?
    private var setupToken: UUID?
    private var setupDeadline: Date?
    private var pendingSetupSize: (width: Int, height: Int)?
    /// Descriptor size whose saved arrangement was just created. The retry
    /// must recreate the same virtual display identity before following phone
    /// rotation on the live display.
    private var setupSavedSize: (width: Int, height: Int)?
    private var setupState: ExtendSetupState = .idle
    private let confirmSas: SasConfirmer
    private let queue = DispatchQueue(label: "linka.session")
    public var onClose: (() -> Void)?
    /// Fired on the main queue whenever the shared Bridge feed changes
    /// (Mac-originated, phone-originated, eviction or clear).
    public var onBridgeChange: (() -> Void)?
    /// Fired on the main queue with the guided Extend setup state.
    public var onExtendSetup: ((ExtendSetupState) -> Void)?

    private var hostSerial: UInt32 {
        store.hostId.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    }

    private var hiddenDisplayID: CGDirectDisplayID? {
        setupDisplay?.displayID ?? virtualDisplay?.displayID
    }

    private var splitter = FrameSplitter()
    private var handshake: HostHandshake
    private var keys: SessionKeys?
    private var encCipher: FrameCipher?
    private var decCipher: FrameCipher?
    private var encrypted = false
    private var handshakeDone = false
    private var awaitingPair = false
    private var deviceId = Data()
    private var deviceInfo: DeviceInfo?

    private let injector = InputInjector()
    private var capturer: ScreenCapturer?
    private var encoder: VideoEncoder?
    private var streamId: UInt32 = 0
    private var nextFrameId: UInt32 = 0
    private var ackedFrameId: Int64 = -1
    private var pendingEncodes = 0
    private var needKeyframe = true
    private var currentMode: AppMode = .controlView
    private var streamW = 0
    private var streamH = 0
    private var streamFps = 20
    private var clientCursor = false
    private var lastPixel: CVPixelBuffer?
    private var idleRepeats = 0
    private var idleWaitingForAck = false
    private var framesCaptured = 0
    private var lastLayout: DisplayLayout?
    private var orientation = PhoneOrientation.auto
    private var pendingLayout: DisplayLayout?
    public var onOrientation: ((PhoneOrientation) -> Void)?

    public func setOrientation(_ choice: PhoneOrientation) {
        queue.async {
            guard !self.closed, let request = self.lastRequest, request.appMode == .extend,
                  let layout = self.virtualDisplay?.layout else { return }
            self.orientation = choice
            self.lastLayout = layout
            self.configure(request, force: true)
        }
    }

    private func observeDesktop() {
        guard currentMode == .extend, let req = lastRequest, let vd = virtualDisplay,
              let layout = vd.layout, layout != lastLayout else { pendingLayout = nil; return }
        // Wait for a stable macOS choice before rebuilding the capture.
        guard layout == pendingLayout else { pendingLayout = layout; return }
        orientation = .system
        configure(req, force: true)
    }
    private var captureCounter: Int64 = 0
    private var sendQueue: [(rank: Int, frame: Frame)] = []
    private var sending = false
    private var pingSeq: UInt32 = 0
    private var lastReceive = Date()
    private var pingWork: DispatchWorkItem?
    private var cursorWork: DispatchWorkItem?
    private var idleWork: DispatchWorkItem?
    private var lastCursorSent: (Int16, Int16)?
    private var bridgeAttached = false
    private var bridgeCaptureToken: UUID?
    private var closed = false

    public init(connection: NWConnection, store: ProfileStore,
                hostName: String, confirmSas: @escaping SasConfirmer,
                pairingTokenProvider: (() -> Data?)? = nil,
                bridge: BridgeStore = BridgeStore()) {
        self.connection = connection
        self.store = store
        self.bridge = bridge
        self.confirmSas = confirmSas
        self.handshake = HostHandshake(
            hostId: store.hostId, hostName: hostName,
            hostOs: ProcessInfo.processInfo.operatingSystemVersionString,
            pairSecretLookup: { store.pairSecret(for: $0) },
            pairingTokenProvider: pairingTokenProvider)
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                Log.info("connection ready")
                self.queue.async { self.receiveNext() }
                // NB: ping timer starts only after the handshake (see completed below):
                // a plain PING during the handshake would break the client's frame sync.
            case .failed(let error):
                Log.error("connection failed: \(error)")
                self.queue.async { self.teardown() }
            case .cancelled:
                self.queue.async { self.teardown() }
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, !self.handshakeDone, self.handshake.state != .awaitingUser else { return }
            self.teardown()
        }
        queue.asyncAfter(deadline: .now() + 125) { [weak self] in
            guard let self, !self.handshakeDone else { return }
            self.teardown()
        }
    }

    // MARK: - Receive

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lastReceive = Date()
                do {
                    let rawFrames = try self.splitter.feed(data)
                    for frame in rawFrames { self.dispatch(frame) }
                } catch {
                    Log.error("framing error: \(error)")
                    self.teardown()
                    return
                }
            }
            if isComplete || error != nil {
                if error != nil { Log.debug("receive ended: \(String(describing: error))") }
                self.teardown()
                return
            }
            self.receiveNext()
        }
    }

    private func dispatch(_ frame: Frame) {
        guard !closed else { return }
        if encrypted, var cipher = decCipher {
            do {
                let plain = try cipher.open(channel: frame.channel, type: frame.type, body: frame.body)
                decCipher = cipher
                dispatchPlain(Frame(channel: frame.channel, type: frame.type, body: plain))
            } catch {
                Log.error("decrypt failed ch=\(frame.channel) type=\(frame.type) len=\(frame.body.count) head=\(frame.body.prefix(16).hexString): \(error)")
                teardown()
            }
            return
        }
        dispatchPlain(frame)
    }

    private func dispatchPlain(_ frame: Frame) {
        if awaitingPair {
            guard frame.channel == Channel.control.rawValue,
                  frame.type == ControlType.pair.rawValue,
                  let secret = HostHandshake.acceptPair(body: frame.body) else {
                Log.error("expected PAIR frame")
                teardown()
                return
            }
            awaitingPair = false
            store.setPairSecret(secret, for: deviceId)
            sendNotice(code: 6, message: "")
            Log.info("paired with device \(deviceId.hexString.prefix(8))…")
            return
        }
        if !handshakeDone {
            handleHandshakeFrame(frame)
            return
        }
        guard let type = UInt8(exactly: frame.type) else { return }
        switch frame.channel {
        case Channel.control.rawValue: handleControl(type: type, body: frame.body)
        case Channel.video.rawValue: handleVideo(type: type, body: frame.body)
        case Channel.input.rawValue: handleInput(type: type, body: frame.body)
        default: break
        }
    }

    // MARK: - Handshake

    private func handleHandshakeFrame(_ frame: Frame) {
        guard frame.channel == Channel.control.rawValue else { teardown(); return }
        let events: [HandshakeEvent]
        switch ControlType(rawValue: frame.type) {
        case .helloC: events = handshake.onHelloC(body: frame.body)
        case .reveal: events = handshake.onReveal(body: frame.body)
        case .sasOk: events = handshake.onSasOk()
        case .authC: events = handshake.onAuthC(body: frame.body)
        default: events = [.failed(reason: FailReason.badVersion)]
        }
        for event in events { apply(event) }
    }

    private func apply(_ event: HandshakeEvent) {
        switch event {
        case .send(let frame):
            send(frame)
        case .needSasConfirmation(let code):
            confirmSas(code) { [weak self] ok in
                guard let self else { return }
                self.queue.async {
                    for e in self.handshake.userConfirmed(ok) { self.apply(e) }
                }
            }
        case .completed(let keys, let authMode, let peerId, _, _):
            self.keys = keys
            deviceId = peerId
            encCipher = FrameCipher(key: keys.hostToClient)
            decCipher = FrameCipher(key: keys.clientToHost)
            encrypted = true
            handshakeDone = true
            awaitingPair = handshake.needsPair
            startPingTimer()
            lastReceive = Date()
            let profile = store.profile(for: peerId)
            Log.info("handshake done (mode \(authMode.rawValue), last app mode \(profile.lastMode.label))")
        case .failed:
            teardown()
        }
    }

    // MARK: - Control / video / input

    private func handleControl(type: UInt8, body: Data) {
        switch ControlType(rawValue: type) {
        case .deviceInfo:
            guard let fresh = try? DeviceInfo(body: body), fresh.screenW > 0, fresh.screenH > 0 else { return }
            deviceInfo = fresh
            orientationWork?.cancel()
            if orientation == .auto, let req = lastRequest, ModeGrants.needsRotation(mode: currentMode, owned: virtualDisplay != nil,
                    current: (streamW, streamH), phone: (Int(fresh.screenW), Int(fresh.screenH))) {
                let token = generation
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.closed, self.generation == token,
                          self.virtualDisplay?.isIsolated == true else { return }
                    self.configure(req, force: true)
                }
                orientationWork = work
                queue.asyncAfter(deadline: .now() + 0.35, execute: work)
            }
            if let info = deviceInfo {
                Log.info("device: \(info.model) \(info.osVersion), screen \(info.screenW)x\(info.screenH)")
            }
        case .configReq:
            if let req = try? ConfigReq(body: body) { configure(req) }
        case .modeSet: break // persist only a granted mode
        case .ping:
            if let ping = try? PingPong(body: body) {
                send(Frame(channel: Channel.control.rawValue, type: ControlType.pong.rawValue, body: ping.encode()))
            }
        case .stats:
            if let stats = try? Stats(body: body) {
                Log.debug("stats decoded=\(stats.framesDecoded) dropped=\(stats.framesDropped) rttUs=\(stats.rttUs)")
            }
        case .keyframeReq:
            requestKeyframe()
        case .clipboard:
            Log.info("clipboard received (\(body.count) bytes body)")
        case .bridgeItem:
            guard bridgeAttached else { return }
            handleBridgeItemFromClient(body)
        case .bridgeClear:
            guard bridgeAttached, body.isEmpty else { return }
            bridge.clear()
            if bridgeAttached { sendBridgeClear() }
            notifyBridgeChange()
        case .bridgeSyncReq:
            // The phone opened its Bridge view: this session is now attached
            // and receives every stored item (oldest first) and live updates.
            // Bridge can be reopened on the same connection as the active stream.
            guard body.isEmpty else { return }
            if bridge.attach(device: deviceId) { notifyBridgeChange() }
            bridgeAttached = true
            for item in bridge.snapshot() { sendBridgeItemToClient(item) }
            send(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeReceipt.rawValue))
        case .bridgeMonitorsReq:
            sendBridgeMonitors()
        case .bridgeCaptureReq:
            guard bridgeAttached else { return }
            var r = ByteReader(body)
            guard let displayID = try? r.u32(), r.isAtEnd else {
                sendBridgeCaptureError("Invalid monitor request.")
                return
            }
            captureBridgeFromClient(displayID: displayID == 0 ? nil : displayID)
        case .bridgeReceipt, .bridgeReject, .bridgeRemove, .bridgeCaptureDone, .bridgeCaptureErr, .bridgeMonitors:
            break // host → client only
        case .bye:
            teardown()
        default:
            Log.debug("unknown control type \(type)")
        }
    }

    // MARK: - Bridge (text / image / file transfer, Linka 1.0 parity)

    private func notifyBridgeChange() {
        let callback = onBridgeChange
        DispatchQueue.main.async { callback?() }
    }

    private func sendBridgeItemToClient(_ item: BridgeItem) {
        send(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeItem.rawValue,
                   body: item.encode()))
    }

    private func sendBridgeClear() {
        send(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeClear.rawValue))
    }

    private func sendBridgeRemove(_ id: Data) {
        send(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeRemove.rawValue, body: id))
    }

    private func sendBridgeReject(id: Data, message: String) {
        send(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeReject.rawValue,
                   body: BridgeReject(id: id, message: message).encode()))
    }

    /// Phone → host. The phone already added its own item locally, so a valid
    /// item is stored and shown on the Mac but never echoed back.
    private func handleBridgeItemFromClient(_ body: Data) {
        guard let parsed = try? BridgeItem(body: body) else {
            if body.count >= 16 { sendBridgeReject(id: Data(body.prefix(16)), message: "Invalid Bridge item.") }
            Log.error("bridge: malformed item ignored (\(body.count) bytes)")
            return
        }
        var item = parsed
        item.source = .phone
        switch bridge.add(item) {
        case .success(let result):
            if bridgeAttached && !closed { for id in result.evicted { sendBridgeRemove(id) } }
            send(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeReceipt.rawValue, body: parsed.id))
            Log.debug("Bridge item from phone kind=\(result.item.kind) bytes=\(result.item.content.count) id=\(result.item.id.hexString.prefix(8))")
            notifyBridgeChange()
        case .failure(let error):
            sendBridgeReject(id: parsed.id, message: error.description)
            Log.info("bridge: rejected phone item: \(error.description)")
        }
    }

    /// Stores a Mac-originated item (text, upload, capture) and, when the
    /// phone's Bridge view is attached to this session, pushes it live. Runs
    /// on the session queue; returns a user-facing error or nil.
    private func addHostBridgeItem(_ item: BridgeItem) -> String? {
        switch bridge.add(item) {
        case .success(let result):
            if bridgeAttached && !closed {
                for id in result.evicted { sendBridgeRemove(id) }
                sendBridgeItemToClient(result.item)
            }
            Log.debug("Bridge item from Mac kind=\(result.item.kind) bytes=\(result.item.content.count) id=\(result.item.id.hexString.prefix(8)) attached=\(bridgeAttached && !closed)")
            notifyBridgeChange()
            return nil
        case .failure(let error):
            return error.description
        }
    }

    /// Creates a Mac-originated Bridge item and queues it on the session queue
    /// (which also stores it if the phone disconnected meanwhile). Returns nil
    /// on success, or a user-facing validation message synchronously.
    @discardableResult
    public func sendBridgeItem(kind: BridgeKind, filename: String, mime: String, content: Data) -> String? {
        let item = BridgeItem(id: randomBytes(16), source: .pc, kind: kind,
                              timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
                              filename: filename, mime: mime, content: content)
        if let error = Self.staticBridgeError(item) { return error }
        queue.async { [weak self] in
            guard let self else { return }
            _ = self.addHostBridgeItem(item)
        }
        return nil
    }

    private static func staticBridgeError(_ item: BridgeItem) -> String? {
        BridgeStore.validate(item)
    }

    /// Clears the shared feed (Mac UI Clear or phone BRIDGE_CLEAR). Still
    /// clears the store if the session just closed.
    public func clearBridge() {
        queue.async { [weak self] in
            guard let self else { return }
            self.bridge.clear()
            if self.bridgeAttached && !self.closed { self.sendBridgeClear() }
            self.notifyBridgeChange()
        }
    }

    /// Host-side Bridge capture requested by the Mac UI. Completion runs on the
    /// main queue with a user-facing error or nil.
    public func captureBridge(displayID: UInt32?, completion: ((String?) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?("Bridge session closed.") }
                return
            }
            self.performBridgeCapture(displayID: displayID, notifyClient: false, completion: completion)
        }
    }

    /// Host-side Bridge capture requested by the phone.
    private func captureBridgeFromClient(displayID: UInt32?) {
        performBridgeCapture(displayID: displayID, notifyClient: true, completion: nil)
    }

    /// Must run on the session queue. Captures a Mac monitor (main display when
    /// displayID is nil/0), stores the PNG/JPEG as a PC image and pushes it to
    /// the attached phone. Phone-requested captures get DONE/ERR replies.
    private func performBridgeCapture(displayID: UInt32?, notifyClient: Bool, completion: ((String?) -> Void)?) {
        guard bridgeCaptureToken == nil else {
            failBridgeCapture("Capture already in progress.", notifyClient: notifyClient, completion: completion)
            return
        }
        let excluded = hiddenDisplayID
        let displays = Screenshot.onlineDisplays(excluding: excluded)
        if let requested = displayID, !displays.contains(where: { $0.id == requested }) {
            failBridgeCapture("No screen source was available.", notifyClient: notifyClient, completion: completion)
            return
        }
        guard let target = displayID ?? displays.first?.id else {
            failBridgeCapture("No monitor available.", notifyClient: notifyClient, completion: completion)
            return
        }
        let ticket = UUID()
        bridgeCaptureToken = ticket
        queue.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.bridgeCaptureToken == ticket else { return }
            self.bridgeCaptureToken = nil
            self.failBridgeCapture("Capture timed out.", notifyClient: notifyClient, completion: completion)
        }
        Screenshot.captureBridgeImage(displayID: target) { [self] result in
            self.queue.async {
                guard self.bridgeCaptureToken == ticket else { return }
                self.bridgeCaptureToken = nil
                guard !self.closed else {
                    self.finishBridgeCapture("Bridge disconnected.", completion: completion)
                    return
                }
                let canReply = notifyClient
                switch result {
                case .success(let shot):
                    let stamp = Int(Date().timeIntervalSince1970)
                    let item = BridgeItem(
                        id: randomBytes(16), source: .pc, kind: .image,
                        timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
                        filename: "linka-bridge-\(stamp).\(shot.mime == "image/jpeg" ? "jpg" : "png")",
                        mime: shot.mime, content: shot.data)
                    if let error = self.addHostBridgeItem(item) {
                        if canReply { self.sendBridgeCaptureError(error) }
                        self.finishBridgeCapture(error, completion: completion)
                    } else {
                        if canReply {
                            self.send(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeCaptureDone.rawValue))
                        }
                        self.finishBridgeCapture(nil, completion: completion)
                    }
                case .failure(let error):
                    let message = "Screen capture failed: \(error)"
                    if canReply { self.sendBridgeCaptureError(message) }
                    self.finishBridgeCapture(message, completion: completion)
                }
            }
        }
    }

    private func failBridgeCapture(_ message: String, notifyClient: Bool, completion: ((String?) -> Void)?) {
        if notifyClient && !closed { sendBridgeCaptureError(message) }
        finishBridgeCapture(message, completion: completion)
    }

    private func finishBridgeCapture(_ error: String?, completion: ((String?) -> Void)?) {
        guard let completion else { return }
        DispatchQueue.main.async { completion(error) }
    }

    private func sendBridgeCaptureError(_ message: String) {
        var w = ByteWriter(); w.str(message)
        send(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeCaptureErr.rawValue, body: w.data))
    }

    private func sendBridgeMonitors() {
        let displays = Screenshot.onlineDisplays(excluding: hiddenDisplayID)
        let payload = BridgeMonitors(displays: displays.map {
            BridgeMonitors.Display(id: $0.id, label: $0.label)
        })
        send(Frame(channel: Channel.control.rawValue, type: ControlType.bridgeMonitors.rawValue, body: payload.encode()))
    }

    private func handleVideo(type: UInt8, body: Data) {
        switch VideoType(rawValue: type) {
        case .ack:
            var r = ByteReader(body)
            if let sid = try? r.u32(), sid == streamId, let fid = try? r.u32() {
                let f = Int64(fid)
                if f > ackedFrameId && fid < nextFrameId {
                    ackedFrameId = f
                    if needKeyframe, let lastPixel { onCaptured(lastPixel) }
                    else if idleWaitingForAck {
                        idleWaitingForAck = false
                        scheduleIdleRepeat()
                    }
                }
            }
        default: break
        }
    }

    private func handleInput(type: UInt8, body: Data) {
        guard lastRequest != nil, accessTrusted == true else { return }
        switch InputType(rawValue: type) {
        case .relative:
            guard currentMode == .controlView, injector.targetDisplayID == CGMainDisplayID(),
                  let m = try? RelativePointer(body: body), m.stream == streamId else { return }
            injector.handleRelative(m)
        case .mouse:
            if currentMode == .controlView, let m = try? MouseEvent(body: body) { injector.handleMouse(m) }
        case .scroll:
            if currentMode == .controlView, let s = try? ScrollEvent(body: body) { injector.handleScroll(s) }
        case .touch:
            guard currentMode == .extend else { return }
            guard let vd = virtualDisplay,
                  vd.displayID == injector.targetDisplayID, vd.displayID != CGMainDisplayID(),
                  let layout = vd.layout, layout == lastLayout else { injector.releaseMouse(); return }
            guard let contacts = try? TouchBody.contacts(body) else { return }
            let length = 1 + 10 * contacts.count
            if body.count != length {
                var suffix = ByteReader(Data(body.suffix(4)))
                guard body.count == length + 4, (try? suffix.u32()) == streamId else { return }
            }
            injector.handleTouch(contacts)
        case .key:
            if let k = try? KeyEvent(body: body) { injector.handleKey(k) }
        case .text:
            var r = ByteReader(body)
            if let text = try? r.str() { injector.handleText(text) }
        default:
            Log.debug("unknown input type \(type)")
        }
    }

    // MARK: - Send (priority queue: control < input < cursor < video)

    private func rank(of frame: Frame) -> Int {
        switch frame.channel {
        case Channel.control.rawValue: return 0
        case Channel.input.rawValue: return 1
        case Channel.cursor.rawValue: return 2
        default: return 3
        }
    }

    private func send(_ frame: Frame) {
        guard !closed else { return }
        if frame.channel == Channel.cursor.rawValue {
            sendQueue.removeAll { $0.frame.channel == frame.channel }
        }
        sendQueue.append((rank: rank(of: frame), frame: frame))
        pumpSend()
    }

    private func pumpSend() {
        guard !closed, !sending, !sendQueue.isEmpty else { return }
        sendQueue.sort { $0.rank < $1.rank }
        let item = sendQueue.removeFirst()
        sending = true
        let out = frameBytes(item.frame)
        connection.send(content: out, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.queue.async {
                if let error { Log.debug("send error: \(error)") }
                self.sending = false
                self.pumpSend()
            }
        })
    }

    private func frameBytes(_ frame: Frame) -> Data {
        var wire = frame
        if encrypted, var cipher = encCipher {
            wire.body = cipher.seal(channel: frame.channel, type: frame.type, body: frame.body)
            encCipher = cipher
        }
        return Framing.encode(wire)
    }

    // MARK: - Pipeline configuration

    public enum Status {
        case trackpad, needsRecording(AppMode), needsWindow, sharingWindow, extended(String), recovering, captureStopped
    }
    public var onStatus: ((Status) -> Void)?
    private var orientationWork: DispatchWorkItem?
    private var lastRequest: ConfigReq?
    private var selection: SCContentFilter?
    private var waitingForScreen = false
    private var blockedExtension = false
    private var accessTrusted: Bool?
    private var generation = UUID()
    private var recovery = CaptureRecovery()
    private var retryWork: DispatchWorkItem?
    private var mainWatchWork: [DispatchWorkItem] = []
    private var userStopped = false

    private var savedOrientation: Bool?
    private var virtualProfileKey: String?
    private var mainBeforeAttach: MainDisplayGuard?

    private func releaseVirtualDisplay(reason: String) {
        virtualDisplay = nil
        virtualProfileKey = nil
        mainBeforeAttach = nil
        lastLayout = nil
    }

    private func verifyMain() -> Bool {
        guard let baseline = mainBeforeAttach, virtualDisplay != nil else { return true }
        let current = MainDisplayGuard.snapshot()
        guard !baseline.accepts(current) else { return true }
        Log.event("Extend paused expected=\(baseline.signature.label) observed=\(current?.signature.label ?? "unknown")")
        Log.error("Physical display changed during Extend. Releasing Linka desktop.")
        teardownPipeline()
        releaseVirtualDisplay(reason: "display-protection")
        userStopped = true
        onStatus?(.needsWindow)
        sendNotice(code: 3, message: "macOS cambió la pantalla principal. Extender se pausó para proteger su resolución. Trackpad sigue disponible.")
        return false
    }

    private func scheduleMainChecks() {
        let token = generation
        for delay in [0.25, 0.9, 2.5] {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.closed, self.generation == token else { return }
                guard self.verifyMain(), delay == 2.5, let key = self.virtualProfileKey,
                      let vd = self.virtualDisplay, vd.isIsolated, let layout = vd.layout else { return }
                UserDefaults.standard.set(layout.width > layout.height, forKey: key + ".landscape")
            }
            mainWatchWork.append(work)
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    public func close() { queue.async { self.teardown() } }

    public func requestMode(_ mode: AppMode) {
        queue.async {
            guard self.lastRequest != nil, mode != self.currentMode else { return }
            self.send(Frame(channel: Channel.control.rawValue, type: ControlType.modeSet.rawValue,
                            body: Data([mode.rawValue])))
        }
    }

    public func shareSelection(_ filter: SCContentFilter) {
        queue.async {
            guard !self.closed, let req = self.lastRequest else { return }
            if req.appMode == .controlView {
                guard #available(macOS 15.2, *), filter.style == .display,
                      filter.includedDisplays.count == 1,
                      filter.includedDisplays.first?.displayID == CGMainDisplayID() else { return }
            } else if filter.style != .window { return }
            self.selection = filter
            self.configure(req, force: true)
        }
    }

    private func configure(_ req: ConfigReq, force: Bool = false) {
        guard !closed, handshakeDone, !awaitingPair, let info = deviceInfo else { return }
        if req.appMode != .extend {
            cancelExtendSetup(reason: "mode-switch", notifyPhone: false)
            setupSavedSize = nil
        } else if setupState != .idle {
            return
        }
        if !force, lastRequest?.encode() == req.encode() {
            // DEVICE_INFO handles orientation independently of duplicate mode requests.
            requestKeyframe()
            return
        }
        if lastRequest?.appMode != req.appMode {
            selection = nil
            userStopped = false
            recovery.reset()
        }
        guard !userStopped else { return }
        lastRequest = req
        teardownPipeline()
        waitingForScreen = false
        currentMode = req.appMode
        pendingLayout = nil
        if currentMode == .controlView { releaseVirtualDisplay(reason: "trackpad-release") }
        let mainID = CGMainDisplayID()
        let main = CGDisplayBounds(mainID)
        guard !main.isEmpty else { captureFailed(); return }
        let env = HostEnvironment(virtualDisplayAvailable: true,
                                  mainDisplayPoints: (Double(main.width), Double(main.height)))
        var grant = ModeGrants.grant(req: req, info: info, env: env, streamId: streamId &+ 1)
        var targetID = mainID
        let screenOK = CGPreflightScreenCaptureAccess()
        var status: Status = .trackpad
        if currentMode == .extend {
            if virtualDisplay == nil {
                orientation = PhoneOrientation(rawValue: store.profile(for: deviceId).orientation) ?? .auto
            }
            if let filter = selection {
                releaseVirtualDisplay(reason: "window-release")
                let rect = filter.contentRect
                guard !rect.isEmpty else { captureFailed(); return }
                let scale = min(CGFloat(filter.pointPixelScale), min(2160, CGFloat(max(info.screenW, info.screenH))) / max(rect.width, rect.height))
                grant.width = max(16, Int(rect.width * scale) & ~1)
                grant.height = max(16, Int(rect.height * scale) & ~1)
                grant.logicalW = min(65535, Int(rect.width))
                grant.logicalH = min(65535, Int(rect.height))
                grant.flags = 0
                grant.hostCaps = HostCap.window
                grant.useVirtualDisplay = false
                status = .sharingWindow
            } else {
                let requested = orientation.size(width: grant.width, height: grant.height)
                let savedDescriptor = setupSavedSize
                let (w, h) = savedDescriptor ?? requested
                if grant.useVirtualDisplay {
                    guard screenOK else {
                        waitingForScreen = true
                        onStatus?(.needsRecording(currentMode))
                        sendNotice(code: 2, message: "Activa Grabación de pantalla en Linka 2 en la Mac. El enlace sigue activo.")
                        return
                    }
                    let hidpi = VirtualDisplay.usesHiDPI(pixelWidth: w, pixelHeight: h)
                    let refreshHz: Double = 30
                    if virtualDisplay == nil {
                        // Creating the descriptor alone can trigger a mode switch.
                        // Reject unsafe topology before any virtual display API.
                        let safety = DisplaySafety.read()
                        savedOrientation = safety.flatMap { SavedArrangement.orientation($0,width:w,height:h) }
                        let snapshot = MainDisplayGuard.snapshot()
                        let snapshotMode = snapshot.flatMap { CGDisplayCopyDisplayMode($0.id)?.ioDisplayModeID }
                        let displayMatches = safety != nil && snapshot != nil && snapshot?.id == safety?.id
                            && snapshotMode == safety?.mode
                        guard let safety, displayMatches, let snapshot,
                              safety.allowsCreation || savedOrientation != nil else {
                            if displayMatches, let safety,
                               let plan = ExtendSetupPlan.make(from: safety, host: hostSerial,
                                                               width: w, height: h) {
                                offerExtendSetup(plan)
                            } else {
                                clearExtendSetupState()
                                setupSavedSize = nil
                                Log.event("Extend skipped before creation: active=\(safety?.mode ?? -1) default=\(safety?.defaultMode ?? -1)")
                                userStopped = true
                                onStatus?(.needsWindow)
                                sendNotice(code: 3, message: "Extender no está disponible con esta configuración de pantalla. Abre el menú y elige Trackpad.")
                            }
                            return
                        }
                        mainBeforeAttach = snapshot
                        let spec = VirtualDisplaySpec.linka(host: hostSerial, width: w, height: h)
                        let profile = VirtualDisplay.profileSerial(host: hostSerial, main: snapshot.signature,
                                                                   width: w, height: h, alternate: false)
                        virtualProfileKey = "LinkaVirtualProfile3.\(profile)"
                        guard let vd = VirtualDisplay(spec: spec) else {
                            captureFailed(); return
                        }
                        virtualDisplay = vd
                        lastLayout = nil
                    }
                    if let vd = virtualDisplay, lastLayout == nil || vd.layout == nil {
                        // A failed bootstrap still leaves a CGVirtualDisplay object.
                        // Retry mode registration instead of repeatedly reading nil.
                        Log.event("Extend link apply \(w)x\(h) vd=\(vd.displayID) main=\(mainBeforeAttach?.signature.label ?? "none")")
                        let saved = virtualProfileKey.flatMap { UserDefaults.standard.object(forKey: $0 + ".landscape") as? Bool }
                        let (firstW, firstH) = VirtualDisplay.startupSize(width: w, height: h, lastLandscape: savedOrientation ?? saved)
                        Log.event("Extend bootstrap \(firstW)x\(firstH) saved=\(savedOrientation != nil)")
                        var ok = vd.apply(pixelWidth: firstW, pixelHeight: firstH, hidpi: hidpi, refreshHz: refreshHz)
                        if savedOrientation != nil && !ok {
                            userStopped = true
                            releaseVirtualDisplay(reason:"saved-layout-failed")
                            sendNotice(code:3,message:"No se pudo iniciar la pantalla guardada.")
                            return
                        }
                        if ok && firstW != w {
                            guard verifyMain() else { return }
                            guard vd.isIsolated else { captureFailed(); return }
                            ok = vd.apply(pixelWidth: w, pixelHeight: h, hidpi: hidpi, refreshHz: refreshHz)
                        }
                        guard verifyMain() else { return }
                        scheduleMainChecks()
                        if !ok && vd.layout == nil {
                            Log.error("Virtual desktop not ready after mode registration")
                            if lastLayout == nil && CGDisplayIsOnline(vd.displayID) == 0 && vd.displayID != CGMainDisplayID() {
                                virtualDisplay = nil
                            }
                            captureFailed()
                            return
                        }
                    } else if let vd = virtualDisplay, let layout = vd.layout {
                        if layout != lastLayout {
                            // A change in System Settings wins over an in-flight sensor update.
                            orientation = .system
                        } else if orientation != .system && ModeGrants.needsRotation(mode: currentMode, owned: true,
                                      current: (layout.width, layout.height), phone: requested) {
                            let swapped = layout.angle % 180 != 0
                            Log.event("Extend rotate apply \(swapped ? h : w)x\(swapped ? w : h) vd=\(vd.displayID) main=\(mainBeforeAttach?.signature.label ?? "none")")
                            _ = vd.apply(pixelWidth: swapped ? h : w, pixelHeight: swapped ? w : h,
                                         hidpi: hidpi, refreshHz: refreshHz)
                            guard verifyMain() else { return }
                            scheduleMainChecks()
                        }
                    }
                    if let vd = virtualDisplay, var layout = vd.layout, max(layout.width, layout.height) <= 3840 {
                        if savedDescriptor != nil {
                            setupSavedSize = nil
                            if orientation != .system && ModeGrants.needsRotation(
                                mode: currentMode, owned: true,
                                current: (layout.width, layout.height), phone: requested) {
                                let swapped = layout.angle % 180 != 0
                                Log.event("Extend rotate apply \(swapped ? requested.1 : requested.0)x\(swapped ? requested.0 : requested.1) vd=\(vd.displayID) main=\(mainBeforeAttach?.signature.label ?? "none")")
                                _ = vd.apply(pixelWidth: swapped ? requested.1 : requested.0,
                                             pixelHeight: swapped ? requested.0 : requested.1,
                                             hidpi: hidpi, refreshHz: refreshHz)
                                guard verifyMain() else { return }
                                scheduleMainChecks()
                                if let updated = vd.layout { layout = updated }
                            }
                        }
                        lastLayout = layout
                        onOrientation?(orientation)
                        targetID = vd.displayID
                        grant.width = layout.width
                        grant.height = layout.height
                        grant.logicalW = layout.logicalW
                        grant.logicalH = layout.logicalH
                        grant.flags = grant.width > grant.logicalW ? FrameFlag.hidpi : 0
                        let b = CGDisplayBounds(targetID)
                        let side = b.minX >= main.maxX ? "derecha" : b.maxX <= main.minX ? "izquierda" :
                            b.minY >= main.maxY ? "parte inferior" : "parte superior"
                        status = .extended(side)
                    } else {
                        captureFailed()
                        return
                    }
                } else {
                    captureFailed()
                    return
                }
            }
            grant.fps = min(grant.fps, 30)
            grant.bitrateKbps = ModeGrants.monitorBitrate(width: grant.width, height: grant.height, fps: grant.fps)
        }
        grant.hostCaps |= HostCap.scopedPointer
        streamId &+= 1
        let token = generation
        framesCaptured = 0
        captureCounter = 0
        streamW = grant.width; streamH = grant.height; streamFps = grant.fps
        clientCursor = grant.flags & FrameFlag.clientCursor != 0
        nextFrameId = 0; ackedFrameId = -1; pendingEncodes = 0; idleRepeats = 0
        needKeyframe = true
        injector.targetDisplayID = targetID
        var profile = store.profile(for: deviceId)
        profile.deviceName = handshake.deviceName
        profile.lastMode = grant.appMode
        if grant.useVirtualDisplay {
            // System Settings applies to this desktop. Do not lock future sessions accidentally.
            profile.orientation = orientation == .system ? "auto" : orientation.rawValue
        }
        store.save(profile, for: deviceId)
        let config = Config(streamId: streamId, width: UInt16(grant.width), height: UInt16(grant.height),
                            refreshHz: UInt16(grant.fps), codec: grant.codec,
                            bitrateKbps: grant.bitrateKbps, flags: grant.flags, appMode: grant.appMode,
                            logicalW: UInt16(grant.logicalW), logicalH: UInt16(grant.logicalH),
                            hostCaps: grant.hostCaps)
        send(Frame(channel: Channel.control.rawValue, type: ControlType.config.rawValue, body: config.encode()))
        if clientCursor { startCursorTimer() }
        updateAccessibility(force: true)
        guard screenOK || selection != nil else {
            waitingForScreen = true
            onStatus?(.needsRecording(currentMode))
            sendNotice(code: 2, message: "Sin vista previa. Activa Grabación de pantalla para Linka 2 en la Mac.")
            return
        }
        do {
            encoder = try VideoEncoder(width: grant.width, height: grant.height, fps: grant.fps,
                bitrateKbps: Int(grant.bitrateKbps), extendedDesktop: currentMode == .extend,
                onOutput: { [weak self] output in self?.onEncoded(output, token: token) },
                onDrop: { [weak self] in self?.queue.async { [weak self] in
                    guard let self, self.generation == token else { return }
                    self.pendingEncodes = max(0, self.pendingEncodes - 1)
                    self.needKeyframe = true
                } })
        } catch { Log.error("Encoder setup failed: \(error)"); captureFailed(); return }
        let capture = ScreenCapturer(settings: .init(displayID: targetID, width: streamW, height: streamH,
            fps: streamFps, showsCursor: true)) { [weak self] pb in
            self?.queue.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.onCaptured(pb)
            }
        }
        capturer = capture
        onStatus?(status)
        capture.start(selection: selection) { [weak self] error in
            guard let error else { return }
            self?.queue.async { [weak self] in
                guard let self, self.generation == token else { return }
                Log.error("Capture stopped: \(error)")
                let failure = error as NSError
                if failure.domain == SCStreamErrorDomain && [-3817, -3801].contains(failure.code) {
                    self.userStopped = true
                    self.teardownPipeline()
                    self.onStatus?(.captureStopped)
                    self.sendNotice(code: 2, message: "Captura detenida en la Mac. Vuelve a conectar para compartir.")
                    return
                }
                if let layout = self.virtualDisplay?.layout, layout != self.lastLayout {
                    self.pendingLayout = layout
                    self.observeDesktop()
                } else { self.captureFailed() }
            }
        }
        queue.asyncAfter(deadline: .now() + 7) { [weak self] in
            guard let self, self.generation == token, self.nextFrameId == 0 else { return }
            Log.error("No encoded video after 7s. Captured frames: \(self.framesCaptured)")
            self.captureFailed()
        }
        lastReceive = Date()
    }

    private func offerWindow() {
        teardownPipeline()
        releaseVirtualDisplay(reason: "window-release")
        blockedExtension = true
        onStatus?(.needsWindow)
        sendNotice(code: 3, message: "Extensión bloqueada para proteger la resolución. En Linka 2 en la Mac, elige una ventana para verla aquí.")
    }

    // MARK: - Guided Extend setup
    // Explicit consent on the Mac, then a temporary Linka display only.
    // Physical display configuration is never written by Linka.

    private func setExtendSetupState(_ state: ExtendSetupState) {
        guard setupState != state else { return }
        setupState = state
        let callback = onExtendSetup
        DispatchQueue.main.async { callback?(state) }
    }

    private func stopExtendSetupResources() {
        setupPollWork?.cancel()
        setupPollWork = nil
        setupToken = nil
        setupDisplay = nil
        setupDeadline = nil
        setupPlan = nil
    }

    private func clearExtendSetupState() {
        stopExtendSetupResources()
        setupOffer = nil
        pendingSetupSize = nil
        setExtendSetupState(.idle)
    }

    private func offerExtendSetup(_ plan: ExtendSetupPlan) {
        stopExtendSetupResources()
        setupSavedSize = nil
        setupOffer = plan.offer
        pendingSetupSize = (plan.width, plan.height)
        userStopped = true
        setExtendSetupState(.needed(plan.offer))
        onStatus?(.needsWindow)
        sendNotice(code: 7, message: "Extender necesita una configuración única en la Mac. Pulsa «Set up Extender» en Linka 2.")
        Log.event("Extend setup offered main=\(plan.offer.mainLabel) phone=\(plan.width)x\(plan.height)")
    }

    private func failExtendSetup(_ offer: ExtendSetupOffer, error: String, notice: String) {
        guard !closed else { return }
        stopExtendSetupResources()
        setupOffer = offer
        pendingSetupSize = (offer.linkaWidth, offer.linkaHeight)
        userStopped = true
        setExtendSetupState(.failed(offer, error))
        onStatus?(.needsWindow)
        sendNotice(code: 7, message: notice)
        Log.error("Extend setup failed: \(error)")
    }

    private func extendRequestSize(_ req: ConfigReq) -> (width: Int, height: Int)? {
        guard let info = deviceInfo else { return nil }
        let main = CGDisplayBounds(CGMainDisplayID())
        guard !main.isEmpty else { return nil }
        let env = HostEnvironment(virtualDisplayAvailable: true,
                                  mainDisplayPoints: (Double(main.width), Double(main.height)))
        let grant = ModeGrants.grant(req: req, info: info, env: env, streamId: streamId &+ 1)
        guard grant.useVirtualDisplay else { return nil }
        return orientation.size(width: grant.width, height: grant.height)
    }

    public func startExtendSetup() {
        queue.async { [weak self] in self?.beginExtendSetup() }
    }

    private func beginExtendSetup() {
        guard !closed, handshakeDone, !awaitingPair, let req = lastRequest,
              req.appMode == .extend, currentMode == .extend else { return }
        let offer: ExtendSetupOffer
        switch setupState {
        case .needed(let value), .failed(let value, _): offer = value
        default: return
        }
        guard let size = pendingSetupSize ?? extendRequestSize(req) else {
            failExtendSetup(offer, error: "Extend isn't ready on this display.",
                            notice: "Extender no está disponible con esta configuración de pantalla.")
            return
        }
        guard let safety = DisplaySafety.read(), let snapshot = MainDisplayGuard.snapshot(),
              snapshot.id == safety.id,
              CGDisplayCopyDisplayMode(snapshot.id)?.ioDisplayModeID == safety.mode else {
            failExtendSetup(offer, error: "Couldn't read the main display. Try again.",
                            notice: "No se pudo leer la pantalla principal. Revisa Pantallas y vuelve a intentarlo.")
            return
        }
        let saved = SavedArrangement.orientation(safety, width: size.width, height: size.height)
        if safety.allowsCreation || saved != nil {
            clearExtendSetupState()
            userStopped = false
            configure(req, force: true)
            return
        }
        guard let plan = ExtendSetupPlan.make(from: safety, host: hostSerial,
                                              width: size.width, height: size.height) else {
            failExtendSetup(offer, error: "Display changed. Use a single main display at 1×.",
                            notice: "La configuración de pantalla cambió. Usa una sola pantalla principal sin escalado y vuelve a intentarlo.")
            return
        }
        stopExtendSetupResources()
        setupSavedSize = nil
        setupOffer = plan.offer
        setupPlan = plan
        pendingSetupSize = (plan.width, plan.height)
        let token = UUID()
        setupToken = token
        setExtendSetupState(.preparing(plan.offer))
        sendNotice(code: 7, message: "Preparando la pantalla temporal en la Mac…")
        Log.event("Extend setup start main=\(plan.baseline.label) phone=\(plan.width)x\(plan.height)")
        guard let vd = VirtualDisplay(spec: plan.spec) else {
            failExtendSetup(plan.offer, error: "Couldn't create the temporary display.",
                            notice: "No se pudo crear la pantalla temporal en la Mac. Vuelve a intentarlo.")
            return
        }
        setupDisplay = vd
        let active = vd.apply(pixelWidth: plan.width, pixelHeight: plan.height,
                              hidpi: plan.spec.hiDPI, refreshHz: plan.spec.refreshHz)
        guard active, vd.isIsolated else {
            failExtendSetup(plan.offer, error: "macOS didn't activate the temporary display.",
                            notice: "macOS no activó la pantalla temporal. Revisa Pantallas y vuelve a intentarlo.")
            return
        }
        guard !closed, setupToken == token else { return }
        Log.event("Extend setup display ready vd=\(vd.displayID) main=\(plan.baseline.label) phone=\(plan.width)x\(plan.height)")
        setExtendSetupState(.waiting(plan.offer))
        sendNotice(code: 7, message: "En la Mac, en Ajustes > Pantallas, restaura \(plan.offer.mainLabel) y coloca Linka como pantalla separada. La conexión sigue activa.")
        setupDeadline = Date().addingTimeInterval(180)
        scheduleExtendSetupPoll(token: token, delay: 0.5)
    }

    private func scheduleExtendSetupPoll(token: UUID, delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in self?.pollExtendSetup(token: token) }
        setupPollWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func pollExtendSetup(token: UUID) {
        guard !closed, setupToken == token, case .waiting(let offer) = setupState,
              let plan = setupPlan, let vd = setupDisplay else { return }
        if let deadline = setupDeadline, Date() >= deadline {
            failExtendSetup(offer,
                error: "No saved layout detected. Restore \(offer.mainLabel) and arrange Linka separately.",
                notice: "No se detectó una disposición guardada. Restaura \(offer.mainLabel), coloca Linka como pantalla separada y vuelve a intentarlo.")
            return
        }
        guard let safety = DisplaySafety.read(),
              let mainUUID = SavedArrangement.uuidString(for: safety.id),
              let virtualUUID = SavedArrangement.uuidString(for: vd.displayID),
              let configs = SavedArrangement.loadConfigs() else {
            scheduleExtendSetupPoll(token: token, delay: 0.75)
            return
        }
        let virtualReady = vd.isIsolated && CGDisplayIsOnline(vd.displayID) != 0
            && CGDisplayIsInMirrorSet(vd.displayID) == 0
        let result = ExtendSetup.evaluate(state: safety, configs: configs, mainUUID: mainUUID,
            virtualUUID: virtualUUID, virtualID: vd.displayID, virtualIsolated: virtualReady, plan: plan)
        switch result {
        case .waiting:
            scheduleExtendSetupPoll(token: token, delay: 0.75)
        case .ambiguous:
            failExtendSetup(offer,
                error: "More than one layout matched. Move Linka in Displays.",
                notice: "macOS guardó más de una disposición compatible. Mueve Linka en Pantallas y vuelve a intentarlo.")
        case .ready(let landscape):
            finishExtendSetup(plan: plan, landscape: landscape, token: token)
        }
    }

    private func finishExtendSetup(plan: ExtendSetupPlan, landscape: Bool, token: UUID) {
        guard !closed, setupToken == token else { return }
        setupPollWork?.cancel()
        setupPollWork = nil
        setupDisplay = nil
        setupPlan = nil
        setupDeadline = nil
        let finishToken = UUID()
        setupToken = finishToken
        setupOffer = plan.offer
        setupSavedSize = (plan.width, plan.height)
        Log.event("Extend setup saved orientation=\(landscape ? "landscape" : "portrait") main=\(plan.offer.mainLabel)")
        setExtendSetupState(.finishing(plan.offer))
        sendNotice(code: 7, message: "Disposición guardada. Iniciando Extender…")
        waitForSetupDisplayRelease(plan: plan, token: finishToken, attempt: 0)
    }

    private func waitForSetupDisplayRelease(plan: ExtendSetupPlan, token: UUID, attempt: Int) {
        guard !closed, setupToken == token else { return }
        let ready = DisplaySafety.read().map { safety in
            safety.id == plan.mainID && safety.mode == plan.modeID
                && safety.online == [safety.id] && !safety.mirrored
                && safety.bounds == plan.bounds && safety.pixels == plan.pixels
                && abs(safety.refresh - plan.baseline.refresh) < 0.1
        } ?? false
        if ready {
            guard let req = lastRequest, req.appMode == .extend else {
                failExtendSetup(plan.offer, error: "Extend ended before setup finished.",
                                notice: "Extender se detuvo antes de terminar la configuración.")
                return
            }
            setupToken = nil
            setupOffer = nil
            pendingSetupSize = nil
            userStopped = false
            setExtendSetupState(.idle)
            configure(req, force: true)
            return
        }
        if attempt >= 24 {
            failExtendSetup(plan.offer,
                error: "Main display didn't return to \(plan.offer.mainLabel). Set it in Displays and try again.",
                notice: "La pantalla principal no volvió a \(plan.offer.mainLabel). Revísala en Pantallas y vuelve a intentarlo.")
            return
        }
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.waitForSetupDisplayRelease(plan: plan, token: token, attempt: attempt + 1)
        }
    }

    public func cancelExtendSetup() {
        queue.async { [weak self] in self?.cancelExtendSetup(reason: "user", notifyPhone: true) }
    }

    public func useTrackpadInstead() {
        queue.async { [weak self] in
            guard let self, !self.closed, self.lastRequest?.appMode == .extend else { return }
            self.cancelExtendSetup(reason: "use-trackpad", notifyPhone: false)
            self.send(Frame(channel: Channel.control.rawValue, type: ControlType.modeSet.rawValue,
                            body: Data([AppMode.controlView.rawValue])))
        }
    }

    private func cancelExtendSetup(reason: String, notifyPhone: Bool) {
        let offer = setupOffer
        let hadState = setupState != .idle || offer != nil || setupDisplay != nil || setupPlan != nil
        guard hadState else { return }
        stopExtendSetupResources()
        if reason == "mode-switch" || reason == "use-trackpad" || reason == "teardown" {
            setupOffer = nil
            pendingSetupSize = nil
            setupSavedSize = nil
            setExtendSetupState(.idle)
            return
        }
        if let offer {
            setupOffer = offer
            pendingSetupSize = (offer.linkaWidth, offer.linkaHeight)
            userStopped = true
            setExtendSetupState(.needed(offer))
            onStatus?(.needsWindow)
            if notifyPhone {
                sendNotice(code: 3, message: "Extender sigue bloqueado. Abre Linka 2 en la Mac para configurarlo o elige Trackpad.")
            }
        } else {
            setupOffer = nil
            pendingSetupSize = nil
            setExtendSetupState(.idle)
        }
        Log.event("Extend setup cancelled reason=\(reason)")
    }

    private func captureFailed() {
        guard !closed, !userStopped, lastRequest != nil else { return }
        teardownPipeline()
        if selection == nil && !CGPreflightScreenCaptureAccess() {
            waitingForScreen = true
            onStatus?(.needsRecording(currentMode))
            sendNotice(code: 2, message: "Activa Grabación de pantalla para Linka 2 en la Mac. Se reanudará automáticamente.")
            return
        }
        waitingForScreen = false
        // Reuse the owned desktop and the authenticated connection. The generation
        // also invalidates a retry racing with a mode switch, rotation or close.
        let token = generation
        let delay = recovery.nextDelay()
        Log.info("Capture interrupted. Retrying in \(delay)s")
        onStatus?(.recovering)
        let message = delay < 8 ? "Recuperando la imagen…" :
            (currentMode == .extend && virtualDisplay?.layout == nil
             ? "La Mac no pudo activar la pantalla Linka. Puedes cambiar a Trackpad mientras se reintenta."
             : "La Mac no está enviando vídeo. Se reintentará automáticamente.")
        sendNotice(code: 2, message: message)
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.closed, self.generation == token,
                  !self.userStopped, let req = self.lastRequest else { return }
            self.retryWork = nil
            self.configure(req, force: true)
        }
        retryWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func updateAccessibility(force: Bool = false) {
        let trusted = AXIsProcessTrusted()
        if force || trusted != accessTrusted {
            if !trusted { injector.releaseMouse() }
            Log.info("macOS input permission: \(trusted ? "ready" : "blocked")")
            accessTrusted = trusted
            // The permission belongs to the Mac. Keep Android's desktop unobstructed
            // and clear the legacy overlay even if the Mac cannot post input.
            sendNotice(code: 5, message: "")
        }
    }

    private func teardownPipeline() {
        retryWork?.cancel()
        retryWork = nil
        for work in mainWatchWork { work.cancel() }
        mainWatchWork = []
        orientationWork?.cancel()
        generation = UUID()
        stopCursorTimer()
        lastCursorSent = nil
        idleWork?.cancel()
        idleWaitingForAck = false
        lastPixel = nil
        injector.releaseMouse()
        sendQueue.removeAll { $0.frame.channel == Channel.video.rawValue || $0.frame.channel == Channel.cursor.rawValue }
        capturer?.stop()
        capturer = nil
        encoder?.invalidate()
        encoder = nil
    }

    private func requestKeyframe() {
        needKeyframe = true
        if let lastPixel, encoder != nil { onCaptured(lastPixel) }
    }

    private func sendNotice(code: UInt16, message: String) {
        send(Frame(channel: Channel.control.rawValue, type: ControlType.notice.rawValue,
                   body: Notice(code: code, message: message).encode()))
    }

    // MARK: - Capture → encode → video channel

    private var inFlight: Int {
        let sent = Int64(nextFrameId) - 1
        return Int(max(0, sent - ackedFrameId))
    }

    private func nextPts() -> CMTime {
        defer { captureCounter += 1 }
        return CMTime(value: captureCounter, timescale: CMTimeScale(max(streamFps, 1)))
    }

    private func onCaptured(_ pb: CVPixelBuffer) {
        lastPixel = pb
        idleRepeats = 0
        idleWaitingForAck = false
        framesCaptured += 1
        guard encoder != nil, inFlight + pendingEncodes < 3, pendingEncodes < 2 else { return }
        pendingEncodes += 1
        let force = needKeyframe
        needKeyframe = false
        encoder?.encode(pb, pts: nextPts(), forceKeyframe: force)
    }

    private func onEncoded(_ output: VideoEncoder.Output, token: UUID) {
        queue.async {
            guard self.generation == token else { return }
            self.pendingEncodes = max(0, self.pendingEncodes - 1)
            guard self.encoder != nil, !self.closed else { return }
            if self.nextFrameId == 0 {
                self.recovery.reset()
                Log.info("Video ready: \(self.streamW)x\(self.streamH)")
            }
            let frameId = self.nextFrameId
            self.nextFrameId &+= 1
            let ptsUs = UInt64(frameId) * 1_000_000 / UInt64(max(self.streamFps, 1))
            var w = ByteWriter()
            w.u32(self.streamId); w.u32(frameId); w.u64(ptsUs); w.u8(output.keyframe ? 1 : 0)
            w.raw(output.accessUnit)
            self.send(Frame(channel: Channel.video.rawValue, type: VideoType.frame.rawValue, body: w.data))
            self.scheduleIdleRepeat()
        }
    }

    /// Static screens: re-encode the newest capture a few times so decoders that
    /// hold frames still flush the last change (pattern from UTS), then go quiet.
    public static func needsIdleRefresh(mode: AppMode, repeats: Int) -> Bool {
        mode == .extend && repeats == 0
    }

    private func scheduleIdleRepeat() {
        idleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let pb = self.lastPixel, self.encoder != nil, !self.closed else { return }
            guard self.idleRepeats < 2 else { return }
            guard self.inFlight + self.pendingEncodes < 3, self.pendingEncodes < 2 else {
                self.idleWaitingForAck = self.currentMode == .extend
                return
            }
            // Refresh glyphs once after motion, then flush the decoder and sleep.
            let refresh = Self.needsIdleRefresh(mode: self.currentMode, repeats: self.idleRepeats)
            self.idleRepeats += 1
            self.pendingEncodes += 1
            self.encoder?.encode(pb, pts: self.nextPts(), forceKeyframe: refresh || self.needKeyframe)
            self.needKeyframe = false
            self.scheduleIdleRepeat()
        }
        idleWork = work
        queue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    // MARK: - Timers

    private func startPingTimer() {
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.closed else { return }
            if self.lastRequest != nil {
                if self.currentMode == .controlView && self.injector.targetDisplayID != CGMainDisplayID() {
                    self.waitingForScreen = false
                    self.injector.targetDisplayID = CGMainDisplayID()
                    self.captureFailed()
                }
                self.updateAccessibility()
                if !self.userStopped && !self.waitingForScreen { self.observeDesktop() }
                if self.waitingForScreen, CGPreflightScreenCaptureAccess(), let req = self.lastRequest {
                    self.configure(req, force: true)
                }
            }
            if Date().timeIntervalSince(self.lastReceive) > 10, self.handshakeDone {
                Log.info("no frames for 10s; closing")
                self.teardown()
                return
            }
            self.send(Frame(channel: Channel.control.rawValue, type: ControlType.ping.rawValue,
                            body: PingPong(seq: self.pingSeq, timeUs: UInt64(Date().timeIntervalSince1970 * 1e6)).encode()))
            self.pingSeq &+= 1
            self.startPingTimer()
        }
        pingWork = work
        queue.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func startCursorTimer() {
        stopCursorTimer()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.closed else { return }
            if self.clientCursor {
                if let event = CGEvent(source: CGEventSource(stateID: .hidSystemState)) {
                    let p = event.location
                    let b = CGDisplayBounds(self.injector.targetDisplayID)
                    guard !b.isEmpty else { return }
                    let sx = Int16(min(max((p.x - b.minX) / b.width * Double(self.streamW), 0), Double(self.streamW)))
                    let sy = Int16(min(max((p.y - b.minY) / b.height * Double(self.streamH), 0), Double(self.streamH)))
                    if self.lastCursorSent?.0 != sx || self.lastCursorSent?.1 != sy {
                        self.lastCursorSent = (sx, sy)
                        var w = ByteWriter(); w.i16(sx); w.i16(sy); w.u8(1)
                        self.send(Frame(channel: Channel.cursor.rawValue, type: CursorType.pos.rawValue, body: w.data))
                    }
                }
                self.startCursorTimer()
            }
        }
        cursorWork = work
        queue.asyncAfter(deadline: .now() + 0.033, execute: work)
    }

    private func stopCursorTimer() {
        cursorWork?.cancel()
        cursorWork = nil
    }

    // MARK: - Teardown

    private func teardown() {
        guard !closed else { return }
        closed = true
        cancelExtendSetup(reason: "teardown", notifyPhone: false)
        setupSavedSize = nil
        pingWork?.cancel(); cursorWork?.cancel(); idleWork?.cancel()
        teardownPipeline()
        releaseVirtualDisplay(reason: "teardown")
        connection.cancel()
        onClose?()
    }
}

/// One bounded timer per session. A successful encoded frame resets the backoff.
public struct CaptureRecovery {
    private var delay = 0.5
    public init() {}
    public mutating func nextDelay() -> Double {
        defer { delay = min(15, delay * 2) }
        return delay
    }
    public mutating func reset() { delay = 0.5 }
}

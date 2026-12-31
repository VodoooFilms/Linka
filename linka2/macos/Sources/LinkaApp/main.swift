import AppKit
import CoreImage
import Foundation
import LinkaHost
import LinkaProtocol
import Network
import UniformTypeIdentifiers

// Linka.app — minimalist by design (user request):
//   idle      = logo + "Linka" + QR
//   connected = logo + "Linka" + "● Connected"
// The header (logo size, wordmark, spacing) mirrors the Android home screen.
// Nothing else: no dropdowns, titles, IPs or extra buttons.
// (A numeric-code fallback appears only for connections that did not
// come from scanning this QR.)

private let ink = NSColor(calibratedRed: 9.0 / 255.0, green: 18.0 / 255.0, blue: 30.0 / 255.0, alpha: 1) // #09121E
private let linkaGreen = NSColor(calibratedRed: 0.0, green: 0.82, blue: 0.42, alpha: 1)
private let linkaAmber = NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.04, alpha: 1)
private let linkaRed = NSColor(calibratedRed: 1.0, green: 0.27, blue: 0.23, alpha: 1)

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = ProfileStore()
    private let bridgeStore = BridgeStore()
    private var listener: NWListener?
    private var session: HostSession?
    private var ready = false
    private var window: NSWindow?
    private var homeView: NSView!
    private var bridgePanel: BridgePanelView?
    private var bridgeOpen = false
    private var setupPanel: ExtendSetupPanel!
    private var setupState: ExtendSetupState = .idle

    private var qrBox: NSBox!
    private var qrView: NSImageView!
    private var statusRow: NSStackView!
    private var statusDot: NSView!
    private var statusLabel: NSTextField!
    private var codeStack: NSStackView!
    private var codeLabel: NSTextField!
    private var pendingConfirm: ((Bool) -> Void)?
    private var currentPairingToken = randomBytes(32)
    private var lastIP: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        buildWindow()
        startListening()
        refresh()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        listener?.cancel()
        session?.close()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: UI — header (logo + "Linka") and one centered body element.
    // Header values are shared with Android: logo 90, wordmark 30 bold, gap 8.

    private func buildWindow(show: Bool = true) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 600),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "Linka"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = ink
        window.center()
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 330, height: 560)
        self.window = window

        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = ink.cgColor
        window.contentView = container
        homeView = container

        // Header: logo, then the wordmark "Linka" right below (same as mobile).
        let logoView = NSImageView()
        if let path = Bundle.main.path(forResource: "LinkaLogo", ofType: "png"),
           let image = NSImage(contentsOfFile: path) {
            logoView.image = image
        } else {
            logoView.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "Linka")
        }
        logoView.imageScaling = .scaleProportionallyUpOrDown
        logoView.translatesAutoresizingMaskIntoConstraints = false
        logoView.widthAnchor.constraint(equalToConstant: 90).isActive = true
        logoView.heightAnchor.constraint(equalToConstant: 90).isActive = true

        let wordmark = NSTextField(labelWithString: "Linka")
        wordmark.font = .systemFont(ofSize: 30, weight: .bold) // same as Android 30sp bold
        wordmark.textColor = .white
        wordmark.alignment = .center

        let header = NSStackView(views: [logoView, wordmark])
        header.orientation = .vertical
        header.alignment = .centerX
        header.spacing = 8
        header.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(header)

        // Body: everything below the header. Its content (QR, status or the
        // pairing-code fallback) is always centered inside it.
        let body = NSView()
        body.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(body)

        // Full-width Bridge button (same role as the Android Bridge button
        // under the Trackpad/Extender toggle). Local Bridge works even before
        // a phone connects; items wait for the phone's next Bridge open.
        let bridgeButton = NSButton(title: "Bridge", target: self, action: #selector(openBridge))
        styleLinkaButton(bridgeButton, title: "Bridge", background: linkaGreen, border: linkaGreen,
                         text: NSColor(calibratedRed: 0.055, green: 0.11, blue: 0.16, alpha: 1),
                         fontSize: 16, weight: .semibold, kern: 0)
        bridgeButton.layer?.cornerRadius = 14
        bridgeButton.translatesAutoresizingMaskIntoConstraints = false
        bridgeButton.toolTip = "Send text, images and files between this Mac and your phone"
        container.addSubview(bridgeButton)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor, constant: 40),
            header.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            body.topAnchor.constraint(equalTo: header.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: bridgeButton.topAnchor, constant: -8),
            bridgeButton.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            bridgeButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            bridgeButton.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -24),
            bridgeButton.heightAnchor.constraint(equalToConstant: 50),
        ])

        // QR (idle): white rounded card, centered in the body.
        let qrView = NSImageView()
        self.qrView = qrView
        qrView.imageScaling = .scaleAxesIndependently
        qrView.translatesAutoresizingMaskIntoConstraints = false
        qrView.widthAnchor.constraint(equalToConstant: 228).isActive = true
        qrView.heightAnchor.constraint(equalToConstant: 228).isActive = true
        refreshQR()
        let qrBox = NSBox()
        self.qrBox = qrBox
        qrBox.boxType = .custom
        qrBox.fillColor = .white
        qrBox.borderWidth = 0
        qrBox.cornerRadius = 18
        qrBox.contentViewMargins = .zero
        qrBox.translatesAutoresizingMaskIntoConstraints = false
        qrBox.addSubview(qrView)
        body.addSubview(qrBox)

        // Connected: green dot + "Connected", centered in the body.
        let dot = NSView()
        statusDot = dot
        dot.wantsLayer = true
        dot.layer?.backgroundColor = linkaGreen.cgColor
        dot.layer?.cornerRadius = 6
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 12).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 12).isActive = true

        statusLabel = NSTextField(labelWithString: "Connected")
        statusLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        statusLabel.textColor = .white
        statusLabel.alignment = .center

        let row = NSStackView(views: [dot, statusLabel])
        statusRow = row
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        row.isHidden = true
        body.addSubview(row)

        // Fallback only (hidden normally): numeric-code confirmation for
        // connections that did not scan this QR.
        codeLabel = NSTextField(labelWithString: "000000")
        codeLabel.font = .monospacedSystemFont(ofSize: 40, weight: .bold)
        codeLabel.textColor = .white
        codeLabel.alignment = .center
        let confirmButton = NSButton(title: "Yes, this Mac", target: self, action: #selector(confirmTapped))
        confirmButton.bezelStyle = .rounded
        confirmButton.wantsLayer = true
        confirmButton.layer?.backgroundColor = linkaGreen.cgColor
        confirmButton.layer?.cornerRadius = 8
        confirmButton.isBordered = false
        confirmButton.contentTintColor = .white
        let rejectButton = NSButton(title: "Reject", target: self, action: #selector(rejectTapped))
        rejectButton.bezelStyle = .rounded
        rejectButton.bezelColor = NSColor(calibratedRed: 0.07, green: 0.10, blue: 0.15, alpha: 1)
        let buttonRow = NSStackView(views: [rejectButton, confirmButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 12
        buttonRow.alignment = .centerX
        codeStack = NSStackView(views: [codeLabel, buttonRow])
        codeStack.orientation = .vertical
        codeStack.spacing = 10
        codeStack.alignment = .centerX
        codeStack.isHidden = true
        codeStack.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(codeStack)

        // Guided Extend setup panel (hidden unless the host asks for it).
        let setupPanel = ExtendSetupPanel()
        self.setupPanel = setupPanel
        setupPanel.onPrimary = { [weak self] in self?.setupPrimaryTapped() }
        setupPanel.onSecondary = { [weak self] in self?.setupSecondaryTapped() }
        body.addSubview(setupPanel)

        NSLayoutConstraint.activate([
            qrBox.widthAnchor.constraint(equalToConstant: 260),
            qrBox.heightAnchor.constraint(equalToConstant: 260),
            qrView.centerXAnchor.constraint(equalTo: qrBox.centerXAnchor),
            qrView.centerYAnchor.constraint(equalTo: qrBox.centerYAnchor),
            qrBox.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            qrBox.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            row.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            row.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            codeStack.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            codeStack.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            setupPanel.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            setupPanel.centerYAnchor.constraint(equalTo: body.centerYAnchor),
        ])

        _ = body

        if show {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // Offscreen render for visual checks:
    //   Linka --preview out.png [--connected] [--bridge] [--setup] [--setup-waiting]
    func renderPreview(to path: String, connected: Bool, bridge: Bool = false, setupPreview: String? = nil) {
        buildWindow(show: false)
        if bridge {
            ensureBridgePanel()
            if let panel = bridgePanel {
                bridgeOpen = true
                panel.setDisplays([
                    Screenshot.Display(id: 1, label: "Monitor 1"),
                    Screenshot.Display(id: 2, label: "Monitor 2"),
                ])
                window?.contentView = panel
                resizeWindow(to: NSSize(width: 560, height: 720))
                panel.resetForOpen()
                panel.setItems(previewBridgeItems())
                panel.layoutSubtreeIfNeeded()
            }
        } else if let setupPreview {
            qrBox.isHidden = true
            statusRow.isHidden = true
            let offer = ExtendSetupOffer(mainWidth: 1920, mainHeight: 1080, mainRefreshHz: 60,
                                         linkaWidth: 720, linkaHeight: 1600)
            setupPanel.update(setupPreview == "waiting" ? .waiting(offer) : .needed(offer))
        } else if connected {
            qrBox.isHidden = true
            showStatus("Connected", color: linkaGreen)
        } else {
            statusRow.isHidden = true
        }
        guard let view = window?.contentView else { return }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }

    private func previewBridgeItems() -> [BridgeItem] {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        var items: [BridgeItem] = []
        items.append(BridgeItem(id: Data(repeating: 0x11, count: 16), source: .phone, kind: .text,
                                timestampMs: now - 420_000, filename: "", mime: "text/plain",
                                content: Data("Hola desde el móvil 👋 — nos vemos a las 17:30 en la sala grande.".utf8)))
        if let png = previewImageData() {
            items.append(BridgeItem(id: Data(repeating: 0x22, count: 16), source: .pc, kind: .image,
                                    timestampMs: now - 300_000, filename: "linka-bridge-demo.png",
                                    mime: "image/png", content: png))
        }
        items.append(BridgeItem(id: Data(repeating: 0x33, count: 16), source: .phone, kind: .file,
                                timestampMs: now - 180_000, filename: "presupuesto-final.pdf",
                                mime: "application/pdf", content: Data(count: 1_843_200)))
        items.append(BridgeItem(id: Data(repeating: 0x44, count: 16), source: .pc, kind: .text,
                                timestampMs: now - 60_000, filename: "", mime: "text/plain",
                                content: Data("https://github.com/VodoooFilms/Linka".utf8)))
        return items
    }

    private func previewImageData() -> Data? {
        let image = NSImage(size: NSSize(width: 640, height: 360))
        image.lockFocus()
        let gradient = NSGradient(colors: [
            NSColor(calibratedRed: 0.05, green: 0.16, blue: 0.28, alpha: 1),
            NSColor(calibratedRed: 0.06, green: 0.42, blue: 0.36, alpha: 1),
        ])
        gradient?.draw(in: NSRect(x: 0, y: 0, width: 640, height: 360), angle: 20)
        NSColor(calibratedRed: 0.07, green: 0.11, blue: 0.17, alpha: 0.92).setFill()
        NSBezierPath(roundedRect: NSRect(x: 64, y: 52, width: 512, height: 256), xRadius: 18, yRadius: 18).fill()
        NSColor(calibratedRed: 0.38, green: 0.9, blue: 0.78, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 88, y: 272, width: 12, height: 12)).fill()
        NSColor(calibratedRed: 0.15, green: 0.24, blue: 0.34, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 112, y: 268, width: 180, height: 18), xRadius: 9, yRadius: 9).fill()
        let title = NSAttributedString(string: "Linka Bridge", attributes: [
            .font: NSFont.systemFont(ofSize: 36, weight: .bold), .foregroundColor: NSColor.white,
        ])
        title.draw(at: NSPoint(x: 218, y: 168))
        let subtitle = NSAttributedString(string: "Mac  ⇄  Android", attributes: [
            .font: NSFont.systemFont(ofSize: 18, weight: .medium),
            .foregroundColor: NSColor(calibratedRed: 0.38, green: 0.9, blue: 0.78, alpha: 1),
        ])
        subtitle.draw(at: NSPoint(x: 238, y: 128))
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    @objc private func confirmTapped() { finishPairing(ok: true) }
    @objc private func rejectTapped() { finishPairing(ok: false) }

    private func finishPairing(ok: Bool) {
        let confirm = pendingConfirm
        pendingConfirm = nil
        codeStack.isHidden = true
        if session != nil && setupState == .idle { statusRow?.isHidden = false }
        confirm?(ok)
    }

    // MARK: state

    private func showStatus(_ text: String, color: NSColor) {
        statusLabel?.stringValue = text
        statusDot?.layer?.backgroundColor = color.cgColor
        statusRow?.isHidden = setupState != .idle || pendingConfirm != nil
    }

    private func refresh() {
        let ip = localIPv4Address()
        if session == nil && lastIP != ip {
            lastIP = ip
            rotateQRToken()
        }
        qrBox?.isHidden = session != nil
        if session == nil {
            statusRow?.isHidden = true
            setupPanel?.isHidden = true
        } else if pendingConfirm != nil {
            statusRow?.isHidden = true
            setupPanel?.isHidden = true
        } else if setupState != .idle {
            statusRow?.isHidden = true
            setupPanel?.isHidden = false
        } else {
            setupPanel?.isHidden = true
            statusRow?.isHidden = false
        }
    }

    private func applyExtendSetupState(_ state: ExtendSetupState, openDisplays: Bool = true) {
        let wasWaiting: Bool
        if case .waiting = setupState { wasWaiting = true } else { wasWaiting = false }
        setupState = state
        setupPanel?.update(state)
        switch state {
        case .idle:
            if session != nil && pendingConfirm == nil {
                statusRow?.isHidden = false
            } else {
                statusRow?.isHidden = true
            }
        default:
            setupPanel?.isHidden = false
            statusRow?.isHidden = true
            codeStack?.isHidden = true
        }
        if openDisplays, case .waiting = state, !wasWaiting {
            openDisplaysSettings()
        }
    }

    @objc private func setupPrimaryTapped() {
        switch setupState {
        case .needed, .failed:
            session?.startExtendSetup()
        case .waiting:
            openDisplaysSettings()
        default:
            break
        }
    }

    @objc private func setupSecondaryTapped() {
        switch setupState {
        case .needed, .failed:
            session?.useTrackpadInstead()
        case .waiting:
            session?.cancelExtendSetup()
        default:
            break
        }
    }

    private func openDisplaysSettings() {
        for identifier in ["com.apple.Displays-Settings.extension", "com.apple.preference.displays"] {
            if let url = URL(string: "x-apple.systempreferences:\(identifier)"), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    private func rotateQRToken() {
        currentPairingToken = randomBytes(32)
        refreshQR()
    }

    private func refreshQR() {
        guard let ip = localIPv4Address(), let qr = makeQRImage(payload: pairPayload(ip: ip)) else { return }
        qrView?.image = qr
    }

    // MARK: listening (the phone dials us after scanning the QR)

    private func startListening() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters, on: NWEndpoint.Port(rawValue: UInt16(Proto.port))!) else { return }
        listener.service = NWListener.Service(name: ProcessInfo.processInfo.hostName, type: Proto.serviceType)
        listener.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                switch state {
                case .ready: self?.ready = true
                case .failed: self?.ready = false
                default: break
                }
                self?.refresh()
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.makeSession(connection)
        }
        self.listener = listener
        listener.start(queue: .main)
    }

    private func makeSession(_ connection: NWConnection) {
        guard session == nil else { connection.cancel(); return }
        let token = currentPairingToken
        let active = HostSession(
            connection: connection, store: store, hostName: ProcessInfo.processInfo.hostName,
            confirmSas: { [weak self] code, completion in
                DispatchQueue.main.async {
                    guard let self else { completion(false); return }
                    self.pendingConfirm = completion
                    self.codeLabel.stringValue = code
                    self.statusRow?.isHidden = true
                    self.codeStack.isHidden = false
                    self.codeStack.superview?.window?.makeKeyAndOrderFront(nil)
                }
            },
            pairingTokenProvider: { token }, bridge: bridgeStore)
        session = active
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.setupState = .idle
            self.setupPanel?.update(.idle)
            self.qrBox?.isHidden = true
            if self.pendingConfirm == nil {
                self.showStatus("Connected", color: linkaGreen)
            }
        }
        active.onStatus = { [weak self, weak active] state in
            guard let self, let active, self.session === active else { return }
            DispatchQueue.main.async {
                guard self.session === active, self.pendingConfirm == nil else { return }
                switch state {
                case .trackpad, .extended(_), .sharingWindow, .needsWindow:
                    self.showStatus("Connected", color: linkaGreen)
                case .needsRecording(_):
                    self.showStatus("Screen recording needed", color: linkaAmber)
                case .recovering:
                    self.showStatus("Reconnecting image…", color: linkaAmber)
                case .captureStopped:
                    self.showStatus("No image — check permissions", color: linkaRed)
                }
            }
        }
        active.onExtendSetup = { [weak self, weak active] state in
            guard let self else { return }
            DispatchQueue.main.async {
                guard let active, self.session === active else { return }
                self.applyExtendSetupState(state)
            }
        }
        active.onBridgeChange = { [weak self] in
            self?.refreshBridgePanel()
        }
        active.onClose = { [weak self, weak active] in
            guard let self else { return }
            DispatchQueue.main.async {
                guard let active, self.session === active else { return }
                self.session = nil
                self.applyExtendSetupState(.idle, openDisplays: false)
                self.rotateQRToken()
                self.refresh()
            }
        }
        active.start()
    }

    // MARK: Bridge (local Mac panel + shared feed with the phone)

    private func ensureBridgePanel() {
        guard bridgePanel == nil else { return }
        let panel = BridgePanelView(frame: NSRect(x: 0, y: 0, width: 560, height: 720))
        panel.autoresizingMask = [.width, .height]
        panel.onBack = { [weak self] in self?.closeBridge() }
        panel.onSendText = { [weak self] text in
            guard let self else { return "Linka is closing." }
            return self.sendLocalText(text)
        }
        panel.onSendFile = { [weak self] url in
            guard let self else { return "Linka is closing." }
            return self.sendLocalFile(url)
        }
        panel.onDropImage = { [weak self] data, type in
            guard let self else { return "Linka is closing." }
            return self.deliverBridgeItem(kind: .image, filename: "Image." + (type.preferredFilenameExtension ?? "png"),
                mime: type.preferredMIMEType ?? "image/png", content: data)
        }
        panel.onCapture = { [weak self] displayID in self?.captureLocalBridge(displayID: displayID) }
        panel.onClear = { [weak self] in self?.clearLocalBridge() }
        bridgePanel = panel
    }

    @objc private func openBridge() {
        guard !bridgeOpen, let window else { return }
        ensureBridgePanel()
        guard let panel = bridgePanel else { return }
        bridgeOpen = true
        window.makeFirstResponder(nil)
        panel.setDisplays(Screenshot.onlineDisplays(excluding: nil))
        panel.resetForOpen()
        panel.setCapturing(false)
        window.contentView = panel
        resizeWindow(to: NSSize(width: 560, height: 720))
        panel.setItems(bridgeStore.snapshot())
        panel.needsLayout = true
        panel.layoutSubtreeIfNeeded()
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func closeBridge() {
        guard bridgeOpen else { return }
        bridgeOpen = false
        window?.makeFirstResponder(nil)
        if let homeView { window?.contentView = homeView }
        resizeWindow(to: NSSize(width: 360, height: 600))
        window?.contentView?.layoutSubtreeIfNeeded()
        refresh()
    }

    private func resizeWindow(to contentSize: NSSize) {
        guard let window else { return }
        let old = window.frame
        let newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize))
        // Keep the top-left corner anchored so the window grows downward.
        let origin = NSPoint(x: old.minX, y: old.maxY - newFrame.height)
        window.setFrame(NSRect(origin: origin, size: newFrame.size), display: true)
    }

    private func refreshBridgePanel() {
        bridgePanel?.setItems(bridgeStore.snapshot())
    }

    private func deliverBridgeItem(kind: BridgeKind, filename: String, mime: String, content: Data) -> String? {
        if let session {
            return session.sendBridgeItem(kind: kind, filename: filename, mime: mime, content: content)
        }
        let item = BridgeItem(id: randomBytes(16), source: .pc, kind: kind,
                              timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
                              filename: filename, mime: mime, content: content)
        switch bridgeStore.add(item) {
        case .success:
            refreshBridgePanel()
            return nil
        case .failure(let error):
            return error.description
        }
    }

    private func sendLocalText(_ text: String) -> String? {
        deliverBridgeItem(kind: .text, filename: "", mime: "text/plain", content: Data(text.utf8))
    }

    private func sendLocalFile(_ url: URL) -> String? {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        if values?.isRegularFile != true {
            return "Folders are not supported. Choose a file."
        }
        if let size = values?.fileSize, size > BridgeLimits.maxItemBytes {
            return tooLargeBridgeMessage(bytes: size)
        }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var data = Data()
            while true {
                let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
                if chunk.isEmpty { break }
                data.append(chunk)
                if data.count > BridgeLimits.maxItemBytes {
                    return tooLargeBridgeMessage(bytes: data.count)
                }
            }
            let type = UTType(filenameExtension: url.pathExtension.lowercased())
            let mime = type?.preferredMIMEType ?? "application/octet-stream"
            let isImage = type?.conforms(to: .image) == true || mime.hasPrefix("image/")
            return deliverBridgeItem(kind: isImage ? .image : .file, filename: url.lastPathComponent,
                                     mime: mime, content: data)
        } catch {
            return "Could not read file: \(error.localizedDescription)"
        }
    }

    private func tooLargeBridgeMessage(bytes: Int) -> String {
        String(format: "File too large (%.1fMB). Maximum is 25MB.", Double(bytes) / (1024.0 * 1024.0))
    }

    private func captureLocalBridge(displayID: CGDirectDisplayID?) {
        if let session {
            session.captureBridge(displayID: displayID.map { UInt32($0) }) { [weak self] error in
                guard let self else { return }
                self.bridgePanel?.setCapturing(false)
                if let error { self.bridgePanel?.showError(error) } else { self.refreshBridgePanel() }
            }
            return
        }
        Screenshot.captureBridgeImage(displayID: displayID) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.bridgePanel?.setCapturing(false)
                switch result {
                case .success(let shot):
                    let stamp = Int(Date().timeIntervalSince1970)
                    let item = BridgeItem(
                        id: randomBytes(16), source: .pc, kind: .image,
                        timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
                        filename: "linka-bridge-\(stamp).\(shot.mime == "image/jpeg" ? "jpg" : "png")",
                        mime: shot.mime, content: shot.data)
                    switch self.bridgeStore.add(item) {
                    case .success: self.refreshBridgePanel()
                    case .failure(let error): self.bridgePanel?.showError(error.description)
                    }
                case .failure(let error):
                    self.bridgePanel?.showError("Screen capture failed: \(error)")
                }
            }
        }
    }

    private func clearLocalBridge() {
        if let session {
            session.clearBridge()
        } else {
            bridgeStore.clear()
            refreshBridgePanel()
        }
    }

    // MARK: QR + IP helpers

    private func pairPayload(ip: String) -> String {
        var components = URLComponents()
        components.scheme = "linka"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "h", value: ip),
            URLQueryItem(name: "p", value: String(Proto.port)),
            URLQueryItem(name: "id", value: store.hostId.hexString),
            URLQueryItem(name: "t", value: currentPairingToken.hexString),
        ]
        return components.string ?? "linka://pair?h=\(ip)&p=\(Proto.port)"
    }

    private func makeQRImage(payload: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 14, y: 14))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    private func localIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var best: String?
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            if name.hasPrefix("lo") || name.hasPrefix("awdl") || name.hasPrefix("llw") { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostname)
                if name == "en0" { best = ip; break }
                if best == nil { best = ip }
            }
        }
        return best
    }
}

let arguments = CommandLine.arguments
if let flag = arguments.firstIndex(of: "--preview"), flag + 1 < arguments.count {
    let previewApp = NSApplication.shared
    previewApp.setActivationPolicy(.prohibited)
    let preview = AppDelegate()
    let setupPreview: String? = arguments.contains("--setup-waiting") ? "waiting"
        : (arguments.contains("--setup") ? "needed" : nil)
    preview.renderPreview(to: arguments[flag + 1], connected: arguments.contains("--connected"),
                          bridge: arguments.contains("--bridge"), setupPreview: setupPreview)
    exit(0)
}

let delegate = AppDelegate()
let app = NSApplication.shared
app.delegate = delegate
app.run()

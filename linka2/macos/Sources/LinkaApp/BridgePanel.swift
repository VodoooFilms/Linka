import AppKit
import LinkaHost
import LinkaProtocol
import UniformTypeIdentifiers

// Palette shared with the home screen and Android Bridge panel.
private let bridgeInk = NSColor(calibratedRed: 9.0 / 255.0, green: 18.0 / 255.0, blue: 30.0 / 255.0, alpha: 1)
private let bridgePanelFill = NSColor(calibratedRed: 18.0 / 255.0, green: 34.0 / 255.0, blue: 51.0 / 255.0, alpha: 1)
private let bridgePanel2 = NSColor(calibratedRed: 23.0 / 255.0, green: 42.0 / 255.0, blue: 61.0 / 255.0, alpha: 1)
private let bridgeLine = NSColor(calibratedRed: 38.0 / 255.0, green: 60.0 / 255.0, blue: 80.0 / 255.0, alpha: 1)
private let bridgeMuted = NSColor(calibratedRed: 143.0 / 255.0, green: 163.0 / 255.0, blue: 179.0 / 255.0, alpha: 1)
private let bridgeText = NSColor(calibratedRed: 236.0 / 255.0, green: 244.0 / 255.0, blue: 250.0 / 255.0, alpha: 1)
private let bridgeMint = NSColor(calibratedRed: 96.0 / 255.0, green: 230.0 / 255.0, blue: 200.0 / 255.0, alpha: 1)
private let bridgeGreen = NSColor(calibratedRed: 0.0, green: 0.82, blue: 0.42, alpha: 1)
private let bridgePhoneBorder = NSColor(calibratedRed: 30.0 / 255.0, green: 107.0 / 255.0, blue: 85.0 / 255.0, alpha: 1)
private let bridgePcBorder = NSColor(calibratedRed: 44.0 / 255.0, green: 77.0 / 255.0, blue: 117.0 / 255.0, alpha: 1)
private let bridgeImageFill = NSColor(calibratedRed: 11.0 / 255.0, green: 21.0 / 255.0, blue: 34.0 / 255.0, alpha: 1)
private let bridgeRed = NSColor(calibratedRed: 1.0, green: 0.42, blue: 0.40, alpha: 1)

/// Shared styled button helper used by the home screen and Bridge panel.
func styleLinkaButton(_ button: NSButton, title: String, background: NSColor, border: NSColor, text: NSColor,
                      fontSize: CGFloat = 11, weight: NSFont.Weight = .heavy, kern: CGFloat = 0.5) {
    button.isBordered = false
    button.wantsLayer = true
    button.layer?.backgroundColor = background.cgColor
    button.layer?.borderColor = border.cgColor
    button.layer?.borderWidth = 1
    button.layer?.cornerRadius = 7
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    button.attributedTitle = NSAttributedString(string: title, attributes: [
        .font: NSFont.systemFont(ofSize: fontSize, weight: weight),
        .foregroundColor: text,
        .kern: kern,
        .paragraphStyle: paragraph,
    ])
}

private func formatBridgeBytes(_ bytes: Int) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
    return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
}

private let bridgeTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm"
    return formatter
}()

private func bridgeTextHeight(_ text: String, width: CGFloat, font: NSFont, lineSpacing: CGFloat = 3) -> CGFloat {
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineBreakMode = .byWordWrapping
    paragraph.lineSpacing = lineSpacing
    let rect = (text as NSString).boundingRect(
        with: NSSize(width: max(40, width), height: .greatestFiniteMagnitude),
        options: [.usesLineFragmentOrigin, .usesFontLeading],
        attributes: [.font: font, .paragraphStyle: paragraph]
    )
    return max(ceil(rect.height), ceil(font.ascender - font.descender + font.leading))
}

class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// One Bridge card (text, image or file) matching the Linka 1.0 Bridge feed.
final class BridgeCardView: FlippedView {
    private let item: BridgeItem
    var onCopy: ((String, NSButton) -> Void)?
    var onDownload: ((BridgeItem, String) -> Void)?

    private let sourceLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let bodyText = NSTextField(wrappingLabelWithString: "")
    private let imageView = NSImageView()
    private let fileIcon = NSTextField(labelWithString: "📄")
    private let fileName = NSTextField(labelWithString: "")
    private let fileSize = NSTextField(labelWithString: "")
    private let actionButton = NSButton()
    private let bodyFont = NSFont.systemFont(ofSize: 15)
    private let image: NSImage?
    private var imageHeight: CGFloat = 0

    init(item: BridgeItem) {
        self.item = item
        if item.kind == .image { self.image = NSImage(data: item.content) } else { self.image = nil }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = bridgePanelFill.cgColor
        layer?.cornerRadius = 14
        layer?.borderWidth = 1
        layer?.borderColor = (item.source == .phone ? bridgePhoneBorder : bridgePcBorder).cgColor

        let sourceName = item.source == .phone ? "PHONE" : "PC"
        let kindName: String
        switch item.kind {
        case .text: kindName = "TEXT"
        case .image: kindName = "IMAGE"
        case .file: kindName = "FILE"
        }
        sourceLabel.stringValue = "\(sourceName) / \(kindName)"
        sourceLabel.font = .systemFont(ofSize: 10, weight: .heavy)
        sourceLabel.textColor = bridgeMuted
        sourceLabel.lineBreakMode = .byTruncatingTail
        let time = Date(timeIntervalSince1970: Double(item.timestampMs) / 1000.0)
        timeLabel.stringValue = bridgeTimeFormatter.string(from: item.timestampMs > 0 ? time : Date())
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .heavy)
        timeLabel.textColor = bridgeMuted
        timeLabel.alignment = .right
        addSubview(sourceLabel)
        addSubview(timeLabel)

        switch item.kind {
        case .text:
            let text = String(data: item.content, encoding: .utf8) ?? ""
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byWordWrapping
            paragraph.lineSpacing = 3
            bodyText.attributedStringValue = NSAttributedString(string: text, attributes: [
                .font: bodyFont, .foregroundColor: bridgeText, .paragraphStyle: paragraph,
            ])
            bodyText.maximumNumberOfLines = 0
            bodyText.cell?.wraps = true
            bodyText.cell?.truncatesLastVisibleLine = false
            bodyText.isSelectable = true
            bodyText.isEditable = false
            bodyText.drawsBackground = false
            bodyText.isBordered = false
            addSubview(bodyText)
            configureAction(title: "COPY", selector: #selector(copyTapped))
        case .image:
            if let image {
                imageView.image = image
                imageView.imageScaling = .scaleProportionallyUpOrDown
                imageView.imageAlignment = .alignCenter
                imageView.wantsLayer = true
                imageView.layer?.backgroundColor = bridgeImageFill.cgColor
                imageView.layer?.cornerRadius = 8
                imageView.layer?.masksToBounds = true
                addSubview(imageView)
            } else {
                bodyText.stringValue = "Image preview unavailable."
                bodyText.font = bodyFont
                bodyText.textColor = bridgeMuted
                bodyText.maximumNumberOfLines = 0
                addSubview(bodyText)
            }
            configureAction(title: "DOWNLOAD", selector: #selector(downloadTapped))
        case .file:
            fileIcon.font = .systemFont(ofSize: 24)
            addSubview(fileIcon)
            fileName.stringValue = item.filename.isEmpty ? "file" : item.filename
            fileName.font = .systemFont(ofSize: 14.5, weight: .semibold)
            fileName.textColor = bridgeText
            fileName.lineBreakMode = .byTruncatingMiddle
            fileName.maximumNumberOfLines = 1
            addSubview(fileName)
            fileSize.stringValue = formatBridgeBytes(item.content.count)
            fileSize.font = .systemFont(ofSize: 12)
            fileSize.textColor = bridgeMuted
            addSubview(fileSize)
            configureAction(title: "DOWNLOAD", selector: #selector(downloadTapped))
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func configureAction(title: String, selector: Selector) {
        actionButton.target = self
        actionButton.action = selector
        styleLinkaButton(actionButton, title: title, background: bridgePanel2, border: bridgeLine, text: bridgeMuted)
        addSubview(actionButton)
    }

    @objc private func copyTapped() {
        guard let text = String(data: item.content, encoding: .utf8) else { return }
        onCopy?(text, actionButton)
    }

    @objc private func downloadTapped() {
        onDownload?(item, suggestedDownloadName())
    }

    func resetActionTitle() {
        let title = item.kind == .text ? "COPY" : "DOWNLOAD"
        styleLinkaButton(actionButton, title: title, background: bridgePanel2, border: bridgeLine, text: bridgeMuted)
    }

    /// Lays out the card for `width` and returns the total height.
    @discardableResult
    func layoutCard(width: CGFloat) -> CGFloat {
        let pad: CGFloat = 12
        let contentW = max(80, width - pad * 2)
        let metaH: CGFloat = 14
        sourceLabel.frame = NSRect(x: pad, y: pad - 1, width: contentW - 46, height: metaH)
        timeLabel.frame = NSRect(x: width - pad - 42, y: pad - 1, width: 42, height: metaH)
        let bodyTop = pad + metaH + 8
        var bodyBottom: CGFloat
        switch item.kind {
        case .text:
            let text = String(data: item.content, encoding: .utf8) ?? ""
            let textH = bridgeTextHeight(text, width: contentW, font: bodyFont)
            bodyText.frame = NSRect(x: pad, y: bodyTop, width: contentW, height: textH + 2)
            bodyBottom = bodyTop + textH + 2
        case .image:
            if let image, image.size.width > 0, image.size.height > 0 {
                let ratio = min(max(image.size.height / image.size.width, 0.05), 20)
                imageHeight = min(360, max(56, contentW * ratio))
                imageView.frame = NSRect(x: pad, y: bodyTop, width: contentW, height: imageHeight)
            } else {
                imageHeight = 20
                bodyText.frame = NSRect(x: pad, y: bodyTop, width: contentW, height: imageHeight)
            }
            bodyBottom = bodyTop + imageHeight
        case .file:
            let rowH: CGFloat = 38
            fileIcon.frame = NSRect(x: pad, y: bodyTop + 1, width: 30, height: 32)
            fileName.frame = NSRect(x: pad + 36, y: bodyTop, width: contentW - 36, height: 20)
            fileSize.frame = NSRect(x: pad + 36, y: bodyTop + 20, width: contentW - 36, height: 16)
            bodyBottom = bodyTop + rowH
        }
        let buttonTop = bodyBottom + 10
        actionButton.frame = NSRect(x: pad, y: buttonTop, width: 96, height: 32)
        return ceil(buttonTop + 32 + pad)
    }

    func suggestedDownloadName() -> String {
        if item.kind == .image {
            if !item.filename.isEmpty { return item.filename }
            let ext: String
            if item.mime == "image/jpeg" { ext = "jpg" }
            else if item.mime == "image/gif" { ext = "gif" }
            else if item.mime == "image/webp" { ext = "webp" }
            else { ext = "png" }
            return "linka-bridge-\(item.id.hexString.prefix(8)).\(ext)"
        }
        if item.filename.isEmpty { return "file" }
        return item.filename
    }
}

/// Native Mac Bridge panel (Linka 1.0 Bridge parity): Back, title, Capture +
/// monitor picker + Clear, feed of cards, composer with Send and Upload File.
final class BridgePanelView: FlippedView {
    var onBack: (() -> Void)?
    var onSendText: ((String) -> String?)?
    var onDropImage: ((Data, UTType) -> String?)?
    private let dropOutline = CALayer()
    var onSendFile: ((URL) -> String?)?
    var onCapture: ((CGDirectDisplayID?) -> Void)?
    var onClear: (() -> Void)?

    private let backButton = NSButton()
    private let titleLabel = NSTextField(labelWithString: "Bridge")
    private let captureButton = NSButton()
    private let clearButton = NSButton()
    private let headerDivider = NSView()
    private let composerDivider = NSView()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let scrollView = NSScrollView()
    private let docView = FlippedView()
    private let emptyLabel = NSTextField(wrappingLabelWithString:
        "Drop files, photos or text here to share them through Bridge.")
    private let inputBox = NSView()
    private let inputField = NSTextField()
    private let sendButton = NSButton()
    private let uploadButton = NSButton()

    private var monitorButtons: [NSButton] = []
    private var displays: [Screenshot.Display] = []
    private var selectedDisplayID: CGDirectDisplayID?
    private var cards: [BridgeCardView] = []
    private var items: [BridgeItem] = []
    private var lastItemID: Data?
    private var capturing = false
    private var errorMessage: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = bridgeInk.cgColor
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        backButton.target = self
        backButton.action = #selector(backTapped)
        styleLinkaButton(backButton, title: "BACK", background: bridgePanel2, border: bridgeLine, text: bridgeText)
        addSubview(backButton)

        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.textColor = .white
        addSubview(titleLabel)

        captureButton.target = self
        captureButton.action = #selector(captureTapped)
        addSubview(captureButton)
        refreshCaptureButton()

        clearButton.target = self
        clearButton.action = #selector(clearTapped)
        styleLinkaButton(clearButton, title: "CLEAR", background: bridgePanel2, border: bridgeLine, text: bridgeMuted)
        addSubview(clearButton)

        for divider in [headerDivider, composerDivider] {
            divider.wantsLayer = true
            divider.layer?.backgroundColor = bridgeLine.cgColor
            addSubview(divider)
        }

        errorLabel.font = .systemFont(ofSize: 12.5)
        errorLabel.textColor = bridgeRed
        errorLabel.maximumNumberOfLines = 0
        errorLabel.isHidden = true
        addSubview(errorLabel)

        registerForDraggedTypes([.fileURL, .png, .tiff, .string] +
            NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        dropOutline.borderColor = bridgeMint.cgColor
        dropOutline.backgroundColor = bridgeMint.withAlphaComponent(0.08).cgColor
        dropOutline.borderWidth = 2
        dropOutline.cornerRadius = 12
        dropOutline.zPosition = 10
        dropOutline.isHidden = true
        layer?.addSublayer(dropOutline)
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.documentView = docView
        addSubview(scrollView)

        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = bridgeMuted
        emptyLabel.alignment = .center
        emptyLabel.maximumNumberOfLines = 0
        addSubview(emptyLabel)

        inputBox.wantsLayer = true
        inputBox.layer?.backgroundColor = bridgePanelFill.cgColor
        inputBox.layer?.borderColor = bridgeLine.cgColor
        inputBox.layer?.borderWidth = 1
        inputBox.layer?.cornerRadius = 8
        addSubview(inputBox)

        inputField.isBordered = false
        inputField.drawsBackground = false
        inputField.focusRingType = .none
        inputField.font = .systemFont(ofSize: 14.5)
        inputField.textColor = bridgeText
        inputField.placeholderString = "Send text locally"
        inputField.cell?.usesSingleLineMode = true
        inputField.cell?.wraps = false
        inputField.cell?.isScrollable = true
        inputField.target = self
        inputField.action = #selector(sendTapped)
        inputBox.addSubview(inputField)

        sendButton.target = self
        sendButton.action = #selector(sendTapped)
        styleLinkaButton(sendButton, title: "SEND", background: bridgeMint, border: bridgeMint, text: bridgeInk,
                         fontSize: 12, weight: .bold)
        sendButton.layer?.cornerRadius = 8
        addSubview(sendButton)

        uploadButton.target = self
        uploadButton.action = #selector(uploadTapped)
        styleLinkaButton(uploadButton, title: "UPLOAD FILE (25MB MAX)", background: bridgePanel2, border: bridgeLine, text: bridgeMuted)
        uploadButton.layer?.cornerRadius = 8
        addSubview(uploadButton)
    }

    // MARK: - Public API

    func resetForOpen() {
        errorMessage = nil
        errorLabel.isHidden = true
        selectedDisplayID = nil
        capturing = false
        refreshCaptureButton()
        refreshMonitorButtons()
        emptyLabel.isHidden = !items.isEmpty
        needsLayout = true
    }

    func setDisplays(_ displays: [Screenshot.Display]) {
        self.displays = Array(displays.prefix(2))
        selectedDisplayID = nil
        refreshMonitorButtons()
        needsLayout = true
    }

    func setItems(_ items: [BridgeItem]) {
        self.items = items
        let newLast = items.last?.id
        let shouldScroll = newLast != lastItemID
        lastItemID = newLast
        rebuildCards()
        needsLayout = true
        layoutSubtreeIfNeeded()
        if shouldScroll { scrollToBottom() }
    }

    func setCapturing(_ active: Bool) {
        capturing = active
        refreshCaptureButton()
    }

    func showError(_ message: String?) {
        errorMessage = message
        errorLabel.stringValue = message ?? ""
        errorLabel.isHidden = (message == nil || message?.isEmpty == true)
        needsLayout = true
    }

    // MARK: - Actions

    @objc private func backTapped() { onBack?() }

    @objc private func clearTapped() {
        showError(nil)
        onClear?()
    }

    @objc private func captureTapped() {
        guard !capturing else { return }
        showError(nil)
        capturing = true
        refreshCaptureButton()
        onCapture?(selectedDisplayID)
    }

    @objc private func sendTapped() {
        let raw = inputField.stringValue
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        showError(nil)
        if let error = onSendText?(text) {
            showError(error)
        } else {
            inputField.stringValue = ""
        }
        window?.makeFirstResponder(inputField)
    }

    // Register the panel so the empty label, scroll view and cards share a target.
    private func dropAllowed(_ sender: NSDraggingInfo) -> Bool {
        let point = convert(sender.draggingLocation, from: nil)
        return sender.draggingSourceOperationMask.contains(.copy)
            && point.y >= headerDivider.frame.maxY && point.y < composerDivider.frame.minY
            && bounds.contains(point)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let allowed = dropAllowed(sender)
        dropOutline.isHidden = !allowed
        return allowed ? .copy : []
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { dropOutline.isHidden = true }
    override func draggingEnded(_ sender: NSDraggingInfo) { dropOutline.isHidden = true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropOutline.isHidden = true
        guard dropAllowed(sender) else { return false }
        return receiveDrop(sender.draggingPasteboard)
    }

    func receiveDrop(_ board: NSPasteboard) -> Bool {
        showError(nil)
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty { return sendFiles(files) }
        if let promises = board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
           !promises.isEmpty {
            // Photos and other providers export their file only after the drop.
            for promise in promises {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
                catch { showError(error.localizedDescription); continue }
                var remaining = max(1, promise.fileNames.count)
                promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: .main) { [weak self] url, error in
                    defer {
                        remaining -= 1
                        if remaining == 0 { try? FileManager.default.removeItem(at: folder) }
                    }
                    if let error { self?.showError(error.localizedDescription); return }
                    guard url.resolvingSymlinksInPath().deletingLastPathComponent().path == folder.resolvingSymlinksInPath().path else { return }
                    _ = self?.sendFiles([url])
                }
            }
            return true
        }
        for (format, type) in [(NSPasteboard.PasteboardType.png, UTType.png), (.tiff, .tiff)] {
            if let data = board.data(forType: format), let send = onDropImage {
                if let error = send(data, type) { showError(error); return false }
                return true
            }
        }
        if let text = board.string(forType: .string), !text.isEmpty, let send = onSendText {
            if let error = send(text) { showError(error); return false }
            return true
        }
        return false
    }

    private func sendFiles(_ urls: [URL]) -> Bool {
        guard let send = onSendFile else { return false }
        var accepted = false
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let error = send(url) { showError(error) } else { accepted = true }
        }
        return accepted
    }

    @objc private func uploadTapped() {
        showError(nil)
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = "Choose a file to send through Linka Bridge (25MB max)"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK else { return }
            _ = self.sendFiles(panel.urls)
        }
    }

    @objc private func monitorTapped(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < displays.count else { return }
        let id = displays[sender.tag].id
        selectedDisplayID = (selectedDisplayID == id) ? nil : id
        refreshMonitorButtons()
    }

    // MARK: - Feed actions

    private func copyText(_ text: String, button: NSButton) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        styleLinkaButton(button, title: "COPIED", background: bridgePanel2, border: bridgePhoneBorder, text: bridgeMint)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak button] in
            // Only restore if this card is still in the feed and still says COPIED.
            guard let button, button.attributedTitle.string == "COPIED",
                  let card = button.superview as? BridgeCardView else { return }
            card.resetActionTitle()
        }
    }

    private func download(_ item: BridgeItem, suggestedName: String) {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            let data = item.content
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try data.write(to: url, options: .atomic)
                } catch {
                    DispatchQueue.main.async {
                        self?.showError("Download failed: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    // MARK: - Subview refresh

    private func refreshCaptureButton() {
        styleLinkaButton(
            captureButton,
            title: capturing ? "CAPTURING" : "CAPTURE",
            background: capturing ? bridgePanel2 : NSColor(calibratedRed: 20.0 / 255.0, green: 62.0 / 255.0, blue: 52.0 / 255.0, alpha: 1),
            border: capturing ? bridgeLine : NSColor(calibratedRed: 20.0 / 255.0, green: 127.0 / 255.0, blue: 100.0 / 255.0, alpha: 1),
            text: capturing ? bridgeMuted : bridgeMint
        )
        captureButton.isEnabled = !capturing
    }

    private func refreshMonitorButtons() {
        monitorButtons.forEach { $0.removeFromSuperview() }
        monitorButtons.removeAll()
        guard displays.count > 1 else { return }
        for (index, display) in displays.enumerated() {
            let button = NSButton()
            button.title = display.label
            button.tag = index
            button.target = self
            button.action = #selector(monitorTapped(_:))
            let active = selectedDisplayID == display.id
            styleLinkaButton(
                button, title: display.label,
                background: active ? NSColor(calibratedRed: 20.0 / 255.0, green: 62.0 / 255.0, blue: 52.0 / 255.0, alpha: 1) : bridgePanel2,
                border: active ? NSColor(calibratedRed: 20.0 / 255.0, green: 127.0 / 255.0, blue: 100.0 / 255.0, alpha: 1) : bridgeLine,
                text: active ? bridgeMint : bridgeMuted
            )
            addSubview(button)
            monitorButtons.append(button)
        }
        needsLayout = true
    }

    private func rebuildCards() {
        cards.forEach { $0.removeFromSuperview() }
        cards.removeAll()
        for item in items {
            let card = BridgeCardView(item: item)
            card.onCopy = { [weak self] text, button in self?.copyText(text, button: button) }
            card.onDownload = { [weak self] item, name in self?.download(item, suggestedName: name) }
            docView.addSubview(card)
            cards.append(card)
        }
        emptyLabel.isHidden = !items.isEmpty
    }

    private func scrollToBottom() {
        layoutSubtreeIfNeeded()
        let clip = scrollView.contentView
        let maxY = max(0, docView.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: maxY))
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: - Layout (fixed 560x720 window; manual frames keep the feed exact)

    override func layout() {
        super.layout()
        let W = bounds.width
        let H = bounds.height
        guard W > 20, H > 150 else { return }

        let margin: CGFloat = 16
        let headerH: CGFloat = 36
        backButton.frame = NSRect(x: margin, y: 16, width: 62, height: headerH)
        titleLabel.frame = NSRect(x: backButton.frame.maxX + 12, y: 20, width: 110, height: 28)
        clearButton.frame = NSRect(x: W - margin - 62, y: 16, width: 62, height: headerH)
        captureButton.frame = NSRect(x: clearButton.frame.minX - 8 - 84, y: 16, width: 84, height: headerH)

        // Monitor 1/2 buttons sit between the title and Capture when the Mac
        // has more than one display (old Bridge only offered two).
        if monitorButtons.count == 2 {
            let mw: CGFloat = 78
            let gap: CGFloat = 6
            let right = captureButton.frame.minX - 10
            monitorButtons[1].frame = NSRect(x: right - mw, y: 19, width: mw, height: 30)
            monitorButtons[0].frame = NSRect(x: right - mw * 2 - gap, y: 19, width: mw, height: 30)
        }
        headerDivider.frame = NSRect(x: 0, y: 64, width: W, height: 1)

        let composerUploadH: CGFloat = 38
        let composerRowH: CGFloat = 44
        let uploadY = H - 14 - composerUploadH
        let rowY = uploadY - 8 - composerRowH
        composerDivider.frame = NSRect(x: 0, y: rowY - 10, width: W, height: 1)

        var feedTop: CGFloat = 74
        if let message = errorMessage, !message.isEmpty {
            let textH = bridgeTextHeight(message, width: W - margin * 2, font: errorLabel.font ?? .systemFont(ofSize: 12.5), lineSpacing: 1)
            errorLabel.frame = NSRect(x: margin, y: 72, width: W - margin * 2, height: textH + 1)
            feedTop = errorLabel.frame.maxY + 8
        }
        let feedBottom = rowY - 20
        let feedFrame = NSRect(x: margin, y: feedTop, width: W - margin * 2, height: max(0, feedBottom - feedTop))
        scrollView.frame = feedFrame
        dropOutline.frame = feedFrame.insetBy(dx: -5, dy: -5)
        layoutFeed(in: feedFrame)
        emptyLabel.isHidden = !items.isEmpty
        if !emptyLabel.isHidden {
            let emptyW = min(300, feedFrame.width - 32)
            let emptyH = bridgeTextHeight(emptyLabel.stringValue, width: emptyW, font: emptyLabel.font ?? .systemFont(ofSize: 13), lineSpacing: 2)
            emptyLabel.frame = NSRect(x: feedFrame.midX - emptyW / 2, y: feedFrame.midY - emptyH / 2,
                                      width: emptyW, height: emptyH + 2)
        }

        let sendW: CGFloat = 74
        let inputW = W - margin * 2 - 8 - sendW
        inputBox.frame = NSRect(x: margin, y: rowY, width: inputW, height: composerRowH)
        inputField.frame = NSRect(x: 10, y: (composerRowH - 22) / 2, width: inputW - 20, height: 22)
        sendButton.frame = NSRect(x: inputBox.frame.maxX + 8, y: rowY, width: sendW, height: composerRowH)
        uploadButton.frame = NSRect(x: margin, y: uploadY, width: W - margin * 2, height: composerUploadH)
    }

    private func layoutFeed(in feedFrame: NSRect) {
        let docW = max(120, scrollView.contentSize.width)
        let cardW = min(docW - 8, 720)
        let cardX = floor((docW - cardW) / 2)
        var y: CGFloat = 6
        var first = true
        for card in cards {
            let h = card.layoutCard(width: cardW)
            if !first { y += 8 } else { first = false }
            card.frame = NSRect(x: cardX, y: y, width: cardW, height: h)
            y += h
        }
        let docH = max(y + 6, feedFrame.height)
        docView.frame = NSRect(x: 0, y: 0, width: docW, height: docH)
    }
}

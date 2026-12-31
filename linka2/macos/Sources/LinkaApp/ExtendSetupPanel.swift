import AppKit
import LinkaHost

/// Compact body view for the guided Extend setup on the Mac. It only presents
/// state and collects explicit actions; HostSession owns the temporary display.
final class ExtendSetupPanel: NSView {
    var onPrimary: (() -> Void)?
    var onSecondary: (() -> Void)?

    private let setupTitle = NSColor(calibratedRed: 236 / 255, green: 244 / 255, blue: 250 / 255, alpha: 1)
    private let setupBody = NSColor(calibratedRed: 202 / 255, green: 217 / 255, blue: 230 / 255, alpha: 1)
    private let setupMuted = NSColor(calibratedRed: 160 / 255, green: 184 / 255, blue: 202 / 255, alpha: 1)
    private let setupGreen = NSColor(calibratedRed: 0.0, green: 0.82, blue: 0.42, alpha: 1)
    private let setupInk = NSColor(calibratedRed: 14 / 255, green: 28 / 255, blue: 40 / 255, alpha: 1)
    private let setupButtonFill = NSColor(calibratedRed: 23 / 255, green: 42 / 255, blue: 61 / 255, alpha: 1)
    private let setupBorder = NSColor(calibratedRed: 38 / 255, green: 60 / 255, blue: 80 / 255, alpha: 1)

    private let spinner = NSProgressIndicator()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    private let primaryButton = NSButton()
    private let secondaryButton = NSButton()
    private let buttonRow = NSStackView()
    private let stack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.widthAnchor.constraint(equalToConstant: 18).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: 18).isActive = true

        for label in [titleLabel, bodyLabel] {
            label.alignment = .center
            label.maximumNumberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            label.isSelectable = false
            label.translatesAutoresizingMaskIntoConstraints = false
            label.widthAnchor.constraint(equalToConstant: 312).isActive = true
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        titleLabel.font = .systemFont(ofSize: 18, weight: .bold)
        titleLabel.textColor = setupTitle
        bodyLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        bodyLabel.textColor = setupBody

        for button in [primaryButton, secondaryButton] {
            button.target = self
            button.isBordered = false
            button.translatesAutoresizingMaskIntoConstraints = false
            button.heightAnchor.constraint(equalToConstant: 38).isActive = true
        }
        primaryButton.action = #selector(primaryTapped)
        secondaryButton.action = #selector(secondaryTapped)
        buttonRow.orientation = .horizontal
        buttonRow.distribution = .fillEqually
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        buttonRow.widthAnchor.constraint(equalToConstant: 312).isActive = true
        buttonRow.addArrangedSubview(primaryButton)
        buttonRow.addArrangedSubview(secondaryButton)

        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in [spinner, titleLabel, bodyLabel, buttonRow] as [NSView] {
            stack.addArrangedSubview(view)
        }
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 312),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func primaryTapped() { onPrimary?() }
    @objc private func secondaryTapped() { onSecondary?() }

    private func setButtons(primary: String?, secondary: String?) {
        guard let primary, let secondary else {
            buttonRow.isHidden = true
            return
        }
        styleLinkaButton(primaryButton, title: primary, background: setupGreen, border: setupGreen,
                         text: setupInk, fontSize: 13, weight: .semibold, kern: 0)
        styleLinkaButton(secondaryButton, title: secondary, background: setupButtonFill, border: setupBorder,
                         text: setupMuted, fontSize: 13, weight: .semibold, kern: 0)
        primaryButton.layer?.cornerRadius = 9
        secondaryButton.layer?.cornerRadius = 9
        buttonRow.isHidden = false
    }

    private func setSpinner(_ spinning: Bool) {
        spinner.isHidden = !spinning
        if spinning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    func update(_ state: ExtendSetupState) {
        switch state {
        case .idle:
            setSpinner(false)
            isHidden = true
            return
        case .needed:
            setSpinner(false)
            titleLabel.stringValue = "Extender needs setup"
            bodyLabel.stringValue = "Linka can add a temporary display so you can arrange it in Displays. Your main display may change briefly."
            setButtons(primary: "Set up Extender", secondary: "Use Trackpad")
        case .preparing:
            setSpinner(true)
            titleLabel.stringValue = "Preparing…"
            bodyLabel.stringValue = "Adding a temporary Linka display."
            setButtons(primary: nil, secondary: nil)
        case .waiting(let offer):
            setSpinner(true)
            titleLabel.stringValue = "Finish in Displays"
            bodyLabel.stringValue = "Restore \(offer.mainLabel) and arrange Linka separately. Drag Linka slightly if it doesn't continue."
            setButtons(primary: "Open Displays", secondary: "Cancel")
        case .finishing:
            setSpinner(true)
            titleLabel.stringValue = "Starting Extender…"
            bodyLabel.stringValue = "Layout saved."
            setButtons(primary: nil, secondary: nil)
        case .failed(_, let message):
            setSpinner(false)
            titleLabel.stringValue = "Setup didn't finish"
            bodyLabel.stringValue = message
            setButtons(primary: "Try Again", secondary: "Use Trackpad")
        }
        isHidden = false
        needsLayout = true
    }
}

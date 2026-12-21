import AppKit

/// What the stage shows before any phone is connected: one card per way to connect, each with
/// its live status and the button that starts it.
@MainActor
final class WelcomeView: NSView {
    enum Readiness: Equatable {
        case ready(String)
        case waiting(String)
        case problem(String)
    }

    final class Card: NSView {
        private let icon = NSImageView()
        private let title = NSTextField(labelWithString: "")
        private let body = NSTextField(wrappingLabelWithString: "")
        private let dot = NSView()
        private let state = NSTextField(wrappingLabelWithString: "")
        private(set) var buttons: [NSButton] = []
        override var isFlipped: Bool { true }

        init(symbol: String, title: String, body: String) {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.cornerRadius = 14
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = NSColor(white: 1, alpha: 0.06).cgColor
            layer?.borderColor = NSColor(white: 1, alpha: 0.10).cgColor
            layer?.borderWidth = 1

            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 26, weight: .regular))
            icon.contentTintColor = .controlAccentColor
            self.title.stringValue = title
            self.title.font = .systemFont(ofSize: 15, weight: .semibold)
            self.body.stringValue = body
            self.body.font = .systemFont(ofSize: 12.5)
            self.body.textColor = .secondaryLabelColor
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 4
            state.font = .systemFont(ofSize: 12, weight: .medium)
            [icon, self.title, self.body, dot, state].forEach(addSubview)
            setAccessibilityElement(true)
            setAccessibilityRole(.group)
            setAccessibilityLabel(title)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        @discardableResult
        func addButton(_ title: String, primary: Bool, action: @escaping () -> Void) -> NSButton {
            let button = ClosureButton(title: title, action: action)
            button.bezelStyle = .push
            button.controlSize = .large
            if primary { button.bezelColor = .controlAccentColor }
            buttons.append(button)
            addSubview(button)
            needsLayout = true
            return button
        }

        var readiness: Readiness? {
            didSet {
                guard let readiness else { dot.isHidden = true; state.isHidden = true; return }
                dot.isHidden = false; state.isHidden = false
                let (text, color): (String, NSColor) = switch readiness {
                case .ready(let t): (t, .systemGreen)
                case .waiting(let t): (t, .systemOrange)
                case .problem(let t): (t, .systemRed)
                }
                state.stringValue = text
                state.textColor = color
                dot.layer?.backgroundColor = color.cgColor
                needsLayout = true
            }
        }

        /// Height this card needs at `width`.
        func height(for width: CGFloat) -> CGFloat {
            layout(width: width, apply: false)
        }

        override func layout() {
            super.layout()
            _ = layout(width: bounds.width, apply: true)
        }

        @discardableResult
        private func layout(width: CGFloat, apply: Bool) -> CGFloat {
            let inner = width - 40
            var y: CGFloat = 20
            if apply { icon.frame = CGRect(x: 20, y: y, width: 32, height: 32) }
            y += 42
            let titleHeight = title.sizeThatFits(NSSize(width: inner, height: 100)).height
            if apply { title.frame = CGRect(x: 20, y: y, width: inner, height: titleHeight) }
            y += titleHeight + 6
            let bodyHeight = body.sizeThatFits(NSSize(width: inner, height: 1000)).height
            if apply { body.frame = CGRect(x: 20, y: y, width: inner, height: bodyHeight) }
            y += bodyHeight + 14
            if readiness != nil {
                let stateHeight = state.sizeThatFits(NSSize(width: inner - 16, height: 200)).height
                if apply {
                    dot.frame = CGRect(x: 20, y: y + 5, width: 8, height: 8)
                    state.frame = CGRect(x: 36, y: y, width: inner - 16, height: stateHeight)
                }
                y += stateHeight + 14
            }
            for button in buttons where !button.isHidden {
                if apply { button.frame = CGRect(x: 16, y: y, width: width - 32, height: 32) }
                y += 38
            }
            return y + 12
        }
    }

    let iPhone = Card(symbol: "iphone.radiowaves.left.and.right", title: "iPhone or iPad over Wi-Fi", body: """
        On the iPhone, open Control Center, tap Screen Mirroring and choose “MirrorDesk”. Nothing to install. \
        Several iPhones can mirror at once.
        """)
    let android = Card(symbol: "qrcode.viewfinder", title: "Android over Wi-Fi", body: """
        Android 11 or later, same Wi-Fi as this Mac. Pair once by scanning a QR code from Developer options → \
        Wireless debugging; afterwards it reconnects by itself.
        """)
    let cable = Card(symbol: "cable.connector", title: "With a USB cable", body: """
        iPhone: plug in, unlock and tap Trust.
        Android: turn on USB debugging in Developer options, plug in and tap Allow.
        """)

    private let heading = NSTextField(labelWithString: "Add your phones")
    private let subheading = NSTextField(labelWithString: "Mirror as many as you like, side by side. Each one appears here as soon as it connects.")
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        heading.font = .systemFont(ofSize: 26, weight: .bold)
        heading.alignment = .center
        subheading.font = .systemFont(ofSize: 13)
        subheading.textColor = .secondaryLabelColor
        subheading.alignment = .center
        subheading.lineBreakMode = .byWordWrapping
        subheading.maximumNumberOfLines = 2
        [heading, subheading, iPhone, android, cable].forEach(addSubview)
        cable.readiness = .ready("Plug in any time")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        let cards = [iPhone, android, cable]
        let gap: CGFloat = 16
        let sideBySide = bounds.width >= 3 * 230 + 2 * gap + 48
        let cardWidth = sideBySide ? min(300, (bounds.width - 48 - 2 * gap) / 3) : min(440, bounds.width - 48)
        let heights = cards.map { $0.height(for: cardWidth) }
        let cardsHeight = sideBySide ? heights.max()! : heights.reduce(0, +) + gap * 2
        let subHeight = subheading.sizeThatFits(NSSize(width: min(560, bounds.width - 48), height: 100)).height
        let total = 34 + 8 + subHeight + 28 + cardsHeight
        var y = max(24, (bounds.height - total) / 2)
        heading.frame = CGRect(x: 0, y: y, width: bounds.width, height: 34)
        y += 42
        subheading.frame = CGRect(x: (bounds.width - min(560, bounds.width - 48)) / 2, y: y,
                                  width: min(560, bounds.width - 48), height: subHeight)
        y += subHeight + 28
        if sideBySide {
            var x = (bounds.width - 3 * cardWidth - 2 * gap) / 2
            for card in cards {
                card.frame = CGRect(x: x, y: y, width: cardWidth, height: cardsHeight)
                x += cardWidth + gap
            }
        } else {
            for (card, height) in zip(cards, heights) {
                card.frame = CGRect(x: (bounds.width - cardWidth) / 2, y: y, width: cardWidth, height: height)
                y += height + gap
            }
        }
    }

    /// Content height at the current width, so a short window can scroll.
    var fittingHeight: CGFloat {
        layout()
        return ([iPhone, android, cable].map(\.frame.maxY).max() ?? 0) + 24
    }
}

/// A button that runs a closure.
final class ClosureButton: NSButton {
    private var handler: () -> Void = {}

    convenience init(title: String, action: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        handler = action
        target = self
        self.action = #selector(run)
    }

    convenience init(symbol: String, help: String, action: @escaping () -> Void) {
        self.init(frame: .zero)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)
        toolTip = help
        setAccessibilityLabel(help)
        handler = action
        target = self
        self.action = #selector(run)
    }

    @objc private func run() { handler() }
}

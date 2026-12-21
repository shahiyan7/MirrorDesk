import AppKit

/// The stage before any phone connects: what this window is for, and the one action to take.
/// A status line appears only when something actually needs attention.
@MainActor
final class EmptyStageView: NSView {
    var onConnect: () -> Void = {}
    private let status = StatusRow()
    private let stack: NSStackView

    override init(frame: NSRect) {
        let icon = NSImageView(image: NSImage(systemSymbolName: "rectangle.portrait.on.rectangle.portrait", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 56, weight: .ultraLight).applying(.preferringHierarchical()))!)
        icon.contentTintColor = .secondaryLabelColor
        let title = NSTextField(labelWithString: "No Phones Connected")
        title.font = .systemFont(ofSize: NSFont.preferredFont(forTextStyle: .title2).pointSize, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString:
            "Mirror iPhones and Android phones side by side, then share this window in your meeting.")
        detail.font = .preferredFont(forTextStyle: .body)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .center
        detail.preferredMaxLayoutWidth = 360
        let button = ClosureButton(title: "Connect a Phone…") {}
        button.controlSize = .large
        button.bezelStyle = .push
        button.keyEquivalent = "\r"
        stack = NSStackView(views: [icon, title, detail, button, status])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.setCustomSpacing(16, after: icon)
        stack.setCustomSpacing(20, after: detail)
        stack.setCustomSpacing(16, after: button)
        super.init(frame: frame)
        button.handler = { [weak self] in self?.onConnect() }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -16),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            detail.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
        ])
        status.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows only what needs attention; "everything is fine" is not news.
    func update(_ connection: ConnectionStatus) {
        if connection.iPhone.level != .ready {
            status.set(connection.iPhone.level, "iPhone over Wi-Fi: \(connection.iPhone.text)")
            status.isHidden = false
        } else if connection.android.level == .problem {
            status.set(.problem, "Android: \(connection.android.text)")
            status.isHidden = false
        } else {
            status.isHidden = true
        }
    }
}

/// A button that runs a closure.
final class ClosureButton: NSButton {
    var handler: () -> Void = {}

    convenience init(title: String, action: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        handler = action
        target = self
        self.action = #selector(run)
    }

    @objc private func run() { handler() }
}

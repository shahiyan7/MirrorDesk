import AppKit
import MirrorCore

/// The surface you share in a meeting: every phone side by side.
final class StageView: NSView {
    private let hint = NSTextField(wrappingLabelWithString: "")
    /// Shown when no phone is connected at all. Only the main stage has one.
    var empty: EmptyStageView? {
        didSet { oldValue?.removeFromSuperview(); if let empty { addSubview(empty) }; updateEmptyState() }
    }
    var showsEmpty = false { didSet { updateEmptyState() } }
    private(set) var devices: [Device] = []
    private var animateNextLayout = false

    var presenting = false { didSet { devices.forEach { $0.tile.showsFooter = !presenting }; needsLayout = true } }
    var hintText = "" { didSet { hint.stringValue = hintText; needsLayout = true } }
    /// The backdrop behind the phones: a fixed neutral, whatever the system appearance.
    var backdrop: NSColor = StageView.graphite { didSet { layer?.backgroundColor = backdrop.cgColor } }
    static let graphite = NSColor(srgbRed: 0.078, green: 0.078, blue: 0.086, alpha: 1)

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = backdrop.cgColor
        // Phone screens are the content: the stage stays dark even when the Mac is in light mode.
        appearance = NSAppearance(named: .darkAqua)
        hint.alignment = .center
        hint.font = .preferredFont(forTextStyle: .body)
        hint.textColor = .secondaryLabelColor
        hint.isSelectable = false
        addSubview(hint)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ newDevices: [Device]) {
        for old in devices where !newDevices.contains(old) && old.tile.superview === self { old.tile.removeFromSuperview() }
        if devices.map(ObjectIdentifier.init) != newDevices.map(ObjectIdentifier.init) { animateNextLayout = !devices.isEmpty }
        devices = newDevices
        for device in newDevices {
            device.tile.showsFooter = !presenting
            device.onLayoutChange = { [weak self] in self?.needsLayout = true }
            if device.tile.superview !== self {
                addSubview(device.tile)
                device.didMoveWindow()
            }
        }
        updateEmptyState()
    }

    private func updateEmptyState() {
        empty?.isHidden = !(devices.isEmpty && showsEmpty)
        hint.isHidden = !devices.isEmpty || (showsEmpty && empty != nil)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let margin: CGFloat = presenting ? 20 : 24
        let footer = presenting ? 0 : TileView.footerHeight
        let frames = StageLayout.frames(sizes: devices.map(\.videoSize), in: bounds.insetBy(dx: margin, dy: margin),
                                        gap: presenting ? 28 : 36, footer: footer)
        let animate = animateNextLayout && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        animateNextLayout = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animate ? 0.25 : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            for (device, frame) in zip(devices, frames) {
                let target = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height + footer).integral
                let tile = device.tile
                if animate && tile.frame != .zero { tile.animator().frame = target } else { tile.frame = target }
            }
        }
        empty?.frame = bounds
        let width = min(480, max(0, bounds.width - 60))
        let height = hint.sizeThatFits(NSSize(width: width, height: 1000)).height
        hint.frame = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }
}

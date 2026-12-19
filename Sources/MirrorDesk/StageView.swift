import AppKit
import MirrorCore

/// The surface you share in a meeting: every phone side by side.
final class StageView: NSView {
    private let background = CAGradientLayer()
    private let hint = NSTextField(wrappingLabelWithString: "")
    private(set) var devices: [Device] = []

    var presenting = false { didSet { devices.forEach { $0.tile.showsFooter = !presenting }; needsLayout = true } }
    var hintText = "" { didSet { hint.stringValue = hintText; needsLayout = true } }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        background.colors = [NSColor(white: 0.17, alpha: 1).cgColor, NSColor(white: 0.07, alpha: 1).cgColor]
        layer = background
        wantsLayer = true
        hint.alignment = .center
        hint.font = .systemFont(ofSize: 14)
        hint.textColor = .secondaryLabelColor
        hint.isSelectable = false
        addSubview(hint)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ newDevices: [Device]) {
        for old in devices where !newDevices.contains(old) && old.tile.superview === self { old.tile.removeFromSuperview() }
        devices = newDevices
        for device in newDevices {
            device.tile.showsFooter = !presenting
            device.onLayoutChange = { [weak self] in self?.needsLayout = true }
            if device.tile.superview !== self {
                addSubview(device.tile)
                device.didMoveWindow()
            }
        }
        hint.isHidden = !newDevices.isEmpty
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let margin: CGFloat = presenting ? 20 : 24
        let footer = presenting ? 0 : TileView.footerHeight
        let frames = StageLayout.frames(sizes: devices.map(\.videoSize), in: bounds.insetBy(dx: margin, dy: margin),
                                        gap: presenting ? 28 : 36, footer: footer)
        for (device, frame) in zip(devices, frames) {
            device.tile.frame = CGRect(x: frame.minX, y: frame.minY, width: frame.width,
                                       height: frame.height + footer).integral
        }
        let width = min(480, max(0, bounds.width - 60))
        let height = hint.sizeThatFits(NSSize(width: width, height: 1000)).height
        hint.frame = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }
}

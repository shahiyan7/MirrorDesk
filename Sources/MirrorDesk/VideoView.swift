import AppKit
import MirrorCore

/// Hosts the video layer and turns mouse and keyboard input into touches and keys.
final class VideoView: NSView {
    private unowned let device: Device
    let renderer: VideoRenderer
    private var touching = false

    init(device: Device) {
        self.device = device
        renderer = device.renderer
        super.init(frame: .zero)
        // The video layer doesn't clip its own frames, so a parent layer rounds the corners.
        let container = CALayer()
        container.cornerCurve = .continuous
        container.addSublayer(renderer.layer)
        layer = container // layer-hosting: AppKit leaves our layers alone
        wantsLayer = true
        clipsToBounds = true // AppKit derives the layer's masksToBounds from this
        setAccessibilityLabel("\(device.name) screen")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = min(bounds.width, bounds.height) * 0.09
        renderer.layer.frame = layer?.bounds ?? bounds
        CATransaction.commit()
    }

    override var acceptsFirstResponder: Bool { device.canControl }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func point(_ event: NSEvent) -> VideoPoint {
        let p = convert(event.locationInWindow, from: nil)
        let width = Int(device.videoSize.width), height = Int(device.videoSize.height)
        let x = Int(p.x / max(bounds.width, 1) * CGFloat(width))
        let y = Int(p.y / max(bounds.height, 1) * CGFloat(height))
        return VideoPoint(x: min(max(x, 0), width - 1), y: min(max(y, 0), height - 1), width: width, height: height)
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        guard device.canControl else { super.mouseDown(with: event); return }
        window?.makeFirstResponder(self)
        touching = true
        device.send(.touch(.down, point(event)))
        if Settings.showClicks { ripple(at: convert(event.locationInWindow, from: nil)) }
    }

    /// A short expanding ring where the click landed, visible to people watching the share.
    private func ripple(at point: CGPoint) {
        guard let host = layer else { return }
        let size: CGFloat = 44
        let ring = CAShapeLayer()
        ring.frame = CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size)
        ring.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: size, height: size), transform: nil)
        ring.fillColor = NSColor(white: 1, alpha: 0.35).cgColor
        ring.strokeColor = NSColor(white: 0, alpha: 0.35).cgColor // readable on light screens too
        ring.lineWidth = 1.5
        host.addSublayer(ring)
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = reduce ? 1 : 0.5
        scale.toValue = reduce ? 1 : 1.3
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.45
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.opacity = 0
        ring.add(group, forKey: "ripple")
        CATransaction.commit()
    }

    override func mouseDragged(with event: NSEvent) {
        if touching { device.send(.touch(.move, point(event))) }
    }

    override func mouseUp(with event: NSEvent) {
        if touching { device.send(.touch(.up, point(event))) }
        touching = false
    }

    override func rightMouseDown(with event: NSEvent) { device.send(.backOrScreenOn(.down)) }
    override func rightMouseUp(with event: NSEvent) { device.send(.backOrScreenOn(.up)) }

    override func scrollWheel(with event: NSEvent) {
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 0.1 : 1
        let dx = Float(event.scrollingDeltaX * scale), dy = Float(event.scrollingDeltaY * scale)
        guard dx != 0 || dy != 0 else { return }
        device.send(.scroll(point(event), dx: dx, dy: dy))
    }

    // MARK: Keyboard

    private static let keys: [UInt16: AndroidKey] = [
        36: .enter, 76: .enter, 51: .delete, 117: .forwardDelete, 48: .tab, 53: .back,
        123: .left, 124: .right, 125: .down, 126: .up,
    ]
    private var repeats: UInt32 = 0

    override func keyDown(with event: NSEvent) {
        if let key = Self.keys[event.keyCode] {
            repeats = event.isARepeat ? repeats + 1 : 0
            device.send(.key(key, .down, repeatCount: repeats))
        } else if event.modifierFlags.isDisjoint(with: [.command, .control]), let text = event.characters, !text.isEmpty {
            // Android can only inject characters that exist on its virtual keyboard.
            let isASCII = text.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value < 127 }
            device.send(isASCII ? .text(text) : .paste(text))
        }
    }

    override func keyUp(with event: NSEvent) {
        if let key = Self.keys[event.keyCode] { device.send(.key(key, .up, repeatCount: 0)) }
    }

    @objc func copy(_ sender: Any?) { device.send(.copy) }
    @objc func paste(_ sender: Any?) {
        if let text = NSPasteboard.general.string(forType: .string) { device.send(.paste(text)) }
    }
}

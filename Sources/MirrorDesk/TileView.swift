import AppKit
import MirrorCore

/// A phone screen with its name and buttons underneath.
final class TileView: NSView {
    static let footerHeight: CGFloat = 64

    private unowned let device: Device
    let video: VideoView
    /// A thin bezel around the screen; concentric with its corners.
    private let bezel = NSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let statsLabel = NSTextField(labelWithString: "")
    private let retryButton = NSButton(title: "Try Again", target: nil, action: nil)
    private var buttons: [NSButton] = []
    private static let buttonSize: CGFloat = 32, buttonGap: CGFloat = 6
    private var audioButton: NSButton?

    var onPopOut: () -> Void = {}
    var onHide: () -> Void = {}
    var onDisconnect: () -> Void = {}
    var showsFooter = true { didSet { refresh(); needsLayout = true } }

    override var isFlipped: Bool { true }

    init(device: Device) {
        self.device = device
        video = VideoView(device: device)
        super.init(frame: .zero)
        bezel.wantsLayer = true
        bezel.layer?.backgroundColor = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1).cgColor
        bezel.layer?.borderColor = NSColor(white: 1, alpha: 0.10).cgColor
        bezel.layer?.borderWidth = 1
        bezel.layer?.cornerCurve = .continuous
        addSubview(bezel)
        addSubview(video)

        statusLabel.alignment = .center
        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: 13)
        statusLabel.isSelectable = false
        addSubview(statusLabel)
        statsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        statsLabel.textColor = .white
        statsLabel.wantsLayer = true
        statsLabel.drawsBackground = true
        statsLabel.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        statsLabel.isHidden = true
        addSubview(statsLabel)
        retryButton.target = self
        retryButton.action = #selector(retry)
        addSubview(retryButton)

        nameLabel.stringValue = device.name
        nameLabel.alignment = .center
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.textColor = NSColor(white: 1, alpha: 0.7)
        addSubview(nameLabel)

        if device.canControl {
            add("chevron.backward", "Back (right-click or Esc)", #selector(back))
            add("circle", "Home", #selector(home))
            add("square.on.square", "Recent apps", #selector(recents))
        }
        if device.hasAudio { audioButton = add("speaker.slash", "Play phone audio on this Mac", #selector(audio)) }
        add("camera", "Save screenshot to Desktop", #selector(screenshot))
        if device.canControl { add("rotate.right", "Rotate", #selector(rotatePhone)) }
        add("macwindow.on.rectangle", "Open in its own window", #selector(popOut))
        add("eye.slash", "Hide from the stage (bring it back from the Phones menu)", #selector(hide))
        if device.canDisconnect { add("xmark.circle", "Disconnect", #selector(disconnect)) }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @discardableResult
    private func add(_ symbol: String, _ help: String, _ action: Selector) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium)) ?? NSImage()
        let button = NSButton(image: image, target: self, action: action)
        // A highlight appears under the pointer, so these read as buttons, not decoration.
        button.bezelStyle = .accessoryBarAction
        button.showsBorderOnlyWhileMouseInside = true
        button.contentTintColor = .labelColor
        button.toolTip = help
        button.setAccessibilityLabel(help)
        buttons.append(button)
        addSubview(button)
        return button
    }

    func refresh() {
        statusLabel.stringValue = device.status ?? ""
        statusLabel.isHidden = device.status == nil
        refreshStats()
        retryButton.isHidden = !device.canRetry || device.status == nil
        nameLabel.isHidden = !showsFooter
        audioButton?.image = NSImage(systemSymbolName: device.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash",
                                     accessibilityDescription: "Phone audio")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        video.renderer.layer.opacity = device.status == nil ? 1 : 0.35
        needsLayout = true
    }

    func refreshStats() {
        statsLabel.stringValue = " \(device.stats ?? "") "
        statsLabel.isHidden = !Settings.showStats || device.stats == nil || device.status != nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let footer = showsFooter ? Self.footerHeight : 0
        let area = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - footer))
        var screen = area
        bezel.isHidden = !Settings.deviceFrames
        if Settings.deviceFrames {
            // Keep the screen's own shape inside the frame, so the picture isn't letterboxed.
            let padding = max(4, min(area.width, area.height) * 0.028)
            let inner = area.insetBy(dx: padding, dy: padding)
            let size = device.videoSize, scale = min(inner.width / max(size.width, 1), inner.height / max(size.height, 1))
            // Bottom-aligned: phones of different shapes share a baseline, names sit right under them.
            screen = CGRect(x: inner.midX - size.width * scale / 2, y: inner.maxY - size.height * scale,
                            width: size.width * scale, height: size.height * scale).integral
            let outer = screen.insetBy(dx: -padding, dy: -padding)
            bezel.frame = outer
            bezel.layer?.cornerRadius = min(screen.width, screen.height) * 0.09 + padding
        }
        video.frame = screen

        let width = max(0, screen.width - 24)
        let height = statusLabel.sizeThatFits(NSSize(width: width, height: 400)).height
        statusLabel.frame = CGRect(x: 12, y: screen.midY - height / 2, width: width, height: height)
        retryButton.sizeToFit()
        retryButton.setFrameOrigin(NSPoint(x: screen.midX - retryButton.frame.width / 2, y: statusLabel.frame.maxY + 12))

        nameLabel.frame = CGRect(x: 0, y: area.maxY + 8, width: bounds.width, height: 16)
        statsLabel.sizeToFit()
        statsLabel.setFrameOrigin(NSPoint(x: screen.minX + 10, y: screen.minY + 34)) // below the phone's status bar
        // On a narrow tile the last buttons drop out.
        let size = Self.buttonSize, step = size + Self.buttonGap
        let visible = showsFooter ? min(buttons.count, max(0, Int((bounds.width + Self.buttonGap) / step))) : 0
        var x = (bounds.width - CGFloat(visible) * step + Self.buttonGap) / 2
        for (index, button) in buttons.enumerated() {
            button.isHidden = index >= visible
            button.frame = CGRect(x: x, y: area.maxY + 28, width: size, height: size)
            x += step
        }
    }

    private func press(_ key: AndroidKey) {
        device.send(.key(key, .down, repeatCount: 0))
        device.send(.key(key, .up, repeatCount: 0))
    }

    @objc private func back() { press(.back) }
    @objc private func home() { press(.home) }
    @objc private func recents() { press(.recents) }
    @objc private func rotatePhone() { device.send(.rotate) }
    @objc private func audio() { device.toggleAudio() }
    @objc private func popOut() { onPopOut() }
    @objc private func hide() { onHide() }
    @objc private func disconnect() { onDisconnect() }
    @objc private func retry() { device.restart() }

    @objc private func screenshot() {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let safeName = device.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let file = "\(safeName) \(stamp.string(from: Date())).png"
        device.captureScreenshot { data in
            var saved = false
            if let data, let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first {
                saved = (try? data.write(to: desktop.appendingPathComponent(file))) != nil
            }
            let ok = saved
            DispatchQueue.main.async { NSSound(named: ok ? "Glass" : "Basso")?.play() }
        }
    }
}

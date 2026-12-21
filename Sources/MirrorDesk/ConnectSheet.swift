import AppKit
import CoreImage
import MirrorCore

/// Live state of the ways to connect, as the sheet and the empty stage show it.
struct ConnectionStatus: Equatable {
    enum Level { case ready, waiting, problem }
    var iPhone: (level: Level, text: String) = (.waiting, "Starting…")
    var iPhoneNeedsSettings = false
    var android: (level: Level, text: String) = (.ready, "Ready to pair")

    static func == (a: Self, b: Self) -> Bool {
        a.iPhone == b.iPhone && a.iPhoneNeedsSettings == b.iPhoneNeedsSettings && a.android == b.android
    }
}

/// "Connect a Phone": one sheet, one tab per way to connect. Opening the Android tab starts
/// QR pairing; leaving it stops.
@MainActor
final class ConnectSheet: NSObject {
    enum Tab: Int { case iPhone, android, cable }

    private let wireless: WirelessADB
    let window: NSWindow
    private let tabs = NSSegmentedControl(labels: ["iPhone", "Android", "USB Cable"], trackingMode: .selectOne, target: nil, action: nil)
    private let pages: [NSView]
    private let iPhoneStatus = StatusRow()
    private let settingsButton: NSButton
    private let androidStatus = StatusRow()
    private let qr = NSImageView()
    private var pairingActive = false
    var onUseCode: () -> Void = {}

    init(wireless: WirelessADB) {
        self.wireless = wireless
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
        // The QR code is a pairing password: keep it out of screen recordings and shares where
        // macOS honors this.
        window.sharingType = .none
        settingsButton = NSButton(title: "Open Local Network Settings…", target: nil, action: nil)

        let iPhone = Self.page(symbol: "iphone.radiowaves.left.and.right", title: "Mirror an iPhone over Wi-Fi", steps: [
            "Put the iPhone on the same Wi-Fi network as this Mac.",
            "Open Control Center and tap Screen Mirroring.",
            "Choose “MirrorDesk”. Nothing needs to be installed.",
        ], extra: [iPhoneStatus, settingsButton])

        qr.imageScaling = .scaleProportionallyUpOrDown
        qr.wantsLayer = true
        qr.layer?.cornerRadius = 10
        qr.layer?.cornerCurve = .continuous
        qr.layer?.masksToBounds = true
        qr.setAccessibilityLabel("Pairing QR code")
        let code = NSButton(title: "Use a Pairing Code Instead…", target: nil, action: nil)
        code.isBordered = false
        code.contentTintColor = .linkColor
        let android = Self.page(symbol: nil, title: "Pair an Android Phone over Wi-Fi", steps: [
            "Android 11 or later, on the same Wi-Fi as this Mac.",
            "Developer options → tap the words “Wireless debugging” to open it, and turn it on.",
            "Tap “Pair device with QR code” there, and scan this code.",
        ], extra: [qr, androidStatus, code],
        footnote: "Scan from Wireless debugging, not the camera or Quick Settings scanner: those try to join it as a Wi-Fi network. Needed once per phone.")

        let cable = Self.page(symbol: "cable.connector", title: "Connect with a USB Cable", steps: [
            "iPhone or iPad: plug it in, unlock it and tap Trust.",
            "Android: turn on USB debugging in Developer options, plug it in and tap Allow.",
            "Use a cable that carries data, not a charge-only one.",
        ], extra: [])
        pages = [iPhone, android, cable]
        super.init()

        settingsButton.target = self
        settingsButton.action = #selector(openSettings)
        code.target = self
        code.action = #selector(useCode)
        tabs.target = self
        tabs.action = #selector(tabChanged)
        build()
    }

    private func build() {
        let content = NSView()
        window.contentView = content
        tabs.segmentStyle = .automatic
        tabs.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(tabs)

        let done = NSButton(title: "Done", target: self, action: #selector(close))
        done.keyEquivalent = "\r"
        done.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(done)
        let escape = NSButton(title: "", target: self, action: #selector(close)) // Esc closes, like Done
        escape.keyEquivalent = "\u{1b}"
        escape.isHidden = true
        content.addSubview(escape)

        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            tabs.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            done.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            done.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])
        for page in pages {
            page.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(page)
            NSLayoutConstraint.activate([
                page.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 28),
                page.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 40),
                page.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -40),
            ])
        }
        qr.widthAnchor.constraint(equalToConstant: 188).isActive = true
        qr.heightAnchor.constraint(equalToConstant: 188).isActive = true
    }

    /// A centered column: optional symbol, title, numbered steps, then `extra` views.
    private static func page(symbol: String?, title: String, steps: [String], extra: [NSView], footnote: String? = nil) -> NSView {
        var views: [NSView] = []
        if let symbol {
            let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!
                .withSymbolConfiguration(.init(pointSize: 40, weight: .light).applying(.init(hierarchicalColor: .controlAccentColor)))!)
            views.append(icon)
        }
        let heading = NSTextField(labelWithString: title)
        heading.font = .preferredFont(forTextStyle: .title3)
        heading.font = NSFont.systemFont(ofSize: heading.font!.pointSize, weight: .semibold)
        views.append(heading)

        let list = NSTextField(wrappingLabelWithString: "")
        let paragraph = NSMutableParagraphStyle()
        paragraph.headIndent = 18
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: 18)]
        paragraph.paragraphSpacing = 6
        let text = steps.enumerated().map { "\($0.offset + 1).\t\($0.element)" }.joined(separator: "\n")
        list.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: NSFont.preferredFont(forTextStyle: .body), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph,
        ])
        list.preferredMaxLayoutWidth = 400
        views.append(list)
        views += extra
        if let footnote {
            let note = NSTextField(wrappingLabelWithString: footnote)
            note.font = .preferredFont(forTextStyle: .footnote)
            note.textColor = .tertiaryLabelColor
            note.alignment = .center
            views.append(note)
        }

        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        if let list = views.first(where: { $0 === list }) {
            stack.setCustomSpacing(20, after: list)
            list.widthAnchor.constraint(lessThanOrEqualToConstant: 400).isActive = true
        }
        if symbol != nil { stack.setCustomSpacing(10, after: views[0]) }
        return stack
    }

    func present(on parent: NSWindow, tab: Tab) {
        select(tab)
        parent.beginSheet(window)
    }

    func select(_ tab: Tab) {
        tabs.selectedSegment = tab.rawValue
        tabChanged()
    }

    func update(_ status: ConnectionStatus) {
        iPhoneStatus.set(status.iPhone.level, status.iPhone.text)
        settingsButton.isHidden = !status.iPhoneNeedsSettings
        if !pairingActive { androidStatus.set(status.android.level, status.android.text) }
    }

    @objc private func tabChanged() {
        for (index, page) in pages.enumerated() { page.isHidden = index != tabs.selectedSegment }
        if tabs.selectedSegment == Tab.android.rawValue { startPairing() } else { stopPairing() }
    }

    private func startPairing() {
        let code = WirelessADB.PairingCode.random()
        qr.image = Self.qrImage(code.qrText)
        pairingActive = true
        androidStatus.set(.waiting, "Waiting for the phone to scan the code…", busy: true)
        wireless.pair(code) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, self.pairingActive else { return }
                switch result {
                case .success:
                    self.androidStatus.set(.ready, "Connected. It will reconnect by itself from now on.")
                case .failure(let error):
                    self.androidStatus.set(.problem, "Pairing failed: \(error.localizedDescription)")
                }
                // A fresh code, ready for the next phone or another try.
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    guard let self, self.pairingActive else { return }
                    self.startPairing()
                }
            }
        }
    }

    private func stopPairing() {
        guard pairingActive else { return }
        pairingActive = false
        wireless.cancelPairing()
    }

    @objc private func close() {
        stopPairing()
        window.sheetParent?.endSheet(window)
    }

    @objc private func useCode() { close(); onUseCode() }

    @objc private func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
    }

    static func qrImage(_ text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        // Whole-pixel scaling keeps the modules sharp; a white quiet zone surrounds them.
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)) else { return nil }
        let padded = output.transformed(by: CGAffineTransform(translationX: 30, y: 30))
            .composited(over: CIImage(color: .white).cropped(to: output.extent.insetBy(dx: -30, dy: -30).offsetBy(dx: 30, dy: 30)))
        let rep = NSCIImageRep(ciImage: padded)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

/// A status symbol and text, coloured only by meaning, never colour alone.
final class StatusRow: NSStackView {
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .firstBaseline
        spacing = 6
        spinner.style = .spinning
        spinner.controlSize = .small
        label.font = .preferredFont(forTextStyle: .callout)
        label.preferredMaxLayoutWidth = 380
        addArrangedSubview(icon)
        addArrangedSubview(spinner)
        addArrangedSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func set(_ level: ConnectionStatus.Level, _ text: String, busy: Bool = false) {
        let (symbol, color): (String, NSColor) = switch level {
        case .ready: ("checkmark.circle.fill", .systemGreen)
        case .waiting: ("clock.fill", .systemOrange)
        case .problem: ("exclamationmark.triangle.fill", .systemRed)
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = color
        icon.isHidden = busy
        spinner.isHidden = !busy
        busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        label.stringValue = text
        label.textColor = level == .problem ? .labelColor : .secondaryLabelColor
        setAccessibilityLabel(text)
    }
}

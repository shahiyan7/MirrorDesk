import AppKit
import CoreImage
import MirrorCore

/// Shows a QR code; scanning it from the phone's Wireless debugging screen pairs and connects
/// the phone. Needed once per phone: afterwards it reconnects by itself on the same Wi-Fi.
@MainActor
final class PairingWindow: NSObject, NSWindowDelegate {
    private let wireless: WirelessADB
    private let window: NSPanel
    private let image = NSImageView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    var onUseCode: () -> Void = {}
    var onClose: () -> Void = {}

    init(wireless: WirelessADB) {
        self.wireless = wireless
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 520),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Pair Android over Wi-Fi"
        window.isReleasedWhenClosed = false
        window.delegate = self
        build()
    }

    private func build() {
        let content = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView = content
        let width = content.bounds.width

        let steps = NSTextField(wrappingLabelWithString: """
            1. Put the phone on the same Wi-Fi as this Mac.
            2. On the phone: Settings → Developer options → Wireless debugging → turn it on.
            3. Tap “Pair device with QR code” and scan this code.
            """)
        steps.font = .systemFont(ofSize: 13)
        steps.frame = NSRect(x: 24, y: 400, width: width - 48, height: 96)
        content.addSubview(steps)

        image.frame = NSRect(x: (width - 240) / 2, y: 150, width: 240, height: 240)
        image.imageScaling = .scaleProportionallyUpOrDown
        image.wantsLayer = true
        image.layer?.backgroundColor = NSColor.white.cgColor
        image.layer?.cornerRadius = 8
        content.addSubview(image)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.frame = NSRect(x: 24, y: 112, width: 16, height: 16)
        content.addSubview(spinner)
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.frame = NSRect(x: 48, y: 84, width: width - 72, height: 46)
        content.addSubview(status)

        let code = NSButton(title: "Use a Pairing Code Instead…", target: self, action: #selector(useCode))
        code.bezelStyle = .rounded
        code.frame = NSRect(x: 20, y: 20, width: 220, height: 32)
        content.addSubview(code)
        let done = NSButton(title: "Done", target: self, action: #selector(close))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        done.frame = NSRect(x: width - 110, y: 20, width: 90, height: 32)
        content.addSubview(done)
    }

    func show() {
        newCode()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func newCode() {
        let code = WirelessADB.PairingCode.random()
        image.image = Self.qrImage(code.qrText)
        setStatus("Waiting for the phone to scan the code…", busy: true)
        wireless.pair(code) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, self.window.isVisible else { return }
                switch result {
                case .success:
                    self.setStatus("Connected. From now on this phone connects by itself whenever Wireless debugging is on. Scan again to add another phone.", busy: false)
                case .failure(let error):
                    self.setStatus("Pairing failed: \(error.localizedDescription)\nA new code is shown; scan it again.", busy: false)
                }
                // Ready for the next phone (or another try) right away.
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    guard let self, self.window.isVisible else { return }
                    self.newCode()
                }
            }
        }
    }

    private func setStatus(_ text: String, busy: Bool) {
        status.stringValue = text
        busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        spinner.isHidden = !busy
    }

    @objc private func useCode() { close(); onUseCode() }
    @objc private func close() { window.close() }

    func windowWillClose(_ notification: Notification) {
        wireless.cancelPairing()
        onClose()
    }

    static func qrImage(_ text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        // Scale up with whole pixels so the code stays sharp, with a quiet zone around it.
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)) else { return nil }
        let padded = output.transformed(by: CGAffineTransform(translationX: 40, y: 40))
            .composited(over: CIImage(color: .white).cropped(to: output.extent.insetBy(dx: -40, dy: -40).offsetBy(dx: 40, dy: 40)))
        let rep = NSCIImageRep(ciImage: padded)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

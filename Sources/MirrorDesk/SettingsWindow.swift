import AppKit

/// MirrorDesk → Settings… (⌘,). Toolbar panes; every change applies at once.
@MainActor
final class SettingsWindow: NSObject {
    enum Change { case appearance, androidVideo, presentation }
    private let controller = NSTabViewController()
    private var window: NSWindow?
    private let onChange: (Change) -> Void

    init(onChange: @escaping (Change) -> Void) {
        self.onChange = onChange
        super.init()
        controller.tabStyle = .toolbar
        controller.transitionOptions = []
        add("General", symbol: "gearshape", general())
        add("Android", symbol: "smartphone", android())
    }

    func show() {
        if window == nil {
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
    }

    private func add(_ title: String, symbol: String, _ view: NSView) {
        let pane = NSViewController()
        pane.view = view
        pane.title = title
        pane.preferredContentSize = view.fittingSize // each pane is only as tall as its controls
        let item = NSTabViewItem(viewController: pane)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        controller.addTabViewItem(item)
    }

    // MARK: Panes

    private func general() -> NSView {
        let backdrop = popUp(Backdrop.allCases.map(\.title), selected: Backdrop.allCases.firstIndex(of: Settings.backdrop)!) { [weak self] index in
            Settings.backdrop = Backdrop.allCases[index]; self?.onChange(.appearance)
        }
        let frames = check("Show device frames", Settings.deviceFrames) { [weak self] on in
            Settings.deviceFrames = on; self?.onChange(.appearance)
        }
        let clicks = check("Show a ripple where you click a phone", Settings.showClicks) { on in Settings.showClicks = on }
        let ask = check("Ask before an iPhone starts mirroring", Settings.askBeforeMirroring) { on in Settings.askBeforeMirroring = on }
        let forget = ClosureButton(title: "Forget Allowed iPhones") {}
        forget.bezelStyle = .push
        forget.isEnabled = !Settings.trustedIPhones.isEmpty
        forget.handler = { [unowned forget] in Settings.trustedIPhones = []; forget.isEnabled = false }
        return form([
            ("Stage background:", backdrop, nil),
            ("Phones:", frames, nil),
            ("", clicks, "Helps people in the meeting follow what you tap."),
            ("Security:", ask, "Anyone on the same Wi-Fi can pick MirrorDesk in Screen Mirroring."),
            ("", forget, nil),
        ])
    }

    private func android() -> NSView {
        let quality = popUp(Quality.allCases.map(\.title), selected: Quality.allCases.firstIndex(of: Settings.quality)!) { [weak self] index in
            Settings.quality = Quality.allCases[index]; self?.onChange(.androidVideo)
        }
        let hevc = check("Use HEVC (H.265)", Settings.hevc) { [weak self] on in Settings.hevc = on; self?.onChange(.androidVideo) }
        let touches = check("Show finger touches on the phone", Settings.showTouches) { [weak self] on in
            Settings.showTouches = on; self?.onChange(.androidVideo)
        }
        let clean = check("Clean status bar while presenting", Settings.cleanStatusBar) { [weak self] on in
            Settings.cleanStatusBar = on; self?.onChange(.presentation)
        }
        return form([
            ("Video quality:", quality, "Light is best over Wi-Fi."),
            ("", hevc, "Sharper at the same bandwidth; some older phones don't support it."),
            ("Presenting:", touches, nil),
            ("", clean, "Shows 9:41, a full battery and no notification icons, then restores the phone."),
        ])
    }

    // MARK: Controls

    private func form(_ rows: [(String, NSView, String?)]) -> NSView {
        var gridRows: [[NSView]] = []
        for (label, control, note) in rows {
            let title = NSTextField(labelWithString: label)
            title.alignment = .right
            gridRows.append([title, control])
            if let note {
                let text = NSTextField(wrappingLabelWithString: note)
                text.font = .preferredFont(forTextStyle: .footnote)
                text.textColor = .secondaryLabelColor
                text.preferredMaxLayoutWidth = 300
                gridRows.append([NSGridCell.emptyContentView, text])
            }
        }
        let grid = NSGridView(views: gridRows)
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        for (index, row) in gridRows.enumerated() where row.first === NSGridCell.emptyContentView {
            grid.row(at: index).topPadding = -4
            if index + 1 < gridRows.count { grid.row(at: index + 1).topPadding = 8 }
        }
        grid.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: container.topAnchor, constant: 24),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -24),
            grid.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            container.widthAnchor.constraint(equalToConstant: 520),
        ])
        return container
    }

    private func check(_ title: String, _ on: Bool, _ action: @escaping (Bool) -> Void) -> NSButton {
        let box = ClosureButton(title: title) {}
        box.setButtonType(.switch)
        box.state = on ? .on : .off
        box.handler = { [unowned box] in action(box.state == .on) }
        return box
    }

    private func popUp(_ titles: [String], selected: Int, _ action: @escaping (Int) -> Void) -> NSPopUpButton {
        let popUp = ClosurePopUp(titles: titles, action: action)
        popUp.selectItem(at: selected)
        return popUp
    }
}

private final class ClosurePopUp: NSPopUpButton {
    private var handler: (Int) -> Void = { _ in }
    convenience init(titles: [String], action: @escaping (Int) -> Void) {
        self.init(frame: .zero, pullsDown: false)
        addItems(withTitles: titles)
        handler = action
        target = self
        self.action = #selector(run)
    }
    @objc private func run() { handler(indexOfSelectedItem) }
}

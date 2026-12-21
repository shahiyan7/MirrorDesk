import AppKit
import AVFoundation
import CryptoKit
import MirrorCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSToolbarDelegate {
    private let adb = ADBClient()
    private let iPhones = IPhoneDiscovery()
    private let stage = StageView(frame: NSRect(x: 0, y: 0, width: 1100, height: 760))
    private var window: NSWindow!
    private var popOuts: [NSWindow: Device] = [:]
    private var devices: [Device] = []
    private var serverFile = Data()
    private var adbProblem: String?
    private var activity: NSObjectProtocol?
    private let devicesMenu = NSMenu(title: "Devices")
    private lazy var wireless = WirelessADB(adb: adb)
    private var pairingWindow: PairingWindow?
    private var airPlay: AirPlayReceiver?
    private let welcome = WelcomeView()
    private var localNetworkButton: NSButton?
    private var airPlayVisible: Bool?
    private let phonesMenu = NSMenu(title: "Phones")
    private var presentItem: NSToolbarItem?
    private var pinItem: NSToolbarItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        buildMenu()
        window = NSWindow(contentRect: stage.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "MirrorDesk"
        window.contentView = stage
        stage.welcome = welcome
        buildWelcome()
        let toolbar = NSToolbar(identifier: "Stage")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.contentMinSize = NSSize(width: 320, height: 360)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("Stage")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        updateStage()

        if let url = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil), let data = try? Data(contentsOf: url) {
            serverFile = data
            trackAndroid()
            wireless.start()
        } else {
            adbProblem = "The Android helper is missing. Build the app with scripts/build-app.sh."
            updateStage()
        }

        startAirPlay()
        if ProcessInfo.processInfo.environment["MIRRORDESK_SNAPSHOT"] != nil { Snapshot.run(stage: stage, window: window, app: self) }
        iPhones.onChange = { [weak self] in self?.iPhonesChanged($0) }
        AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
            DispatchQueue.main.async { self?.iPhones.start() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { devices.forEach { $0.stop() } }

    // MARK: - Devices

    private func trackAndroid() {
        let adb = adb
        let thread = Thread { [weak self] in
            while true {
                var problem: String?
                do {
                    try adb.ensureServer()
                    try adb.trackDevices { list in
                        DispatchQueue.main.async { self?.androidChanged(list, problem: nil) }
                    }
                } catch { problem = error.localizedDescription }
                let message = ADBClient.findExecutable() == nil ? problem : nil
                DispatchQueue.main.async { self?.androidChanged([], problem: message) }
                sleep(2) // the adb server was restarted or isn't installed yet
            }
        }
        thread.name = "mirrordesk.adb"
        thread.start()
    }

    private func androidChanged(_ list: [ADBDevice], problem: String?) {
        adbProblem = problem
        remove { device in device is AndroidDevice && !list.contains { $0.serial == device.id } }
        for item in list {
            var device = devices.first { $0.id == item.serial } as? AndroidDevice
            // The model is unknown until the phone is authorized; recreate to pick up its name.
            if let old = device, old.name == old.id, item.model != nil { remove { $0 === old }; device = nil }
            if device == nil {
                device = AndroidDevice(adb: adb, serial: item.serial, name: item.model ?? item.serial, server: serverFile)
                add(device!)
            }
            device!.update(state: item.state)
        }
        updateStage()
    }

    private func iPhonesChanged(_ list: [AVCaptureDevice]) {
        remove { device in device is IPhoneDevice && !list.contains { $0.uniqueID == device.id } }
        for item in list where !devices.contains(where: { $0.id == item.uniqueID }) {
            let device = IPhoneDevice(device: item)
            add(device)
            device.start()
        }
        updateStage()
    }

    /// iPhones over Wi-Fi: MirrorDesk appears in their Screen Mirroring list.
    private func startAirPlay() {
        let defaults = UserDefaults.standard
        let identity: Curve25519.Signing.PrivateKey
        if let raw = defaults.data(forKey: "airPlayIdentity"),
           let saved = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) {
            identity = saved
        } else {
            identity = Curve25519.Signing.PrivateKey()
            defaults.set(identity.rawRepresentation, forKey: "airPlayIdentity")
        }
        var deviceID = [UInt8](defaults.data(forKey: "airPlayDeviceID") ?? Data())
        if deviceID.count != 6 {
            deviceID = (0..<6).map { _ in UInt8.random(in: 0...255) }
            deviceID[0] = (deviceID[0] | 0x02) & 0xFE // a locally administered address, never a real card's
            defaults.set(Data(deviceID), forKey: "airPlayDeviceID")
        }
        let receiver = AirPlayReceiver(name: "MirrorDesk", identity: identity, deviceID: deviceID)
        receiver.onMirrorStart = { [weak self] peer in
            let decoder = AirPlayDecoder()
            DispatchQueue.main.async { self?.airPlayStarted(peer, decoder: decoder) }
            return { event in decoder.handle(event) }
        }
        receiver.onAdvertised = { [weak self] visible in
            DispatchQueue.main.async { self?.airPlayVisible = visible; self?.updateWelcome() }
        }
        receiver.onMirrorEnd = { [weak self] peer in
            DispatchQueue.main.async { self?.remove { ($0 as? AirPlayDevice)?.stream == peer.stream }; self?.updateStage() }
        }
        do {
            try receiver.start()
            airPlay = receiver
        } catch {
            NSLog("MirrorDesk: AirPlay receiver failed to start: \(error.localizedDescription)")
        }
        updateWelcome()
    }

    // MARK: - Welcome

    private func buildWelcome() {
        welcome.android.addButton("Show QR Code", primary: true) { [weak self] in self?.pairWiFi() }
        welcome.android.addButton("Use a Pairing Code…", primary: false) { [weak self] in self?.connectWiFi() }
        localNetworkButton = welcome.iPhone.addButton("Open Local Network Settings", primary: false) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
        }
    }

    private func updateWelcome() {
        switch (airPlay != nil, airPlayVisible) {
        case (false, _): welcome.iPhone.readiness = .problem("Couldn't start. Restart MirrorDesk.")
        case (true, true?): welcome.iPhone.readiness = .ready("Ready: visible to iPhones as “\(airPlay!.name)”")
        case (true, false?): welcome.iPhone.readiness = .problem("Turn on Local Network access for MirrorDesk")
        case (true, nil): welcome.iPhone.readiness = .waiting("Waiting for Local Network access: click Allow when macOS asks, or turn it on in Settings")
        }
        localNetworkButton?.isHidden = airPlayVisible == true
        welcome.android.readiness = adbProblem.map { .problem($0) } ?? .ready("Ready to pair")
        welcome.needsLayout = true
        welcome.iPhone.needsLayout = true
    }

    /// Placeholder tiles for `Snapshot`.
    func addDemoDevices() {
        let waiting = Device(id: "demo-1", name: "Pixel 8")
        waiting.videoSize = CGSize(width: 1080, height: 2400)
        let iPhone = Device(id: "demo-2", name: "Shahiyan's iPhone")
        iPhone.videoSize = CGSize(width: 1179, height: 2556)
        iPhone.status = "Waiting for the picture…"
        add(waiting); add(iPhone)
        waiting.status = nil
        updateStage()
    }

    private func airPlayStarted(_ peer: AirPlayReceiver.Peer, decoder: AirPlayDecoder) {
        remove { $0.id == peer.id } // the same iPhone starting over
        add(AirPlayDevice(peer: peer, decoder: decoder))
        updateStage()
    }

    private func add(_ device: Device) {
        device.tile.onPopOut = { [weak self, weak device] in if let device { self?.togglePopOut(device) } }
        device.tile.onHide = { [weak self, weak device] in if let device { self?.setHidden(true, device) } }
        devices.append(device)
    }

    private func remove(where gone: (Device) -> Bool) {
        for device in devices.filter(gone) {
            device.stop()
            closePopOut(device)
            device.tile.removeFromSuperview()
        }
        devices.removeAll(where: gone)
    }

    private func setHidden(_ hidden: Bool, _ device: Device) {
        guard device.isHidden != hidden else { return }
        device.isHidden = hidden
        if hidden { closePopOut(device); device.stop() } else { device.start() }
        updateStage()
    }

    private func updateStage() {
        stage.show(devices.filter { !$0.isHidden && !$0.isPoppedOut })
        stage.showsWelcome = devices.isEmpty
        updateWelcome()
        stage.hintText = "All phones are hidden or in their own windows.\nUse Phones in the toolbar to bring them back."

        // Never let the Mac dim or throttle in the middle of a demo.
        let active = devices.contains { !$0.isHidden }
        if active && activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical], reason: "Mirroring a phone")
        } else if !active, let current = activity {
            ProcessInfo.processInfo.endActivity(current)
            activity = nil
        }
    }

    // MARK: - Windows

    private func togglePopOut(_ device: Device) {
        if device.isPoppedOut { closePopOut(device); updateStage(); return }
        device.isPoppedOut = true
        updateStage()
        let height: CGFloat = 760
        let width = min(1100, max(340, height * device.videoSize.width / device.videoSize.height + 40))
        let view = StageView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let popOut = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        popOut.title = device.name
        popOut.contentView = view
        popOut.isReleasedWhenClosed = false
        popOut.delegate = self
        popOut.level = window.level
        view.presenting = stage.presenting
        view.show([device])
        popOuts[popOut] = device
        popOut.center()
        popOut.makeKeyAndOrderFront(nil)
    }

    private func closePopOut(_ device: Device) {
        guard let popOut = popOuts.first(where: { $0.value === device })?.key else { return }
        popOuts[popOut] = nil
        device.isPoppedOut = false
        popOut.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === window { NSApp.terminate(nil); return }
        guard let device = popOuts.removeValue(forKey: closing) else { return }
        device.isPoppedOut = false
        updateStage()
    }

    // MARK: - Menu

    private func buildMenu() {
        let main = NSMenu()
        func submenu(_ title: String, _ menu: NSMenu? = nil) -> NSMenu {
            let item = NSMenuItem(), menu = menu ?? NSMenu(title: title)
            item.submenu = menu
            main.addItem(item)
            return menu
        }
        let app = submenu("MirrorDesk")
        app.addItem(withTitle: "About MirrorDesk", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide MirrorDesk", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit MirrorDesk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let edit = submenu("Edit")
        edit.addItem(withTitle: "Copy", action: #selector(VideoView.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")

        devicesMenu.delegate = self
        _ = submenu("Devices", devicesMenu)

        let view = submenu("View")
        view.addItem(withTitle: "Presentation Mode", action: #selector(togglePresenting), keyEquivalent: "P").target = self
        view.addItem(withTitle: "Keep on Top", action: #selector(toggleOnTop), keyEquivalent: "T").target = self
        view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.command, .control]

        let video = submenu("Android Video")
        for quality in Quality.allCases {
            let item = video.addItem(withTitle: quality.title, action: #selector(setQuality(_:)), keyEquivalent: "")
            item.representedObject = quality.rawValue
            item.target = self
        }
        video.addItem(.separator())
        video.addItem(withTitle: "Use HEVC (H.265)", action: #selector(toggleHEVC), keyEquivalent: "").target = self
        video.addItem(withTitle: "Show Finger Touches", action: #selector(toggleTouches), keyEquivalent: "").target = self

        let windows = submenu("Window")
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.windowsMenu = windows
        NSApp.mainMenu = main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === phonesMenu, !devices.isEmpty {
            let title = menu.addItem(withTitle: "Show on stage:", action: nil, keyEquivalent: "")
            title.isEnabled = false
        }
        for device in devices {
            let item = menu.addItem(withTitle: device.name, action: #selector(toggleDevice(_:)), keyEquivalent: "")
            item.representedObject = device.id
            item.state = device.isHidden ? .off : .on
            item.target = self
        }
        if devices.isEmpty { menu.addItem(withTitle: "No Devices Connected", action: nil, keyEquivalent: "") }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Pair Android over Wi-Fi…", action: #selector(pairWiFi), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Connect Android with a Pairing Code…", action: #selector(connectWiFi), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let iPhone = menu.addItem(withTitle: airPlay == nil ? "iPhone over Wi-Fi is unavailable" : "iPhone over Wi-Fi: Screen Mirroring → MirrorDesk",
                                  action: nil, keyEquivalent: "")
        iPhone.isEnabled = false
    }

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(togglePresenting): item.state = stage.presenting ? .on : .off
        case #selector(toggleOnTop): item.state = window.level == .floating ? .on : .off
        case #selector(setQuality(_:)): item.state = item.representedObject as? String == Settings.quality.rawValue ? .on : .off
        case #selector(toggleHEVC): item.state = Settings.hevc ? .on : .off
        case #selector(toggleTouches): item.state = Settings.showTouches ? .on : .off
        default: break
        }
        return true
    }

    @objc private func toggleDevice(_ item: NSMenuItem) {
        guard let device = devices.first(where: { $0.id == item.representedObject as? String }) else { return }
        setHidden(!device.isHidden, device)
    }

    @objc func togglePresenting() {
        stage.presenting.toggle()
        for popOut in popOuts.keys { (popOut.contentView as? StageView)?.presenting = stage.presenting }
        updateToolbar()
    }

    @objc private func toggleOnTop() {
        let level: NSWindow.Level = window.level == .floating ? .normal : .floating
        window.level = level
        popOuts.keys.forEach { $0.level = level }
        updateToolbar()
    }

    // MARK: - Toolbar

    private static let addID = NSToolbarItem.Identifier("add"), phonesID = NSToolbarItem.Identifier("phones")
    private static let presentID = NSToolbarItem.Identifier("present"), pinID = NSToolbarItem.Identifier("pin")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.addID, Self.phonesID, .flexibleSpace, Self.pinID, Self.presentID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case Self.addID:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            let menu = NSMenu()
            menu.addItem(withTitle: "Pair Android over Wi-Fi…", action: #selector(pairWiFi), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Connect Android with a Pairing Code…", action: #selector(connectWiFi), keyEquivalent: "").target = self
            menu.addItem(.separator())
            menu.addItem(withTitle: "Mirror an iPhone over Wi-Fi…", action: #selector(explainIPhone), keyEquivalent: "").target = self
            item.menu = menu
            item.showsIndicator = true
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Add phone")
            item.label = "Add Phone"
            item.toolTip = "Connect another phone"
            return item
        case Self.phonesID:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            phonesMenu.delegate = self
            item.menu = phonesMenu
            item.showsIndicator = true
            item.image = NSImage(systemSymbolName: "iphone.gen3", accessibilityDescription: "Phones")
            item.label = "Phones"
            item.toolTip = "Show or hide connected phones"
            return item
        case Self.presentID:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Present"
            item.toolTip = "Presentation Mode: hide names and buttons (⇧⌘P)"
            item.isBordered = true
            item.target = self
            item.action = #selector(togglePresenting)
            presentItem = item
            updateToolbar()
            return item
        case Self.pinID:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Keep on Top"
            item.toolTip = "Keep MirrorDesk above other windows (⇧⌘T)"
            item.isBordered = true
            item.target = self
            item.action = #selector(toggleOnTop)
            pinItem = item
            updateToolbar()
            return item
        default:
            return nil
        }
    }

    private func updateToolbar() {
        let presenting = stage.presenting, pinned = window?.level == .floating
        presentItem?.image = NSImage(systemSymbolName: presenting ? "play.rectangle.fill" : "play.rectangle",
                                     accessibilityDescription: "Presentation Mode")
        presentItem?.label = presenting ? "Stop Presenting" : "Present"
        pinItem?.image = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: "Keep on Top")
    }

    @objc private func explainIPhone() {
        let alert = NSAlert()
        alert.messageText = "Mirror an iPhone over Wi-Fi"
        alert.informativeText = """
            1. Put the iPhone on the same Wi-Fi as this Mac.
            2. Open Control Center (swipe down from the top-right corner).
            3. Tap Screen Mirroring and choose “MirrorDesk”.

            Nothing needs to be installed on the iPhone. To stop, tap Stop Mirroring in the same place.
            """
        alert.runModal()
    }

    @objc private func setQuality(_ item: NSMenuItem) {
        guard let quality = (item.representedObject as? String).flatMap(Quality.init) else { return }
        Settings.quality = quality
        restartAndroid()
    }

    @objc private func toggleHEVC() { Settings.hevc.toggle(); restartAndroid() }
    @objc private func toggleTouches() { Settings.showTouches.toggle(); restartAndroid() }

    private func restartAndroid() {
        for case let device as AndroidDevice in devices where !device.isHidden && device.isMirroring { device.restart() }
    }

    @objc func pairWiFi() {
        if pairingWindow == nil {
            let window = PairingWindow(wireless: wireless)
            window.onUseCode = { [weak self] in self?.connectWiFi() }
            window.onClose = { [weak self] in
                DispatchQueue.main.async { self?.pairingWindow = nil } // after the close finishes
            }
            pairingWindow = window
        }
        pairingWindow?.show()
    }

    @objc private func connectWiFi() {
        let alert = NSAlert()
        alert.messageText = "Connect Android over Wi-Fi"
        alert.informativeText = """
            On the phone: Developer options → Wireless debugging. Enter the IP address and port shown there.

            The first time, also tap “Pair device with pairing code” and fill in the last two fields.
            """
        let fields = ["IP address and port", "Pairing IP address and port (first time)", "Pairing code (first time)"].map { text in
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
            field.placeholderString = text
            return field
        }
        let stack = NSStackView(views: fields)
        stack.orientation = .vertical
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: 92)
        fields.forEach { $0.widthAnchor.constraint(equalToConstant: 300).isActive = true }
        alert.accessoryView = stack
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = fields[0]
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let values = fields.map { $0.stringValue.trimmingCharacters(in: .whitespaces) }
        let adb = adb
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var failure: String?
            do {
                try adb.ensureServer()
                if !values[1].isEmpty && !values[2].isEmpty {
                    let reply = try adb.query("host:pair:\(values[2]):\(values[1])")
                    if !reply.hasPrefix("Successfully paired") { failure = reply }
                }
                if failure == nil && !values[0].isEmpty {
                    let reply = try adb.query("host:connect:\(values[0])")
                    if !reply.hasPrefix("connected") && !reply.hasPrefix("already connected") { failure = reply }
                }
            } catch { failure = error.localizedDescription }
            guard let message = failure else { return } // success: the phone appears by itself
            DispatchQueue.main.async { self?.report(message) }
        }
    }

    private func report(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Could not connect"
        alert.informativeText = message
        alert.runModal()
    }
}

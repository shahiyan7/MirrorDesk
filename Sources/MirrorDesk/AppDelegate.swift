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
    private let toolbarPhonesMenu = NSMenu(title: "Phones")
    private lazy var wireless = WirelessADB(adb: adb)
    private var airPlay: AirPlayReceiver?
    private let empty = EmptyStageView()
    private lazy var connectSheet: ConnectSheet = {
        let sheet = ConnectSheet(wireless: wireless)
        sheet.onUseCode = { [weak self] in self?.connectWiFi() }
        return sheet
    }()
    private lazy var settingsWindow = SettingsWindow { [weak self] change in self?.settingsChanged(change) }
    private var airPlayVisible: Bool?
    private var presentItem: NSToolbarItem?
    private var pinItem: NSToolbarItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        window = NSWindow(contentRect: stage.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "MirrorDesk"
        window.contentView = stage
        stage.empty = empty
        empty.onConnect = { [weak self] in self?.showConnect(nil) }
        stage.backdrop = Settings.backdrop == .black ? .black : StageView.graphite
        let toolbar = NSToolbar(identifier: "Stage")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.contentMinSize = NSSize(width: 420, height: 420)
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
    func applicationWillTerminate(_ notification: Notification) {
        // Never leave a phone stuck showing 9:41.
        for case let device as AndroidDevice in devices {
            device.setCleanStatusBar(false, wait: true)
            device.restoreRadio(wait: true)
        }
        devices.forEach { $0.stop() }
    }

    // MARK: - Devices

    private func trackAndroid() {
        let adb = adb
        let thread = Thread { [weak self] in
            var hardware: [String: String] = [:] // transport serial → the phone's own serial
            while true {
                var problem: String?
                do {
                    try adb.ensureServer()
                    try adb.trackDevices { list in
                        // Learn each new ready transport's phone, so one phone shows once.
                        for device in list where device.isReady && hardware[device.serial] == nil {
                            let reply = (try? adb.open("shell:getprop ro.serialno", on: device.serial))?.readToEnd()
                            let id = reply.map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                            if !id.isEmpty { hardware[device.serial] = id }
                        }
                        hardware = hardware.filter { entry in list.contains { $0.serial == entry.key } }
                        let phones = ADBDevice.onePerPhone(list, hardware: hardware)
                        DispatchQueue.main.async { self?.androidChanged(phones, problem: nil) }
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
        disconnecting = disconnecting.filter { $0.value > Date() }
        for item in list where disconnecting[item.serial] == nil {
            var device = devices.first { $0.id == item.serial } as? AndroidDevice
            // The model is unknown until the phone is authorized; recreate to pick up its name.
            if let old = device, old.name == old.id, item.model != nil { remove { $0 === old }; device = nil }
            if device == nil {
                device = AndroidDevice(adb: adb, serial: item.serial, name: item.model ?? item.serial, server: serverFile)
                add(device!)
            }
            device!.update(state: item.state)
            if stage.presenting && Settings.cleanStatusBar && item.state == "device" { device!.setCleanStatusBar(true) }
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
            DispatchQueue.main.async {
                guard let self else { return }
                if let alert = self.approvals.removeValue(forKey: peer.stream) { self.window.endSheet(alert.window, returnCode: .abort) }
                self.remove { ($0 as? AirPlayDevice)?.stream == peer.stream }
                self.updateStage()
            }
        }
        do {
            try receiver.start()
            airPlay = receiver
        } catch {
            NSLog("MirrorDesk: AirPlay receiver failed to start: \(error.localizedDescription)")
        }
        updateWelcome()
    }

    // MARK: - Status and connecting

    private var connectionStatus: ConnectionStatus {
        var status = ConnectionStatus()
        switch (airPlay != nil, airPlayVisible) {
        case (false, _): status.iPhone = (.problem, "Couldn't start. Quit and reopen MirrorDesk.")
        case (true, true?): status.iPhone = (.ready, "Ready. iPhones on this Wi-Fi can see “\(airPlay!.name)”.")
        case (true, false?): status.iPhone = (.problem, "Blocked. Allow MirrorDesk in Local Network settings.")
        case (true, nil): status.iPhone = (.waiting, "Waiting for Local Network access. Click Allow when macOS asks.")
        }
        status.iPhoneNeedsSettings = airPlayVisible != true
        if let adbProblem { status.android = (.problem, adbProblem) }
        return status
    }

    private func updateWelcome() {
        let status = connectionStatus
        empty.update(status)
        connectSheet.update(status)
    }

    /// The Connect sheet. Menu items may name a tab.
    @objc func showConnect(_ sender: Any?) {
        var tab = ConnectSheet.Tab.iPhone
        if let item = sender as? NSMenuItem, let raw = item.representedObject as? Int, let chosen = ConnectSheet.Tab(rawValue: raw) { tab = chosen }
        presentConnect(tab)
    }

    func pairWiFi() { presentConnect(.android) }

    private func presentConnect(_ tab: ConnectSheet.Tab) {
        if window.attachedSheet === connectSheet.window { connectSheet.select(tab); return }
        guard window.attachedSheet == nil else { return }
        window.makeKeyAndOrderFront(nil)
        connectSheet.update(connectionStatus)
        connectSheet.present(on: window, tab: tab)
    }

    private func settingsChanged(_ change: SettingsWindow.Change) {
        switch change {
        case .appearance:
            stage.backdrop = Settings.backdrop == .black ? .black : StageView.graphite
            for popOut in popOuts.keys { (popOut.contentView as? StageView)?.backdrop = stage.backdrop }
            devices.forEach { $0.tile.refresh() }
        case .androidVideo: restartAndroid()
        case .presentation: applyCleanStatusBar()
        }
    }

    /// Android's own demo mode: fixed clock, full battery and signal, no notification icons.
    private func applyCleanStatusBar() {
        let on = stage.presenting && Settings.cleanStatusBar
        for case let device as AndroidDevice in devices { device.setCleanStatusBar(on) }
    }

    /// Placeholder tiles for `Snapshot`.
    func addDemoDevices() {
        let waiting = Device(id: "demo-1", name: "Pixel 8")
        waiting.videoSize = CGSize(width: 1080, height: 2400)
        let iPhone = Device(id: "demo-2", name: "iPhone 17 Pro")
        iPhone.videoSize = CGSize(width: 1179, height: 2556)
        iPhone.status = "Waiting for the picture…"
        add(waiting); add(iPhone)
        waiting.status = nil
        updateStage()
    }

    /// iPhones waiting for the user to allow them, by stream.
    private var approvals: [UUID: NSAlert] = [:]

    private func airPlayStarted(_ peer: AirPlayReceiver.Peer, decoder: AirPlayDecoder) {
        guard Settings.askBeforeMirroring, !Settings.trustedIPhones.contains(peer.key) else {
            showAirPlay(peer, decoder: decoder)
            return
        }
        // The stream runs meanwhile, but nothing reaches the screen until the user allows it.
        let alert = NSAlert()
        alert.messageText = "Allow “\(peer.name)” to mirror?"
        alert.informativeText = "Its screen will appear in MirrorDesk. Only allow iPhones you recognize."
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don't Allow").keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Always allow this iPhone"
        approvals[peer.stream] = alert
        NSApp.requestUserAttention(.criticalRequest)
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, self.approvals.removeValue(forKey: peer.stream) != nil || response == .alertFirstButtonReturn else {
                return // the iPhone already stopped
            }
            if response == .alertFirstButtonReturn {
                if alert.suppressionButton?.state == .on, !peer.key.isEmpty {
                    Settings.trustedIPhones = Array(Set(Settings.trustedIPhones + [peer.key]))
                }
                self.showAirPlay(peer, decoder: decoder)
            } else {
                self.airPlay?.disconnect(stream: peer.stream)
            }
        }
        // Unanswered requests don't linger.
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard let self, let pending = self.approvals[peer.stream] else { return }
            self.window.endSheet(pending.window, returnCode: .alertSecondButtonReturn)
        }
    }

    private func showAirPlay(_ peer: AirPlayReceiver.Peer, decoder: AirPlayDecoder) {
        remove { $0.id == peer.id } // the same iPhone starting over
        let device = AirPlayDevice(peer: peer, decoder: decoder)
        device.onDisconnect = { [weak self] in self?.airPlay?.disconnect(stream: peer.stream) }
        add(device)
        updateStage()
    }

    private func add(_ device: Device) {
        device.tile.onPopOut = { [weak self, weak device] in if let device { self?.togglePopOut(device) } }
        device.tile.onHide = { [weak self, weak device] in if let device { self?.setHidden(true, device) } }
        device.tile.onDisconnect = { [weak self, weak device] in if let device { self?.disconnect(device) } }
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

    /// Phones just disconnected, until when: adb can still list one for a moment.
    private var disconnecting: [String: Date] = [:]

    @objc private func toggleStats() {
        Settings.showStats.toggle()
        devices.forEach { $0.tile.refreshStats() }
    }

    private func disconnect(_ device: Device) {
        disconnecting[device.id] = Date().addingTimeInterval(15)
        device.disconnect()
        remove { $0 === device }
        updateStage()
    }

    @objc private func disconnectFromMenu(_ item: NSMenuItem) {
        guard let device = devices.first(where: { $0.id == item.representedObject as? String }) else { return }
        disconnect(device)
    }

    private func setHidden(_ hidden: Bool, _ device: Device) {
        guard device.isHidden != hidden else { return }
        device.isHidden = hidden
        if hidden { closePopOut(device); device.stop() } else { device.start() }
        updateStage()
    }

    private func updateStage() {
        stage.show(devices.filter { !$0.isHidden && !$0.isPoppedOut })
        stage.showsEmpty = devices.isEmpty
        updateWelcome()
        stage.hintText = "All phones are hidden or in their own windows.\nChoose one from the Phones menu to bring it back."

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
        func add(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "",
                 _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil, tag: Int? = nil) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            if let tag { item.representedObject = tag }
        }

        let app = submenu("MirrorDesk")
        add(app, "About MirrorDesk", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        app.addItem(.separator())
        add(app, "Settings…", #selector(showSettings), ",", target: self)
        app.addItem(.separator())
        add(app, "Hide MirrorDesk", #selector(NSApplication.hide(_:)), "h")
        add(app, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
        add(app, "Show All", #selector(NSApplication.unhideAllApplications(_:)))
        app.addItem(.separator())
        add(app, "Quit MirrorDesk", #selector(NSApplication.terminate(_:)), "q")

        let file = submenu("File")
        add(file, "Connect a Phone…", #selector(showConnect(_:)), "n", target: self)
        add(file, "Pair Android over Wi-Fi…", #selector(showConnect(_:)), "n", [.command, .shift],
            target: self, tag: ConnectSheet.Tab.android.rawValue)
        add(file, "Connect Android with a Pairing Code…", #selector(connectWiFi), target: self)
        file.addItem(.separator())
        add(file, "Close", #selector(NSWindow.performClose(_:)), "w")

        let edit = submenu("Edit")
        add(edit, "Copy", #selector(VideoView.copy(_:)), "c")
        add(edit, "Paste", #selector(NSText.paste(_:)), "v")

        let view = submenu("View")
        add(view, "Present", #selector(togglePresenting), "p", [.command, .shift], target: self)
        add(view, "Keep on Top", #selector(toggleOnTop), "t", [.command, .shift], target: self)
        add(view, "Show Stream Stats", #selector(toggleStats), "i", [.command, .option], target: self)
        view.addItem(.separator())
        add(view, "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])

        devicesMenu.title = "Phones"
        devicesMenu.delegate = self
        _ = submenu("Phones", devicesMenu)

        let windows = submenu("Window")
        add(windows, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        add(windows, "Zoom", #selector(NSWindow.performZoom(_:)))
        windows.addItem(.separator())
        add(windows, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
        NSApp.windowsMenu = windows
        NSApp.mainMenu = main
    }

    @objc private func showSettings() { settingsWindow.show() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        for device in devices {
            let item = menu.addItem(withTitle: device.name, action: #selector(toggleDevice(_:)), keyEquivalent: "")
            item.representedObject = device.id
            item.state = device.isHidden ? .off : .on
            item.target = self
        }
        if devices.isEmpty { menu.addItem(withTitle: "No Phones Connected", action: nil, keyEquivalent: "") }
        let wireless = devices.filter(\.canDisconnect)
        if !wireless.isEmpty {
            menu.addItem(.separator())
            for device in wireless {
                let item = menu.addItem(withTitle: "Disconnect \(device.name)", action: #selector(disconnectFromMenu(_:)), keyEquivalent: "")
                item.representedObject = device.id
                item.target = self
            }
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Connect a Phone…", action: #selector(showConnect(_:)), keyEquivalent: "").target = self
    }

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(togglePresenting): item.title = stage.presenting ? "Stop Presenting" : "Present"
        case #selector(toggleOnTop): item.state = window.level == .floating ? .on : .off
        case #selector(toggleStats): item.state = Settings.showStats ? .on : .off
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
        applyCleanStatusBar()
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
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Connect a Phone")
            item.label = "Connect"
            item.toolTip = "Connect a phone (⌘N)"
            item.isBordered = true
            item.target = self
            item.action = #selector(showConnect(_:))
            return item
        case Self.phonesID:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            toolbarPhonesMenu.delegate = self // same contents as the Phones menu
            item.menu = toolbarPhonesMenu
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
            if #available(macOS 26, *) { item.style = .prominent } // the one primary action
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

    private func restartAndroid() {
        for case let device as AndroidDevice in devices where !device.isHidden && device.isMirroring { device.restart() }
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
        // Addresses are host:port and codes are digits; anything else is a typo, not a request.
        let address = #/[A-Za-z0-9.:\[\]%_-]{1,100}:[0-9]{1,5}/#, code = #/[0-9]{6}/#
        let valid = (values[0].isEmpty || values[0].wholeMatch(of: address) != nil)
            && (values[1].isEmpty || values[1].wholeMatch(of: address) != nil)
            && (values[2].isEmpty || values[2].wholeMatch(of: code) != nil)
        guard valid else {
            let problem = NSAlert()
            problem.messageText = "Check the address and code"
            problem.informativeText = "Addresses look like 192.168.1.20:37123 and the pairing code is 6 digits."
            problem.runModal()
            return
        }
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

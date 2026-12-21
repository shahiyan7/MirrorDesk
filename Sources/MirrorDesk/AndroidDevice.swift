import AppKit
import MirrorCore

@MainActor
final class AndroidDevice: Device {
    private let adb: ADBClient
    private let server: Data
    private var session: AndroidSession?
    private var audio: AudioPlayer?
    private var generation = 0
    private var failures = 0

    // Wireless streaming. Remembered per phone for as long as the app runs.
    private static var tiers: [String: Int] = [:]
    private static var rejectsCodecOptions: Set<String> = []
    /// Constant bitrate, so the encoder can't overshoot the link (measured: a MediaTek encoder
    /// asked for 4 Mbps sent 15 in VBR mode), and realtime priority.
    private static let wirelessCodecOptions = "bitrate-mode:int=2,priority:int=0"
    private var controller: BitrateController?
    private var usedCodecOptions = false
    private var gotFrame = false
    private var radioTuned = false

    var isWireless: Bool { canDisconnect }

    override var canControl: Bool { true }
    override var canDisconnect: Bool { id.contains(":") || id.hasPrefix("adb-") }

    /// Turns Wireless debugging off on the phone, as its own switch does. Just dropping the
    /// connection isn't enough: adb reconnects to the phone within seconds. Pairing is kept, so
    /// turning the switch back on reconnects it.
    override func disconnect() {
        setCleanStatusBar(false, wait: false)
        stop()
        let adb = adb, serial = id
        let radio = radioTuned
        radioTuned = false
        DispatchQueue.global(qos: .userInitiated).async {
            if radio { _ = (try? adb.open("shell:cmd wifi force-low-latency-mode disabled", on: serial))?.readToEnd() }
            _ = (try? adb.open("shell:settings put global adb_wifi_enabled 0", on: serial))?.readToEnd()
            _ = try? adb.query("host:disconnect:\(serial)")
        }
    }
    var isMirroring: Bool { session != nil }

    init(adb: ADBClient, serial: String, name: String, server: Data) {
        self.adb = adb; self.server = server
        super.init(id: serial, name: name)
    }

    /// adb's view of the device changed (plugged in, authorized, went offline...).
    func update(state: String) {
        switch state {
        case "device":
            if session == nil && !isHidden { failures = 0; start() }
        case "unauthorized", "authorizing":
            stop(); status = "Unlock the phone and tap\n“Allow USB debugging”"
        default:
            stop(); status = "Device is \(state).\nReconnect the cable."
        }
    }

    override func start() {
        stop()
        generation += 1
        let current = generation
        status = "Connecting…"
        canRetry = false
        if audioEnabled { audio = try? AudioPlayer() }

        var config = Settings.sessionConfig(audio: audioEnabled)
        usedCodecOptions = false
        gotFrame = false
        if isWireless {
            let tiers = StreamTier.wireless
            if controller == nil {
                let start = Self.tiers[id] ?? (Settings.quality == .sharp ? 0 : Settings.quality == .balanced ? 1 : 2)
                controller = BitrateController(tier: start, tiers: tiers.count)
            }
            let tier = tiers[controller!.tier]
            config.bitRate = tier.bitRate; config.maxSize = tier.maxSize; config.maxFPS = tier.maxFPS
            if !Self.rejectsCodecOptions.contains(id) {
                config.codecOptions = Self.wirelessCodecOptions
                usedCodecOptions = true
            }
            tuneRadio()
        }
        let session = AndroidSession(adb: adb, serial: id, server: server, config: config)
        self.session = session
        let renderer = renderer, audio = audio
        let keyFrames = KeyFrameRequester(session)

        // Live queueing-delay measurement on the video thread; decisions on the main thread.
        let meter = MeterBox()
        session.onPacket = { @Sendable [weak self] pts, bytes in
            let now = DispatchTime.now().uptimeNanoseconds / 1000
            guard let report = meter.meter.add(capture: pts, arrival: now, bytes: bytes) else { return }
            DispatchQueue.main.async {
                guard let self, self.generation == current else { return }
                self.didMeasure(report)
            }
        }

        // Resize the tile together with the first frame of the new size, not when the size is
        // announced; otherwise a rotation briefly shows the old picture in the new shape.
        let pending = PendingSize()
        session.onSize = { @Sendable width, height in
            renderer.reset()
            pending.size = CGSize(width: width, height: height)
        }
        session.onVideo = { @Sendable [weak self] sample, keyFrame in
            guard renderer.enqueue(compressed: sample, keyFrame: keyFrame) else { keyFrames.request(); return }
            guard let size = pending.size else { return }
            pending.size = nil
            DispatchQueue.main.async {
                guard let self, self.generation == current else { return }
                self.failures = 0
                self.gotFrame = true
                self.videoSize = size
                self.status = nil
            }
        }
        session.onAudio = { @Sendable data in audio?.play(data) }
        session.onClipboard = { @Sendable text in
            DispatchQueue.main.async {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
        session.onEnd = { @Sendable [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.generation == current, let error else { return }
                self.didFail(error)
            }
        }
        session.start()
    }

    override func stop() {
        generation += 1
        session?.stop(); session = nil
        audio?.stop(); audio = nil
    }

    private func didMeasure(_ report: LagMeter.Report) {
        stats = String(format: "%.0f fps · %.1f Mbps · %.0f ms", report.fps, report.mbps, report.lag)
        guard isWireless, var controller else { return }
        let decision = controller.update(report)
        self.controller = controller
        guard decision != .keep else { return }
        Self.tiers[id] = controller.tier
        // A fresh encoder at the new rate. The queue behind the old one is dropped with it, so
        // lag returns to zero at once; the last picture stays up meanwhile.
        start()
    }

    /// Android's own low-latency Wi-Fi mode: the radio stops napping between beacons, which
    /// otherwise holds packets back 50–200 ms. Undone when mirroring ends.
    private func tuneRadio() {
        guard !radioTuned else { return }
        radioTuned = true
        let adb = adb, serial = id
        DispatchQueue.global(qos: .userInitiated).async {
            _ = (try? adb.open("shell:cmd wifi force-low-latency-mode enabled", on: serial))?.readToEnd()
        }
    }

    /// Puts the phone's Wi-Fi back to normal power saving.
    func restoreRadio(wait: Bool) {
        guard radioTuned else { return }
        radioTuned = false
        let adb = adb, serial = id
        let run: @Sendable () -> Void = { _ = (try? adb.open("shell:cmd wifi force-low-latency-mode disabled", on: serial))?.readToEnd() }
        if wait { run() } else { DispatchQueue.global(qos: .userInitiated).async(execute: run) }
    }

    private func didFail(_ error: Error) {
        if usedCodecOptions && !gotFrame {
            // Some encoders refuse constant bitrate. Try again without the extra options.
            Self.rejectsCodecOptions.insert(id)
            start()
            return
        }
        stop()
        failures += 1
        guard failures <= 4 else {
            status = error.localizedDescription
            canRetry = true
            return
        }
        status = "Reconnecting…"
        let expected = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(failures) * 0.5) { [weak self] in
            guard let self, self.generation == expected, !self.isHidden else { return }
            self.start()
        }
    }

    private var cleanStatusBar = false

    /// Android's SystemUI demo mode: 9:41, full battery and signal, no notification icons.
    /// Turned off again when presenting stops, the app quits, or the setting changes.
    func setCleanStatusBar(_ on: Bool, wait: Bool = false) {
        guard on != cleanStatusBar else { return }
        cleanStatusBar = on
        let demo = "am broadcast -a com.android.systemui.demo -e command"
        let script = on ? [
            "settings put global sysui_demo_allowed 1",
            "\(demo) enter",
            "\(demo) clock -e hhmm 0941",
            "\(demo) battery -e level 100 -e plugged false",
            "\(demo) network -e wifi show -e level 4 -e fully true",
            "\(demo) network -e mobile hide", // a data-type label ("3G") would still show otherwise
            "\(demo) notifications -e visible false",
        ] : ["\(demo) exit", "settings put global sysui_demo_allowed 0"]
        let adb = adb, serial = id
        let run: @Sendable () -> Void = { _ = (try? adb.open("shell:" + script.joined(separator: " >/dev/null; ") + " >/dev/null", on: serial))?.readToEnd() }
        if wait { run() } else { DispatchQueue.global(qos: .userInitiated).async(execute: run) }
    }

    override func send(_ message: ControlMessage) { session?.send(message) }
    override func didMoveWindow() { send(.resetVideo) }

    override func captureScreenshot(_ done: @escaping @Sendable (Data?) -> Void) {
        let adb = adb, serial = id
        DispatchQueue.global(qos: .userInitiated).async {
            let png = (try? adb.open("exec:screencap -p", on: serial))?.readToEnd()
            done(png.flatMap { $0.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? $0 : nil })
        }
    }
}

/// Used only from the video thread.
private final class MeterBox: @unchecked Sendable { var meter = LagMeter() }

/// Used only from the video thread.
private final class PendingSize: @unchecked Sendable { var size: CGSize? }

/// Asks for a key frame at most twice a second. Used only from the video thread.
private final class KeyFrameRequester: @unchecked Sendable {
    private weak var session: AndroidSession?
    private var last = Date.distantPast
    init(_ session: AndroidSession) { self.session = session }
    func request() {
        guard Date().timeIntervalSince(last) > 0.5 else { return }
        last = Date()
        session?.send(.resetVideo)
    }
}

import CoreMedia
import Foundation

/// One live connection to one Android device. Single use: create a new one to reconnect.
///
/// Threads: one blocking reader per stream (video, audio, control, server log) and a
/// serial queue for writes, so the UI never waits on the device.
public final class AndroidSession: @unchecked Sendable {
    public struct Config: Equatable, Sendable {
        public var codec: VideoCodec = .h264
        public var maxSize = 1920        // 0 = native
        public var maxFPS = 60
        public var bitRate = 16_000_000
        public var audio = false
        public var showTouches = true
        /// MediaFormat keys for the phone's encoder, e.g. "bitrate-mode:int=2".
        public var codecOptions = ""
        public init() {}
    }

    // All callbacks arrive on background threads.
    public var onSize: (Int, Int) -> Void = { _, _ in }
    public var onVideo: (_ sample: CMSampleBuffer, _ keyFrame: Bool) -> Void = { _, _ in }
    /// 48 kHz stereo signed 16-bit little-endian PCM.
    public var onAudio: (Data) -> Void = { _ in }
    public var onClipboard: (String) -> Void = { _ in }
    /// Every video packet as it arrives: the phone's capture time (µs, its own clock) and size.
    public var onPacket: (_ pts: UInt64, _ bytes: Int) -> Void = { _, _ in }
    /// Called exactly once. The error is nil if the session ended through `stop()`.
    public var onEnd: (Error?) -> Void = { _ in }

    private let adb: ADBClient
    private let serial: String
    private let server: Data
    private let config: Config

    private let lock = NSLock()
    private var sockets: [Socket] = []
    private var control: Socket?
    private var stopped = false
    private var log = ""
    private var serverExited = false
    private let writer = DispatchQueue(label: "mirrordesk.control", qos: .userInteractive)

    public init(adb: ADBClient, serial: String, server: Data, config: Config) {
        self.adb = adb; self.serial = serial; self.server = server; self.config = config
    }

    public func start() {
        spawn("video") { [self] in
            var failure: Error?
            do { try run() } catch { failure = error }
            let wasStopped = lock.withLock { stopped }
            let detail = lock.withLock { Self.errorLine(in: log) }
            stop()
            onEnd(wasStopped ? nil : detail.map { MirrorError($0) } ?? failure)
        }
    }

    public func stop() {
        let open = lock.withLock { () -> [Socket] in
            stopped = true
            defer { sockets = []; control = nil }
            return sockets
        }
        open.forEach { $0.shutdown() }
    }

    public func send(_ message: ControlMessage) {
        writer.async { [self] in
            guard let socket = lock.withLock({ control }) else { return }
            try? socket.write(message.encoded())
        }
    }

    // MARK: - Connection

    private func spawn(_ name: String, _ body: @escaping () -> Void) {
        let thread = Thread(block: body)
        thread.name = "mirrordesk.\(name).\(serial)"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Registers the socket so `stop()` can interrupt it.
    private func track(_ socket: Socket) throws -> Socket {
        let cancelled = lock.withLock { () -> Bool in
            if !stopped { sockets.append(socket) }
            return stopped
        }
        if cancelled { socket.shutdown(); throw MirrorError("Stopped") }
        return socket
    }

    private func run() throws {
        let scid = String(format: "%08x", UInt32.random(in: 1...0x7fff_ffff))
        // Unique per session: the server deletes its own file on startup.
        let path = "/data/local/tmp/mirrordesk-\(scid).jar"
        try adb.push(server, to: path, on: serial)

        let options = [
            "scid=\(scid)", "log_level=info", "tunnel_forward=true",
            "audio=\(config.audio)", "audio_codec=raw",
            "video_codec=\(config.codec.rawValue)", "video_bit_rate=\(config.bitRate)",
            "max_size=\(config.maxSize)", "max_fps=\(config.maxFPS)",
            "show_touches=\(config.showTouches)", "stay_awake=true",
            config.codecOptions.isEmpty ? "" : "video_codec_options=\(config.codecOptions)",
            // Never copy the phone's clipboard unless the user presses Cmd-C.
            "clipboard_autosync=false",
        ]
        let shell = try track(adb.open(
            "shell:CLASSPATH=\(path) app_process / com.genymobile.scrcpy.Server \(Wire.serverVersion) "
                + options.filter { !$0.isEmpty }.joined(separator: " "), on: serial))
        spawn("log") { [self] in
            while let chunk = shell.readSome(max: 4096) {
                lock.withLock { log = String((log + String(decoding: chunk, as: UTF8.self)).suffix(8192)) }
            }
            lock.withLock { serverExited = true }
        }

        let service = "localabstract:scrcpy_\(scid)"
        let video = try connect(service)
        let audio = config.audio ? try track(adb.open(service, on: serial)) : nil
        let control = try track(adb.open(service, on: serial))
        lock.withLock { if !stopped { self.control = control } }

        spawn("control") { [self] in try? readControl(control) }
        if let audio { spawn("audio") { [self] in try? readAudio(audio) } }
        _ = try video.read(64) // device name; adb already gave us the model
        try readVideo(video)
    }

    /// The server needs a moment to start listening, so retry until it does.
    private func connect(_ service: String) throws -> Socket {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            let (gone, cancelled) = lock.withLock { (serverExited, stopped) }
            if cancelled { throw MirrorError("Stopped") }
            if gone { throw MirrorError("The mirroring helper exited on the device") }
            if let socket = try? adb.open(service, on: serial) {
                let tracked = try track(socket)
                if (try? tracked.read(1)) != nil { return tracked } // dummy byte: really connected
            }
            usleep(30_000)
        }
        throw MirrorError("The device did not respond in time")
    }

    static func errorLine(in log: String) -> String? {
        log.split(whereSeparator: \.isNewline).last { $0.contains("ERROR:") }
            .map { String($0.components(separatedBy: "ERROR:").last!).trimmingCharacters(in: .whitespaces) }
    }

    // MARK: - Streams

    private static func u32(_ data: Data) -> UInt32 { data.reduce(0) { $0 << 8 | UInt32($1) } }

    private func readVideo(_ socket: Socket) throws {
        let id = Self.u32(try socket.read(4))
        guard id == config.codec.wireID else { throw MirrorError("The device could not start \(config.codec.rawValue) encoding") }
        var assembler = VideoAssembler(codec: config.codec)
        while true {
            switch Wire.VideoHeader(try socket.read(Wire.VideoHeader.length)) {
            case let .session(width, height):
                assembler = VideoAssembler(codec: config.codec)
                onSize(width, height)
            case let .media(isConfig, keyFrame, pts, size):
                guard size > 0, size <= Wire.maxPacketSize, let memory = malloc(size) else {
                    throw MirrorError("Corrupt video stream")
                }
                do { try socket.read(into: memory, count: size) } catch { free(memory); throw error }
                if !isConfig { onPacket(pts, size) }
                if let sample = try assembler.assemble(memory, count: size) { onVideo(sample, keyFrame) }
            }
        }
    }

    private func readAudio(_ socket: Socket) throws {
        guard Self.u32(try socket.read(4)) > 1 else { return } // 0/1: capture unavailable
        while true {
            let header = try socket.read(12)
            let size = Int(Self.u32(header.suffix(4)))
            guard size <= Wire.maxPacketSize else { return }
            let payload = try socket.read(size)
            if header[header.startIndex] & 0x40 == 0 { onAudio(payload) }
        }
    }

    private func readControl(_ socket: Socket) throws {
        while true {
            switch try socket.read(1).first {
            case 0:
                let size = Int(Self.u32(try socket.read(4)))
                guard size <= Wire.maxPacketSize else { return }
                onClipboard(String(decoding: try socket.read(size), as: UTF8.self))
            case 1: _ = try socket.read(8)
            case 2:
                _ = try socket.read(2)
                _ = try socket.read(Int(Self.u32(try socket.read(2))))
            default: return
            }
        }
    }
}

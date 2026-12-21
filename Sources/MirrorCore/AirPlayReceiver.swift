import CryptoKit
import Foundation
import os

let airPlayLog = Logger(subsystem: "com.shahiyan7.mirrordesk", category: "airplay")

/// Shows up in an iPhone's Screen Mirroring list, like an Apple TV, and receives its screen.
///
/// AirPlay is not a public protocol. This follows the open-source receivers RPiPlay and UxPlay:
/// legacy pairing, FairPlay key exchange, NTP timing and an encrypted H.264 stream. Several
/// iPhones can mirror at the same time, each on its own control connection. Video only.
public final class AirPlayReceiver: @unchecked Sendable {
    static let sourceVersion = "220.68"
    static let model = "AppleTV3,2"
    /// Screen mirroring, FairPlay and legacy pairing; no HLS video and no HEVC.
    static let features: UInt64 = 0x5A7F_FEE6
    /// The screen we claim to have. iPhones scale their picture to fit inside it.
    static let display = (width: 1920, height: 1080)

    public struct Peer: Sendable {
        /// Stable for the same iPhone across connections.
        public let id: String
        public let name: String
        /// Different for every mirroring stream, to tell a stale end from a current one.
        public let stream: UUID
        /// The iPhone's pairing key, proven in pair-verify. Unlike the name and device ID it
        /// sends, this can't be faked, so it's what "always allow this iPhone" remembers.
        public var key: String = ""
    }

    /// Called on a background thread when an iPhone starts mirroring. Return the handler for its
    /// video events; it is called on that stream's own thread.
    public var onMirrorStart: @Sendable (Peer) -> (@Sendable (AirPlayMirrorStream.Event) -> Void) = { _ in { _ in } }
    /// The iPhone stopped mirroring or went away.
    public var onMirrorEnd: @Sendable (Peer) -> Void = { _ in }

    /// Whether iPhones can see us: true once advertised, false if the network refused it.
    public var onAdvertised: @Sendable (Bool) -> Void = { _ in }

    public let name: String
    let identity: Curve25519.Signing.PrivateKey
    let deviceID: String // looks like a MAC address
    private let queue = DispatchQueue(label: "mirrordesk.airplay")
    private var listener: TCPListener?
    private var services: [BonjourService] = []
    private let sessionsLock = NSLock()
    private var sessions: [UUID: Socket] = [:] // control connection of each mirroring stream
    private var connections = 0
    /// Enough for a room full of iPhones; stops a flood of connections from exhausting threads.
    static let maxConnections = 12

    /// Ends one iPhone's mirroring, as if it had tapped Stop Mirroring.
    public func disconnect(stream: UUID) {
        sessionsLock.withLock { sessions.removeValue(forKey: stream) }?.shutdown()
    }

    func register(_ stream: UUID, socket: Socket?) {
        sessionsLock.withLock { sessions[stream] = socket }
    }

    public init(name: String, identity: Curve25519.Signing.PrivateKey, deviceID: [UInt8]) {
        self.name = name
        self.identity = identity
        self.deviceID = deviceID.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    var publicKeyHex: String { identity.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined() }
    var featuresText: String { String(format: "0x%X,0x%X", UInt32(Self.features & 0xFFFF_FFFF), UInt32(Self.features >> 32)) }

    var airPlayTXT: [(String, String)] {
        [("deviceid", deviceID), ("features", featuresText), ("flags", "0x4"), ("model", Self.model),
         ("pk", publicKeyHex), ("pi", "2e388006-13ba-4041-9a67-25dd4a43d536"), ("srcvers", Self.sourceVersion), ("vv", "2")]
    }

    var raopTXT: [(String, String)] {
        [("ch", "2"), ("cn", "0,1,2,3"), ("da", "true"), ("et", "0,3,5"), ("vv", "2"), ("ft", featuresText),
         ("am", Self.model), ("md", "0,1,2"), ("rhd", "5.6.0.0"), ("pw", "false"), ("sf", "0x4"), ("sr", "44100"),
         ("ss", "16"), ("sv", "false"), ("tp", "UDP"), ("txtvers", "1"), ("vs", Self.sourceVersion), ("vn", "65537"),
         ("pk", publicKeyHex)]
    }

    /// The control port, once started.
    public var port: UInt16? { listener?.port }

    public func start() throws {
        // Any free port: macOS's own AirPlay Receiver already holds 7000.
        let listener = try TCPListener()
        self.listener = listener
        let airPlay = try BonjourService(name: name, type: "_airplay._tcp", port: listener.port, txt: airPlayTXT, queue: queue)
        airPlay.onResult = { [weak self] ok in self?.onAdvertised(ok) }
        services = [
            airPlay,
            try BonjourService(name: deviceID.replacingOccurrences(of: ":", with: "") + "@" + name, type: "_raop._tcp",
                               port: listener.port, txt: raopTXT, queue: queue),
        ]
        let thread = Thread { [weak self] in
            while let socket = listener.accept() {
                guard let self else { return }
                let admitted = self.sessionsLock.withLock { () -> Bool in
                    guard self.connections < Self.maxConnections else { return false }
                    self.connections += 1
                    return true
                }
                guard admitted else { socket.shutdown(); continue }
                // iPhones send a heartbeat every couple of seconds; a silent connection is dead.
                socket.setReadTimeout(60)
                let session = AirPlaySession(receiver: self, socket: socket)
                let worker = Thread { [weak self] in
                    session.run()
                    self?.sessionsLock.withLock { self?.connections -= 1 }
                }
                worker.name = "mirrordesk.airplay.session"
                worker.start()
            }
        }
        thread.name = "mirrordesk.airplay.listen"
        thread.start()
    }

    public func stop() {
        listener?.close()
        listener = nil
        services = []
    }

    // MARK: - /info

    func info(qualifier: String?) -> [String: Any] {
        if qualifier == "txtAirPlay" { return ["txtAirPlay": Data(BonjourService.txtRecord(airPlayTXT))] }
        if qualifier == "txtRAOP" { return ["txtRAOP": Data(BonjourService.txtRecord(raopTXT))] }
        let latency: [String: Any] = ["audioType": "default", "inputLatencyMicros": 0, "outputLatencyMicros": false]
        let formats = 0x3FF_FFFC
        return [
            "deviceID": deviceID, "macAddress": deviceID, "pk": identity.publicKey.rawRepresentation,
            "features": NSNumber(value: Self.features), "name": name, "pi": "2e388006-13ba-4041-9a67-25dd4a43d536",
            "vv": 2, "statusFlags": 68, "keepAliveLowPower": true, "sourceVersion": Self.sourceVersion,
            "keepAliveSendStatsAsBody": true, "model": Self.model, "initialVolume": 0.0,
            "audioLatencies": [latency.merging(["type": 100]) { $1 }, latency.merging(["type": 101]) { $1 }],
            "audioFormats": [["type": 100, "audioInputFormats": formats, "audioOutputFormats": formats],
                             ["type": 101, "audioInputFormats": formats, "audioOutputFormats": formats]],
            "displays": [[
                "uuid": "e0ff8a27-6738-3d56-8a16-cc53aacee925", "widthPhysical": 0, "heightPhysical": 0,
                "width": Self.display.width, "height": Self.display.height,
                "widthPixels": Self.display.width, "heightPixels": Self.display.height,
                "rotation": false, "refreshRate": 1.0 / 60.0, "maxFPS": 60, "overscanned": false, "features": 14,
            ]],
        ]
    }
}

/// One iPhone's control connection. Runs on its own thread.
private final class AirPlaySession: @unchecked Sendable {
    private unowned let receiver: AirPlayReceiver
    private let socket: Socket
    private let pairing: LegacyPairing
    private var fairPlay = FairPlay()
    private var sessionKey: [UInt8]?
    private var peer: AirPlayReceiver.Peer
    private var timing: TimingReplier?
    private var mirror: MirrorConnection?
    private var audioSockets: [UDPSocket] = []

    init(receiver: AirPlayReceiver, socket: Socket) {
        self.receiver = receiver
        self.socket = socket
        pairing = LegacyPairing(identity: receiver.identity)
        let host = socket.peer?.host ?? UUID().uuidString
        peer = AirPlayReceiver.Peer(id: "airplay:" + host, name: "iPhone", stream: UUID())
    }

    func run() {
        var parser = RTSPParser()
        airPlayLog.info("connection from \(self.socket.peer?.host ?? "?", privacy: .public)")
        defer { endMirror(); timing?.stop(); airPlayLog.info("connection closed") }
        while let data = socket.readSome() {
            parser.append(data)
            do {
                while let request = try parser.next() {
                    let response = handle(request)
                    airPlayLog.info("\(request.method, privacy: .public) \(request.path, privacy: .public) (\(request.body.count) bytes) -> \(response.status)")
                    let protocolName = request.path.hasPrefix("/") && request.method == "GET" && request.headers["cseq"] == nil
                        ? "HTTP/1.1" : "RTSP/1.0"
                    try socket.write(response.encoded(cseq: request.cseq, protocolName: protocolName))
                    if request.method == "TEARDOWN" && mirror == nil && audioSockets.isEmpty { return }
                }
            } catch {
                airPlayLog.error("control connection: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
    }

    private func handle(_ request: RTSPRequest) -> RTSPResponse {
        var response = RTSPResponse()
        switch (request.method, request.path) {
        case ("GET", "/info"):
            var qualifier: String?
            if let plist = Self.plist(request.body), let list = plist["qualifier"] as? [String] { qualifier = list.first }
            response.set(body: Self.binary(receiver.info(qualifier: qualifier)), type: "application/x-apple-binary-plist")
        case ("POST", "/pair-setup"):
            guard let reply = pairing.setup(request.body) else { return RTSPResponse(status: 400) }
            response.set(body: reply, type: "application/octet-stream")
        case ("POST", "/pair-verify"):
            guard let reply = pairing.verify(request.body) else { return RTSPResponse(status: 470) }
            response.set(body: reply, type: "application/octet-stream")
        case ("POST", "/fp-setup"):
            guard let reply = fairPlay.respond(request.body) else { return RTSPResponse(status: 400) }
            response.set(body: reply, type: "application/octet-stream")
        case ("SETUP", _):
            guard let plist = Self.plist(request.body) else { return RTSPResponse(status: 400) }
            guard let reply = setup(plist) else { return RTSPResponse(status: 400) }
            response.set(body: Self.binary(reply), type: "application/x-apple-binary-plist")
        case ("GET_PARAMETER", _):
            response.set(body: Array("volume: 0.000000\r\n".utf8), type: "text/parameters")
        case ("RECORD", _):
            response.headers = [("Audio-Latency", "11025"), ("Audio-Jack-Status", "connected; type=analog")]
        case ("TEARDOWN", _):
            teardown(Self.plist(request.body))
        case ("OPTIONS", _):
            response.headers = [("Public", "SETUP, RECORD, PAUSE, FLUSH, TEARDOWN, OPTIONS, GET_PARAMETER, SET_PARAMETER, POST, GET")]
        default:
            break // SET_PARAMETER, FLUSH, /feedback heartbeats, /audioMode...: just acknowledge
        }
        return response
    }

    private func setup(_ plist: [String: Any]) -> [String: Any]? {
        var reply: [String: Any] = [:]
        if let ekey = plist["ekey"] as? Data {
            // Only after pair-verify: it binds the stream key to a proven identity.
            guard let key = pairing.verifiedIdentity else {
                airPlayLog.error("SETUP before pair-verify")
                return nil
            }
            guard let fpKey = fairPlay.decryptKey(Array(ekey)) else {
                airPlayLog.error("SETUP: ekey of \(ekey.count) bytes before FairPlay finished")
                return nil
            }
            sessionKey = AirPlayKeys.sessionKey(fairPlayKey: fpKey, sharedSecret: pairing.sharedSecret)
            let name = plist["name"] as? String ?? plist["model"] as? String ?? "iPhone"
            let id = (plist["deviceID"] as? String).map { "airplay:" + $0 } ?? peer.id
            peer = AirPlayReceiver.Peer(id: id, name: String(name.prefix(64)), stream: UUID(), key: key)
            timing?.stop()
            timing = nil
            if var address = socket.peer, let port = (plist["timingPort"] as? NSNumber)?.uint16Value, port > 0 {
                address.port = port
                timing = try? TimingReplier(client: address)
            }
            reply["timingPort"] = Int(timing?.port ?? 0)
            reply["eventPort"] = 0
        }
        if let streams = plist["streams"] as? [[String: Any]] {
            var replies: [[String: Any]] = []
            for stream in streams {
                switch (stream["type"] as? NSNumber)?.intValue {
                case 110:
                    guard let sessionKey, let id = stream["streamConnectionID"] as? NSNumber else { return nil }
                    endMirror()
                    let keys = AirPlayKeys.videoKeys(sessionKey: sessionKey, streamConnectionID: id.uint64Value)
                    guard let mirror = try? MirrorConnection(key: keys.key, iv: keys.iv, from: socket.peer?.host) else { return nil }
                    self.mirror = mirror
                    let streamPeer = AirPlayReceiver.Peer(id: peer.id, name: peer.name, stream: UUID(), key: peer.key)
                    let receiver = receiver
                    receiver.register(streamPeer.stream, socket: socket)
                    mirror.start(handler: receiver.onMirrorStart(streamPeer)) {
                        receiver.register(streamPeer.stream, socket: nil)
                        receiver.onMirrorEnd(streamPeer)
                    }
                    replies.append(["type": 110, "dataPort": Int(mirror.port)])
                case 96:
                    // Audio. Not played yet: take the packets and drop them.
                    guard let data = try? UDPSocket(), let control = try? UDPSocket() else { return nil }
                    audioSockets = [data, control]
                    replies.append(["type": 96, "dataPort": Int(data.port), "controlPort": Int(control.port)])
                default:
                    airPlayLog.error("SETUP: unsupported stream type \(String(describing: stream["type"]), privacy: .public)")
                    return nil
                }
            }
            reply["streams"] = replies
        }
        return reply
    }

    private func teardown(_ plist: [String: Any]?) {
        let types = (plist?["streams"] as? [[String: Any]])?.compactMap { ($0["type"] as? NSNumber)?.intValue }
        if types == nil || types!.contains(110) { endMirror() }
        if types == nil || types!.contains(96) { audioSockets = [] }
    }

    private func endMirror() {
        guard let mirror else { return }
        self.mirror = nil
        mirror.stop()
    }

    static func plist(_ body: [UInt8]) -> [String: Any]? {
        guard !body.isEmpty else { return nil }
        return (try? PropertyListSerialization.propertyList(from: Data(body), format: nil)) as? [String: Any]
    }

    static func binary(_ value: [String: Any]) -> [UInt8] {
        Array((try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)) ?? Data())
    }
}

/// The TCP port the screen video arrives on. One connection, decoded on its own thread.
private final class MirrorConnection: @unchecked Sendable {
    private let listener: TCPListener
    private let stream: AirPlayMirrorStream
    private let lock = NSLock()
    private var socket: Socket?
    private var stopped = false
    private let host: String?
    var port: UInt16 { listener.port }

    /// `host`: only the iPhone on the control connection may send the video.
    init(key: [UInt8], iv: [UInt8], from host: String?) throws {
        listener = try TCPListener()
        stream = AirPlayMirrorStream(key: key, iv: iv)
        self.host = host
    }

    func start(handler: @escaping @Sendable (AirPlayMirrorStream.Event) -> Void, onEnd: @escaping @Sendable () -> Void) {
        let thread = Thread { [self] in
            defer { onEnd() }
            var accepted: Socket?
            while let candidate = listener.accept() {
                if host == nil || candidate.peer?.host == host { accepted = candidate; break }
                candidate.shutdown() // someone else on the network
            }
            listener.close()
            guard let socket = accepted else { return }
            socket.setReadTimeout(30)
            let proceed = lock.withLock { () -> Bool in
                if stopped { return false }
                self.socket = socket
                return true
            }
            guard proceed else { return }
            airPlayLog.info("video connected")
            var frames = 0
            while let data = socket.readSome(max: 256 * 1024) {
                let events: [AirPlayMirrorStream.Event]
                do { events = try stream.consume(data) } catch {
                    airPlayLog.error("video: \(error.localizedDescription, privacy: .public)")
                    return
                }
                for event in events {
                    switch event {
                    case .format(_, let size): airPlayLog.info("video format \(Int(size.width))x\(Int(size.height))")
                    case .frame:
                        frames += 1
                        if frames == 1 || frames % 600 == 0 { airPlayLog.info("video frames: \(frames), damaged: \(self.stream.damagedFrames)") }
                    }
                    handler(event)
                }
            }
            airPlayLog.info("video ended after \(frames) frames, \(self.stream.damagedFrames) damaged")
        }
        thread.name = "mirrordesk.airplay.video"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        lock.withLock {
            stopped = true
            socket?.shutdown()
        }
        listener.close()
    }
}

/// Answers the sender's clock queries, and asks it the time every few seconds, as an Apple TV
/// does. Mirroring stalls without this.
private final class TimingReplier: @unchecked Sendable {
    private let udp: UDPSocket
    private let client: SocketAddress
    private let lock = NSLock()
    private var running = true
    var port: UInt16 { udp.port }

    init(client: SocketAddress) throws {
        udp = try UDPSocket()
        self.client = client
        let thread = Thread { [self] in loop() }
        thread.name = "mirrordesk.airplay.timing"
        thread.start()
    }

    func stop() { lock.withLock { running = false } }
    private var isRunning: Bool { lock.withLock { running } }

    private func loop() {
        var lastQuery = Date.distantPast
        while isRunning {
            if Date().timeIntervalSince(lastQuery) >= 3 {
                lastQuery = Date()
                var query: [UInt8] = [0x80, 0xD2, 0x00, 0x07] + [UInt8](repeating: 0, count: 28)
                Self.put(Self.now(), into: &query, at: 24)
                udp.send(query, to: client)
            }
            // Only the iPhone gets answers: never a reflector for spoofed traffic.
            guard let (packet, sender) = udp.receive(), sender.host == client.host,
                  packet.count >= 32, packet[1] & 0x7F == 0x52 else { continue }
            // A query from the sender (0xD2): answer with origin = its transmit time.
            var reply: [UInt8] = [0x80, 0xD3, 0x00, 0x07] + [UInt8](repeating: 0, count: 28)
            reply[8..<16] = packet[24..<32]
            let now = Self.now()
            Self.put(now, into: &reply, at: 16)
            Self.put(now, into: &reply, at: 24)
            udp.send(reply, to: sender)
        }
    }

    /// NTP time: seconds since 1900 in the high 32 bits, fraction in the low 32.
    private static func now() -> UInt64 {
        let seconds = Date().timeIntervalSince1970 + 2_208_988_800
        let whole = UInt64(seconds)
        return whole << 32 | UInt64((seconds - Double(whole)) * 4_294_967_296)
    }

    private static func put(_ value: UInt64, into bytes: inout [UInt8], at offset: Int) {
        for i in 0..<8 { bytes[offset + i] = UInt8(truncatingIfNeeded: value >> (56 - 8 * UInt64(i))) }
    }
}

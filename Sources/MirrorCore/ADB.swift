import Foundation

public struct ADBDevice: Equatable, Sendable {
    public let serial: String
    /// "device" when usable; otherwise "unauthorized", "offline", ...
    public let state: String
    public let model: String?

    public var isReady: Bool { state == "device" }

    /// Parses the payload of `host:track-devices-l`.
    public static func parseList(_ text: String) -> [ADBDevice] {
        text.split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2 else { return nil }
            let model = fields.first { $0.hasPrefix("model:") }
                .map { $0.dropFirst(6).replacingOccurrences(of: "_", with: " ") }
            return ADBDevice(serial: String(fields[0]), state: String(fields[1]), model: model)
        }
    }

    /// How the phone is attached. USB is the steadiest, then adb's own Wi-Fi discovery, then a
    /// typed address.
    public var link: Int {
        if serial.hasPrefix("adb-") && serial.contains("._adb-tls-connect.") { return 1 }
        if serial.contains(":") { return 2 }
        return 0
    }

    /// One entry per phone. The same phone can be reachable several ways at once (USB and Wi-Fi,
    /// or Wi-Fi twice when adb and we both connected). `hardware` maps a transport serial to the
    /// phone's own serial number (ro.serialno), known only for ready transports.
    public static func onePerPhone(_ list: [ADBDevice], hardware: [String: String]) -> [ADBDevice] {
        var best: [String: ADBDevice] = [:]
        for device in list where device.isReady {
            guard let id = hardware[device.serial] else { continue }
            if let current = best[id], current.link <= device.link { continue }
            best[id] = device
        }
        let kept = Set(best.values.map(\.serial))
        let covered = Set(best.keys)
        return list.filter { device in
            if kept.contains(device.serial) { return true }
            if let id = hardware[device.serial], covered.contains(id) { return false } // a duplicate
            return !device.isReady || hardware[device.serial] == nil
        }
    }
}

/// Speaks the adb *server* protocol directly, so nothing is spawned per operation
/// and device changes are pushed to us instead of polled.
public struct ADBClient: Sendable {
    public let port: UInt16
    public init(port: UInt16 = 5037) { self.port = port }

    // MARK: Server lifecycle

    public static func findExecutable() -> URL? {
        let env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        var candidates: [String] = []
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let root = env[key] { candidates.append("\(root)/platform-tools/adb") }
        }
        candidates += ["\(home)/Library/Android/sdk/platform-tools/adb",
                       "/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
        candidates += (env["PATH"] ?? "").split(separator: ":").map { "\($0)/adb" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    public func ensureServer() throws {
        if (try? Socket(localPort: port)) != nil { return }
        guard let adb = Self.findExecutable() else {
            throw MirrorError("adb not found. Install Android platform-tools (brew install android-platform-tools).")
        }
        let process = Process()
        process.executableURL = adb
        process.arguments = ["-P", "\(port)", "start-server"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw MirrorError("adb server failed to start") }
    }

    // MARK: Requests

    private func send(_ request: String, on socket: Socket) throws {
        let body = Data(request.utf8)
        try socket.write(Data(String(format: "%04x", body.count).utf8) + body)
        let status = String(decoding: try socket.read(4), as: UTF8.self)
        if status == "OKAY" { return }
        let reason = (try? readString(socket)) ?? "unknown error"
        throw MirrorError("adb: \(reason)")
    }

    private func readString(_ socket: Socket) throws -> String {
        let hex = String(decoding: try socket.read(4), as: UTF8.self)
        guard let count = Int(hex, radix: 16) else { throw MirrorError("adb: malformed reply") }
        return String(decoding: try socket.read(count), as: UTF8.self)
    }

    /// Runs a host command that returns a message, e.g. `host:connect:<ip>:<port>`.
    public func query(_ request: String) throws -> String {
        let socket = try Socket(localPort: port)
        try send(request, on: socket)
        return try readString(socket)
    }

    /// Opens a service on the device (`shell:`, `sync:`, `localabstract:`...).
    /// The returned socket is wired straight to it.
    public func open(_ service: String, on serial: String) throws -> Socket {
        let socket = try Socket(localPort: port)
        try send("host:transport:\(serial)", on: socket)
        try send(service, on: socket)
        return socket
    }

    /// Blocks, calling `handler` on every change, until the adb server goes away.
    public func trackDevices(_ handler: ([ADBDevice]) -> Void) throws {
        let socket = try Socket(localPort: port)
        try send("host:track-devices-l", on: socket)
        while true { handler(ADBDevice.parseList(try readString(socket))) }
    }

    /// Writes a file on the device using the adb sync protocol.
    public func push(_ data: Data, to path: String, on serial: String) throws {
        let socket = try open("sync:", on: serial)
        func header(_ id: String, _ value: Int) -> Data {
            var little = UInt32(value).littleEndian
            return Data(id.utf8) + Data(bytes: &little, count: 4)
        }
        let target = Data("\(path),\(0o100644)".utf8)
        try socket.write(header("SEND", target.count) + target)
        var offset = 0
        while offset < data.count {
            let end = min(offset + 65536, data.count)
            try socket.write(header("DATA", end - offset) + data.subdata(in: offset..<end))
            offset = end
        }
        try socket.write(header("DONE", Int(Date().timeIntervalSince1970)))
        let status = String(decoding: try socket.read(4), as: UTF8.self)
        guard status == "OKAY" else { throw MirrorError("Could not copy the helper to the device") }
    }
}

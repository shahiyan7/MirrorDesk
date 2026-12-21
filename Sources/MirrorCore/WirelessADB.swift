import Foundation

/// Android over Wi-Fi without typing addresses (Android 11+ "Wireless debugging").
///
/// - Pairing: the Mac shows a QR code `WIFI:T:ADB;S:<name>;P:<password>;;`. The phone scans it
///   and advertises `_adb-tls-pairing._tcp` under that name; we find it and run adb's pair.
/// - Connecting: every paired phone with Wireless debugging on advertises `_adb-tls-connect._tcp`.
///   adb usually connects to those by itself; if it hasn't after a few seconds, we do.
public final class WirelessADB: @unchecked Sendable {
    public struct PairingCode: Sendable {
        public let name: String
        public let password: String
        public var qrText: String { "WIFI:T:ADB;S:\(name);P:\(password);;" }

        public static func random() -> PairingCode {
            let letters = Array("abcdefghijkmnpqrstuvwxyz23456789")
            func pick(_ n: Int) -> String { String((0..<n).map { _ in letters.randomElement()! }) }
            return PairingCode(name: "mirrordesk-" + pick(8), password: pick(10))
        }
    }

    private let adb: ADBClient
    private let queue = DispatchQueue(label: "mirrordesk.wifi-adb") // all state below
    private let work = DispatchQueue(label: "mirrordesk.wifi-adb.work") // blocking adb calls
    private var connectBrowser: BonjourBrowser?
    private var pairingBrowser: BonjourBrowser?
    private var phones: [String: BonjourBrowser.Found] = [:] // connect services by name
    private var pairedHost: String?
    private var onPaired: (@Sendable (Result<String, Error>) -> Void)?

    public init(adb: ADBClient) { self.adb = adb }

    public func start() {
        queue.async { [self] in
            let browser = BonjourBrowser(type: "_adb-tls-connect._tcp", queue: queue)
            browser.onFound = { [weak self] phone in self?.found(phone) }
            browser.onLost = { [weak self] name in self?.phones[name] = nil }
            try? browser.start()
            connectBrowser = browser
        }
    }

    /// Waits for a phone to scan `code`, then pairs and connects it. `done` gets the phone's address
    /// on the main queue.
    public func pair(_ code: PairingCode, done: @escaping @Sendable (Result<String, Error>) -> Void) {
        queue.async { [self] in
            cancelLocked()
            onPaired = done
            let browser = BonjourBrowser(type: "_adb-tls-pairing._tcp", queue: queue)
            browser.onFound = { [weak self] service in
                guard service.name == code.name else { return }
                self?.pairingFound(service, code: code)
            }
            do {
                try browser.start()
                pairingBrowser = browser
            } catch {
                finish(.failure(error))
            }
        }
    }

    public func cancelPairing() { queue.async { [self] in cancelLocked() } }

    private func cancelLocked() {
        pairingBrowser?.stop()
        pairingBrowser = nil
        onPaired = nil
        pairedHost = nil
    }

    private func pairingFound(_ service: BonjourBrowser.Found, code: PairingCode) {
        pairingBrowser?.stop()
        pairingBrowser = nil
        let adb = adb
        work.async { [weak self] in
            do {
                try adb.ensureServer()
                let reply = try adb.query("host:pair:\(code.password):\(service.address)")
                guard reply.hasPrefix("Successfully paired") else { throw MirrorError(reply) }
                self?.queue.async {
                    guard let self else { return }
                    self.pairedHost = service.host
                    // The phone may already be advertising its connect service.
                    if let phone = self.phones.values.first(where: { $0.host == service.host }) { self.found(phone) }
                }
            } catch {
                self?.queue.async { self?.finish(.failure(error)) }
            }
        }
    }

    private func found(_ phone: BonjourBrowser.Found) {
        phones[phone.name] = phone
        let justPaired = phone.host == pairedHost
        let adb = adb
        // Give adb's own discovery a moment so the same phone isn't connected twice.
        work.asyncAfter(deadline: .now() + 6) { [weak self] in
            var result: Result<String, Error> = .success(phone.address)
            do {
                try adb.ensureServer()
                let list = ADBDevice.parseList(try adb.query("host:devices"))
                // adb names phones it found itself after their service ("adb-<serial>-<id>").
                let already = list.contains { $0.serial == phone.address || $0.serial.hasPrefix(phone.name) || $0.serial.hasPrefix("adb-") && $0.serial.contains(phone.name) }
                if !already {
                    let reply = try adb.query("host:connect:\(phone.address)")
                    if !reply.hasPrefix("connected") && !reply.hasPrefix("already connected") { throw MirrorError(reply) }
                }
            } catch {
                result = .failure(error)
            }
            guard justPaired else { return } // a phone this Mac never paired with: ignore quietly
            self?.queue.async { self?.finish(result) }
        }
    }

    private func finish(_ result: Result<String, Error>) {
        guard let done = onPaired else { return }
        onPaired = nil
        pairedHost = nil
        DispatchQueue.main.async { done(result) }
    }
}

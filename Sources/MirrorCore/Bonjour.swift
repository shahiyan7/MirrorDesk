import dnssd
import Foundation

/// Advertises a service on the local network until released.
public final class BonjourService: @unchecked Sendable {
    private var ref: DNSServiceRef?
    /// Called on `queue` once the network has the service (true) or refused it (false). macOS holds
    /// the answer back until the user decides on local network access.
    public var onResult: @Sendable (Bool) -> Void = { _ in }

    /// `txt` pairs become the TXT record, in order.
    public init(name: String, type: String, port: UInt16, txt: [(String, String)], queue: DispatchQueue) throws {
        let record = Self.txtRecord(txt)
        let context = Unmanaged.passUnretained(self).toOpaque() // `ref` dies with self, so callbacks can't outlive it
        let status = record.withUnsafeBytes { bytes in
            DNSServiceRegister(&ref, 0, 0, name, type, nil, nil, port.bigEndian, UInt16(bytes.count), bytes.baseAddress,
                               { _, _, error, name, type, _, context in
                if let context { Unmanaged<BonjourService>.fromOpaque(context).takeUnretainedValue().onResult(error == kDNSServiceErr_NoError) }
                // Asynchronous failures (e.g. local network access denied) only show up here.
                let service = name.map { String(cString: $0) } ?? "?", kind = type.map { String(cString: $0) } ?? "?"
                if error == kDNSServiceErr_NoError { NSLog("MirrorDesk: advertising %@ as %@", kind, service) }
                else { NSLog("MirrorDesk: advertising %@ failed (%d)", kind, error) }
            }, context)
        }
        guard status == kDNSServiceErr_NoError, let ref else { throw MirrorError("Cannot advertise \(type) (\(status))") }
        DNSServiceSetDispatchQueue(ref, queue)
    }

    deinit { if let ref { DNSServiceRefDeallocate(ref) } }

    public static func txtRecord(_ pairs: [(String, String)]) -> [UInt8] {
        var out: [UInt8] = []
        for (key, value) in pairs {
            let entry = Array("\(key)=\(value)".utf8.prefix(255))
            out.append(UInt8(entry.count))
            out += entry
        }
        return out
    }
}

/// Finds services of one type on the local network and resolves each to an IPv4 address.
/// Callbacks arrive on `queue`.
public final class BonjourBrowser: @unchecked Sendable {
    public struct Found: Hashable, Sendable {
        public let name: String
        public let host: String // IPv4, numeric
        public let port: UInt16
        public var address: String { "\(host):\(port)" }
    }

    public var onFound: @Sendable (Found) -> Void = { _ in }
    public var onLost: @Sendable (String) -> Void = { _ in }

    private let type: String
    private let queue: DispatchQueue
    private var browseRef: DNSServiceRef?
    private var pending: [DNSServiceRef] = [] // resolutions in flight; touched only on `queue`

    public init(type: String, queue: DispatchQueue) { self.type = type; self.queue = queue }

    deinit { stop() }

    public func start() throws {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = DNSServiceBrowse(&browseRef, 0, 0, type, nil, { _, flags, interface, error, name, type, domain, context in
            guard error == kDNSServiceErr_NoError, let context, let name, let type, let domain else { return }
            let browser = Unmanaged<BonjourBrowser>.fromOpaque(context).takeUnretainedValue()
            let service = String(cString: name)
            if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 {
                browser.resolve(service, type: String(cString: type), domain: String(cString: domain), interface: interface)
            } else {
                browser.onLost(service)
            }
        }, context)
        guard status == kDNSServiceErr_NoError, let browseRef else { throw MirrorError("Cannot search for \(type) (\(status))") }
        DNSServiceSetDispatchQueue(browseRef, queue)
    }

    /// Call on `queue`.
    public func stop() {
        if let browseRef { DNSServiceRefDeallocate(browseRef) }
        browseRef = nil
        pending.forEach { DNSServiceRefDeallocate($0) }
        pending = []
    }

    private final class Resolution {
        weak var browser: BonjourBrowser?
        let name: String
        var port: UInt16 = 0
        var ref: DNSServiceRef?
        init(browser: BonjourBrowser, name: String) { self.browser = browser; self.name = name }
    }

    private func resolve(_ name: String, type: String, domain: String, interface: UInt32) {
        let resolution = Resolution(browser: self, name: name)
        let context = Unmanaged.passRetained(resolution).toOpaque() // released when it finishes
        var ref: DNSServiceRef?
        let status = DNSServiceResolve(&ref, 0, interface, name, type, domain, { ref, _, interface, error, _, host, port, _, _, context in
            guard let context else { return }
            let resolution = Unmanaged<Resolution>.fromOpaque(context).takeUnretainedValue()
            resolution.browser?.finish(ref)
            guard error == kDNSServiceErr_NoError, let host, let browser = resolution.browser else {
                Unmanaged<Resolution>.fromOpaque(context).release()
                return
            }
            resolution.port = UInt16(bigEndian: port)
            browser.lookUp(String(cString: host), interface: interface, context: context)
        }, context)
        guard status == kDNSServiceErr_NoError, let ref else { Unmanaged<Resolution>.fromOpaque(context).release(); return }
        pending.append(ref)
        DNSServiceSetDispatchQueue(ref, queue)
    }

    private func lookUp(_ host: String, interface: UInt32, context: UnsafeMutableRawPointer) {
        var ref: DNSServiceRef?
        let status = DNSServiceGetAddrInfo(&ref, 0, interface, DNSServiceProtocol(kDNSServiceProtocol_IPv4), host,
                                           { ref, flags, _, error, _, address, _, context in
            guard let context else { return }
            let resolution = Unmanaged<Resolution>.fromOpaque(context).takeUnretainedValue()
            guard let browser = resolution.browser else { return }
            browser.finish(ref)
            defer { Unmanaged<Resolution>.fromOpaque(context).release() }
            guard error == kDNSServiceErr_NoError, let address, Int32(address.pointee.sa_family) == AF_INET else { return }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { v4 in
                var addr = v4.pointee.sin_addr
                inet_ntop(AF_INET, &addr, &text, socklen_t(text.count))
            }
            browser.onFound(Found(name: resolution.name, host: String(cString: text), port: resolution.port))
        }, context)
        guard status == kDNSServiceErr_NoError, let ref else { Unmanaged<Resolution>.fromOpaque(context).release(); return }
        pending.append(ref)
        DNSServiceSetDispatchQueue(ref, queue)
    }

    /// One answer is enough: stop the query.
    private func finish(_ ref: DNSServiceRef?) {
        guard let ref, let index = pending.firstIndex(of: ref) else { return }
        pending.remove(at: index)
        DNSServiceRefDeallocate(ref)
    }
}

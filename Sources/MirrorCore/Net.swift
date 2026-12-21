import Darwin
import Foundation

/// An IPv4 or IPv6 address and port.
public struct SocketAddress: @unchecked Sendable {
    var storage: sockaddr_storage

    init(_ storage: sockaddr_storage) { self.storage = storage }

    public var port: UInt16 {
        get {
            withUnsafePointer(to: storage) { p in
                p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
            }
        }
        set {
            // sin_port and sin6_port sit at the same offset.
            withUnsafeMutablePointer(to: &storage) { p in
                p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port = newValue.bigEndian }
            }
        }
    }

    /// Numeric host, without the IPv4-in-IPv6 prefix.
    public var host: String {
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let count = buffer.count
        withPointer { addr, len in _ = getnameinfo(addr, len, &buffer, socklen_t(count), nil, 0, NI_NUMERICHOST) }
        let text = String(cString: buffer)
        return text.hasPrefix("::ffff:") ? String(text.dropFirst(7)) : text
    }

    func withPointer<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        let copy = storage, len = socklen_t(storage.ss_len)
        return withUnsafePointer(to: copy) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, len) }
        }
    }
}

private func makeSocket(_ type: Int32) throws -> Int32 {
    let fd = socket(AF_INET6, type, 0)
    guard fd >= 0 else { throw MirrorError("socket() failed: \(String(cString: strerror(errno)))") }
    var off: Int32 = 0, on: Int32 = 1
    let len = socklen_t(MemoryLayout<Int32>.size)
    setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, len) // also accept IPv4
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, len)
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, len)
    return fd
}

/// Binds to every interface; port 0 picks a free one. Returns the bound port.
private func bind(_ fd: Int32, port: UInt16) throws -> UInt16 {
    var addr = sockaddr_in6()
    addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    addr.sin6_family = sa_family_t(AF_INET6)
    addr.sin6_port = port.bigEndian
    addr.sin6_addr = in6addr_any
    var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
    let bound = withUnsafeMutablePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0
        }
    }
    guard bound else {
        let reason = String(cString: strerror(errno))
        close(fd)
        throw MirrorError("Cannot open a network port: \(reason)")
    }
    return UInt16(bigEndian: addr.sin6_port)
}

/// Accepts TCP connections from the network, IPv4 and IPv6.
public final class TCPListener: @unchecked Sendable {
    public let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var closed = false

    public init(port: UInt16 = 0) throws {
        fd = try makeSocket(SOCK_STREAM)
        self.port = try bind(fd, port: port)
        guard listen(fd, 8) == 0 else { Darwin.close(fd); throw MirrorError("listen() failed") }
    }

    deinit { Darwin.close(fd) }

    /// Blocks until a client connects. Returns nil once `close()` was called.
    public func accept() -> Socket? {
        var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while !isClosed {
            guard poll(&poller, 1, 250) > 0 else { continue }
            let client = Darwin.accept(fd, nil, nil)
            if client >= 0 { return Socket(descriptor: client) }
        }
        return nil
    }

    public func close() { lock.withLock { closed = true } }
    private var isClosed: Bool { lock.withLock { closed } }
}

/// A UDP socket bound to a free port on every interface.
public final class UDPSocket: @unchecked Sendable {
    public let port: UInt16
    private let fd: Int32

    public init() throws {
        fd = try makeSocket(SOCK_DGRAM)
        port = try bind(fd, port: 0)
        var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { Darwin.close(fd) }

    public func send(_ data: [UInt8], to address: SocketAddress) {
        var target = address
        // An IPv4 peer seen through the IPv6 listener is already in mapped form; a plain
        // IPv4 address has to be mapped to go out of this IPv6 socket.
        if Int32(target.storage.ss_family) == AF_INET { target = target.mappedToIPv6() }
        target.withPointer { addr, len in
            _ = data.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, addr, len) }
        }
    }

    /// Waits up to 250 ms. Returns the datagram and its sender.
    public func receive() -> ([UInt8], SocketAddress)? {
        var buffer = [UInt8](repeating: 0, count: 2048)
        var storage = sockaddr_storage(), len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let n = withUnsafeMutablePointer(to: &storage) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
                buffer.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, $0.count, 0, addr, &len) }
            }
        }
        return n > 0 ? (Array(buffer.prefix(n)), SocketAddress(storage)) : nil
    }
}

extension SocketAddress {
    func mappedToIPv6() -> SocketAddress {
        let v4 = withUnsafePointer(to: storage) { $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee } }
        var v6 = sockaddr_in6()
        v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        v6.sin6_family = sa_family_t(AF_INET6)
        v6.sin6_port = v4.sin_port
        withUnsafeMutableBytes(of: &v6.sin6_addr) { bytes in
            bytes[10] = 0xff; bytes[11] = 0xff
            withUnsafeBytes(of: v4.sin_addr) { for i in 0..<4 { bytes[12 + i] = $0[i] } }
        }
        var out = sockaddr_storage()
        withUnsafeMutableBytes(of: &out) { dst in withUnsafeBytes(of: v6) { dst.copyMemory(from: $0) } }
        return SocketAddress(out)
    }
}

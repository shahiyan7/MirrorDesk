import Darwin
import Foundation

public struct MirrorError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Blocking TCP socket.
///
/// Only `shutdown()` may be called from another thread; it unblocks pending reads.
/// The descriptor itself is closed in `deinit`, so it can never be reused by the
/// kernel while a reader is still blocked on it.
public final class Socket: @unchecked Sendable {
    private let fd: Int32

    public init(localPort port: UInt16) throws {
        fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MirrorError("socket() failed: \(String(cString: strerror(errno)))") }
        var on: Int32 = 1
        let len = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, len)
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, len)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            let reason = String(cString: strerror(errno))
            Darwin.close(fd)
            throw MirrorError("Cannot reach localhost:\(port): \(reason)")
        }
    }

    /// Takes ownership of a connected descriptor, e.g. one from `TCPListener.accept()`.
    public init(descriptor: Int32) {
        fd = descriptor
        var on: Int32 = 1
        let len = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, len)
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, len)
    }

    deinit { Darwin.close(fd) }

    /// The other end's address.
    public var peer: SocketAddress? {
        var storage = sockaddr_storage(), len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let ok = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &len) == 0 }
        }
        return ok ? SocketAddress(storage) : nil
    }

    /// Reads give up (and `readSome` returns nil) after this long without data.
    public func setReadTimeout(_ seconds: Int) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    public func shutdown() { _ = Darwin.shutdown(fd, SHUT_RDWR) }

    public func read(into buffer: UnsafeMutableRawPointer, count: Int) throws {
        var done = 0
        while done < count {
            let n = Darwin.recv(fd, buffer + done, count - done, MSG_WAITALL)
            if n > 0 { done += n }
            else if n < 0 && errno == EINTR { continue }
            else { throw MirrorError("Connection closed") }
        }
    }

    public func read(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { try read(into: $0.baseAddress!, count: count) }
        return data
    }

    /// Returns nil at end of stream.
    public func readSome(max: Int = 65536) -> Data? {
        var data = Data(count: max)
        while true {
            let n = data.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, max, 0) }
            if n < 0 && errno == EINTR { continue }
            return n > 0 ? data.prefix(n) : nil
        }
    }

    public func readToEnd() -> Data {
        var out = Data()
        while let chunk = readSome() { out.append(chunk) }
        return out
    }

    public func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + done, raw.count - done, 0)
                if n > 0 { done += n }
                else if n < 0 && errno == EINTR { continue }
                else { throw MirrorError("Connection closed") }
            }
        }
    }
}

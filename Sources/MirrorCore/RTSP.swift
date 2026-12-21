import Foundation

/// One request on an AirPlay control connection (RTSP/1.0 or HTTP/1.1 framing).
public struct RTSPRequest: Equatable {
    public var method: String
    public var path: String
    public var headers: [String: String] // keys lowercased
    public var body: [UInt8]

    public var cseq: String? { headers["cseq"] }
}

/// Splits a byte stream into requests. Feed it whatever arrives; pull complete requests out.
public struct RTSPParser {
    private var buffer: [UInt8] = []
    public init() {}

    public mutating func append(_ data: Data) { buffer.append(contentsOf: data) }

    /// Returns nil until a whole request has arrived. Throws on garbage.
    public mutating func next() throws -> RTSPRequest? {
        guard let end = headerEnd() else {
            if buffer.count > 64 * 1024 { throw MirrorError("Request header too long") }
            return nil
        }
        guard let head = String(bytes: buffer[..<end], encoding: .utf8) else { throw MirrorError("Bad request header") }
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ")
        guard start.count >= 2 else { throw MirrorError("Bad request line") }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        // Real AirPlay bodies are a few KB at most.
        guard length >= 0, length <= 1024 * 1024 else { throw MirrorError("Bad content length") }
        let bodyStart = end + 4
        guard buffer.count >= bodyStart + length else { return nil }
        let body = Array(buffer[bodyStart..<bodyStart + length])
        buffer.removeFirst(bodyStart + length)
        return RTSPRequest(method: String(start[0]), path: String(start[1]), headers: headers, body: body)
    }

    private func headerEnd() -> Int? {
        guard buffer.count >= 4 else { return nil }
        for i in 0...(buffer.count - 4) where buffer[i] == 13 && buffer[i + 1] == 10 && buffer[i + 2] == 13 && buffer[i + 3] == 10 {
            return i
        }
        return nil
    }
}

public struct RTSPResponse {
    public var status = 200
    public var headers: [(String, String)] = []
    public var body: [UInt8] = []

    public init(status: Int = 200) { self.status = status }

    public mutating func set(body: [UInt8], type: String) {
        self.body = body
        headers.append(("Content-Type", type))
    }

    public func encoded(cseq: String?, protocolName: String = "RTSP/1.0") -> Data {
        let reason = [200: "OK", 400: "Bad Request", 404: "Not Found", 470: "Connection Authorization Required",
                      500: "Internal Server Error", 501: "Not Implemented"][status] ?? "Error"
        var text = "\(protocolName) \(status) \(reason)\r\n"
        if let cseq { text += "CSeq: \(cseq)\r\n" }
        text += "Server: AirTunes/\(AirPlayReceiver.sourceVersion)\r\n"
        for (key, value) in headers { text += "\(key): \(value)\r\n" }
        text += "Content-Length: \(body.count)\r\n\r\n"
        return Data(text.utf8) + Data(body)
    }
}

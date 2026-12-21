import CommonCrypto
import CoreMedia
import CryptoKit
import XCTest
@testable import MirrorCore

/// Plays the iPhone's side of each step. FairPlay's key decryption can only be checked against a
/// real iPhone; everything around it is checked here.
final class AirPlayTests: XCTestCase {
    private let sps: [UInt8] = [0x67, 0x42, 0x00, 0x0A, 0xF8, 0x41, 0xA2] // 128x96 baseline
    private let pps: [UInt8] = [0x68, 0xCE, 0x38, 0x80]

    /// Reference: CommonCrypto's own CTR mode over the whole buffer in one go.
    private func referenceCTR(_ data: [UInt8], key: [UInt8], iv: [UInt8]) -> [UInt8] {
        var cryptor: CCCryptorRef?
        CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                                CCPadding(ccNoPadding), iv, key, 16, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
        defer { CCCryptorRelease(cryptor) }
        var out = [UInt8](repeating: 0, count: data.count)
        var moved = 0
        CCCryptorUpdate(cryptor, data, data.count, &out, out.count, &moved)
        return out
    }

    func testCounterModeIsOneStreamAcrossChunks() {
        let key = (0..<16).map { UInt8($0) }
        let iv: [UInt8] = [UInt8](repeating: 0x11, count: 13) + [0xFF, 0xFF, 0xF0] // carries across bytes
        let plain = (0..<1000).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        let expected = referenceCTR(plain, key: key, iv: iv)
        for split in [[1000], [1, 15, 16, 17, 951], [7, 9, 100, 3, 881], [64, 64, 872]] {
            let ctr = AESCTR(key: key, iv: iv)
            var out: [UInt8] = [], offset = 0
            for size in split {
                var chunk = Array(plain[offset..<offset + size])
                ctr.apply(&chunk)
                out += chunk
                offset += size
            }
            XCTAssertEqual(out, expected, "split \(split)")
        }
        // Like OpenSSL, the whole 128-bit block is the counter: all ones wraps to zero.
        let wrap = AESCTR(key: key, iv: [UInt8](repeating: 0xFF, count: 16))
        var two = [UInt8](repeating: 0, count: 32)
        wrap.apply(&two)
        XCTAssertEqual(Array(two[16...]), referenceCTR([UInt8](repeating: 0, count: 16), key: key, iv: [UInt8](repeating: 0, count: 16)))
    }

    func testLegacyPairing() throws {
        let receiverIdentity = Curve25519.Signing.PrivateKey()
        let pairing = LegacyPairing(identity: receiverIdentity)
        let phoneIdentity = Curve25519.Signing.PrivateKey()
        let phoneKey = Curve25519.KeyAgreement.PrivateKey()

        XCTAssertEqual(pairing.setup(Array(phoneIdentity.publicKey.rawRepresentation)),
                       Array(receiverIdentity.publicKey.rawRepresentation))

        let step1 = try XCTUnwrap(pairing.verify([1, 0, 0, 0] + phoneKey.publicKey.rawRepresentation + phoneIdentity.publicKey.rawRepresentation))
        XCTAssertEqual(step1.count, 96)
        let receiverKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: step1[0..<32])
        let secret = try phoneKey.sharedSecretFromKeyAgreement(with: receiverKey).withUnsafeBytes { Array($0) }
        XCTAssertEqual(secret, pairing.sharedSecret)

        let cipher = AESCTR(key: Array(AirPlayKeys.sha512(Array("Pair-Verify-AES-Key".utf8), secret).prefix(16)),
                            iv: Array(AirPlayKeys.sha512(Array("Pair-Verify-AES-IV".utf8), secret).prefix(16)))
        var signature = Array(step1[32...])
        cipher.apply(&signature)
        XCTAssertTrue(receiverIdentity.publicKey.isValidSignature(signature, for: Array(step1[0..<32]) + phoneKey.publicKey.rawRepresentation))

        var mine = try Array(phoneIdentity.signature(for: Array(phoneKey.publicKey.rawRepresentation) + Array(step1[0..<32])))
        cipher.apply(&mine)
        XCTAssertEqual(pairing.verify([0, 0, 0, 0] + mine), [])
        XCTAssertNil(pairing.verify([0, 0, 0, 0] + [UInt8](repeating: 1, count: 64)))
    }

    func testFairPlayReplies() {
        var fairPlay = FairPlay()
        let setup = fairPlay.respond([0x46, 0x50, 0x4C, 0x59, 3, 1, 1, 0, 0, 0, 0, 4, 2, 0, 2, 0xBB])
        XCTAssertEqual(setup?.count, 142)
        XCTAssertEqual(setup?[13], 2) // table for mode 2
        XCTAssertNil(fairPlay.decryptKey([UInt8](repeating: 0, count: 72))) // no handshake yet
        let message = [0x46, 0x50, 0x4C, 0x59, 3, 1, 3, 0, 0, 0, 0, 0x98, 2] + (13..<164).map { UInt8($0 & 0xFF) }
        let handshake = fairPlay.respond(message)
        XCTAssertEqual(handshake.map { Array($0[0..<12]) }, [0x46, 0x50, 0x4C, 0x59, 3, 1, 4, 0, 0, 0, 0, 0x14])
        XCTAssertEqual(handshake.map { Array($0[12...]) }, Array(message[144...]))
        XCTAssertEqual(fairPlay.decryptKey([UInt8](repeating: 0, count: 72))?.count, 16)
    }

    func testRTSPParser() throws {
        var parser = RTSPParser()
        parser.append(Data("SETUP rtsp://1.2.3.4/1 RTSP/1.0\r\nCSeq: 3\r\nContent-Length: 4\r\n\r\nab".utf8))
        XCTAssertNil(try parser.next())
        parser.append(Data("cdGET /info RTSP/1.0\r\nCSeq: 4\r\n\r\n".utf8))
        XCTAssertEqual(try parser.next(), RTSPRequest(method: "SETUP", path: "rtsp://1.2.3.4/1",
                                                      headers: ["cseq": "3", "content-length": "4"], body: Array("abcd".utf8)))
        XCTAssertEqual(try parser.next()?.path, "/info")
        XCTAssertNil(try parser.next())
    }

    /// Builds what an iPhone sends on the video connection.
    static func mirrorPackets(sps: [UInt8], pps: [UInt8], frames: [[UInt8]], key: [UInt8], iv: [UInt8]) -> [UInt8] {
        func header(size: Int, type: UInt8) -> [UInt8] {
            var h = [UInt8](repeating: 0, count: 128)
            for i in 0..<4 { h[i] = UInt8(truncatingIfNeeded: size >> (8 * i)) }
            h[4] = type
            return h
        }
        let avcc: [UInt8] = [1, sps[1], sps[2], sps[3], 0xFF, 0xE1, 0, UInt8(sps.count)] + sps + [1, 0, UInt8(pps.count)] + pps
        var out = header(size: avcc.count, type: 1) + avcc
        out += header(size: 0, type: 2) // heartbeat
        let cipher = AESCTR(key: key, iv: iv)
        for frame in frames {
            var payload = frame
            cipher.apply(&payload)
            out += header(size: payload.count, type: 0) + payload
        }
        return out
    }

    func testMirrorStream() throws {
        let key = [UInt8](repeating: 3, count: 16), iv = [UInt8](repeating: 9, count: 16)
        let idr: [UInt8] = [0, 0, 0, 5, 0x65, 1, 2, 3, 4]
        let other: [UInt8] = [0, 0, 0, 20, 0x41] + [UInt8](repeating: 7, count: 19) + [0, 0, 0, 2, 0x06, 5] // odd length
        let bytes = Self.mirrorPackets(sps: sps, pps: pps, frames: [idr, other, idr], key: key, iv: iv)

        let stream = AirPlayMirrorStream(key: key, iv: iv)
        var events: [AirPlayMirrorStream.Event] = []
        var offset = 0
        for size in [100, 1, 200, 37, 5000] where offset < bytes.count {
            let end = min(bytes.count, offset + size)
            events += try stream.consume(Data(bytes[offset..<end]))
            offset = end
        }
        XCTAssertEqual(events.count, 4)
        guard case .format(_, let size) = events[0] else { return XCTFail("no format") }
        XCTAssertEqual(size, CGSize(width: 128, height: 96))
        let frames: [([UInt8], Bool)] = events.dropFirst().compactMap {
            guard case .frame(let sample, let keyFrame) = $0, let block = sample.dataBuffer else { return nil }
            var data = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: data.count, destination: &data)
            return (data, keyFrame)
        }
        XCTAssertEqual(frames.map(\.0), [idr, other, idr])
        XCTAssertEqual(frames.map(\.1), [true, false, true])
    }

    /// The whole receiver over real sockets, as an iPhone would drive it.
    func testReceiverEndToEnd() throws {
        let receiver = AirPlayReceiver(name: "MirrorDesk Test", identity: Curve25519.Signing.PrivateKey(),
                                       deviceID: [2, 0, 0, 0, 0, 1])
        let started = expectation(description: "started"), framed = expectation(description: "frame")
        let ended = expectation(description: "ended")
        let names = Locked<[String]>([])
        let streamIDs = Locked<[UUID]>([])
        receiver.onMirrorStart = { peer in
            names.mutate { $0.append(peer.name + " " + peer.key) }
            streamIDs.mutate { $0.append(peer.stream) }
            started.fulfill()
            return { event in if case .frame = event { framed.fulfill() } }
        }
        receiver.onMirrorEnd = { _ in ended.fulfill() }
        try receiver.start()
        defer { receiver.stop() }
        let port = try XCTUnwrap(receiver.port)

        let control = try Socket(localPort: port)
        var parser = RTSPParser()
        var cseq = 0
        func request(_ method: String, _ path: String, _ body: [UInt8] = [], type: String? = nil) throws -> (Int, [UInt8]) {
            cseq += 1
            var text = "\(method) \(path) RTSP/1.0\r\nCSeq: \(cseq)\r\nContent-Length: \(body.count)\r\n"
            if let type { text += "Content-Type: \(type)\r\n" }
            try control.write(Data((text + "\r\n").utf8) + Data(body))
            while true {
                if let reply = try parser.next() { return (Int(reply.path) ?? 0, reply.body) } // "RTSP/1.0 200 OK": path is the status
                guard let data = control.readSome() else { throw MirrorError("closed") }
                parser.append(data)
            }
        }
        func plist(_ value: [String: Any]) throws -> [UInt8] {
            Array(try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0))
        }

        let (status, info) = try request("GET", "/info")
        XCTAssertEqual(status, 200)
        let infoPlist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: Data(info), format: nil) as? [String: Any])
        XCTAssertEqual(infoPlist["name"] as? String, "MirrorDesk Test")
        XCTAssertEqual((infoPlist["features"] as? NSNumber)?.uint64Value, 0x5A7F_FEE6)

        // Pairing.
        let phoneIdentity = Curve25519.Signing.PrivateKey(), phoneKey = Curve25519.KeyAgreement.PrivateKey()
        XCTAssertEqual(try request("POST", "/pair-setup", Array(phoneIdentity.publicKey.rawRepresentation)).1.count, 32)
        let (_, step1) = try request("POST", "/pair-verify", [1, 0, 0, 0] + phoneKey.publicKey.rawRepresentation + phoneIdentity.publicKey.rawRepresentation)
        let secret = try phoneKey.sharedSecretFromKeyAgreement(
            with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: step1[0..<32])).withUnsafeBytes { Array($0) }
        let cipher = AESCTR(key: Array(AirPlayKeys.sha512(Array("Pair-Verify-AES-Key".utf8), secret).prefix(16)),
                            iv: Array(AirPlayKeys.sha512(Array("Pair-Verify-AES-IV".utf8), secret).prefix(16)))
        var skip = [UInt8](repeating: 0, count: 64)
        cipher.apply(&skip)
        var signature = try Array(phoneIdentity.signature(for: Array(phoneKey.publicKey.rawRepresentation) + Array(step1[0..<32])))
        cipher.apply(&signature)
        XCTAssertEqual(try request("POST", "/pair-verify", [0, 0, 0, 0] + signature).0, 200)

        // FairPlay, then the key exchange in the first SETUP.
        var phoneFairPlay = FairPlay() // computes the same key the receiver will
        let fp1: [UInt8] = [0x46, 0x50, 0x4C, 0x59, 3, 1, 1, 0, 0, 0, 0, 4, 2, 0, 1, 0xBB]
        XCTAssertEqual(try request("POST", "/fp-setup", fp1).1.count, 142)
        let fp2 = [0x46, 0x50, 0x4C, 0x59, 3, 1, 3, 0, 0, 0, 0, 0x98, 1] + (13..<164).map { UInt8($0 & 0xFF) }
        XCTAssertEqual(try request("POST", "/fp-setup", fp2).1.count, 32)
        _ = phoneFairPlay.respond(fp2)
        let ekey = (0..<72).map { UInt8($0) }
        let timing = try UDPSocket()
        let (setupStatus, setupReply) = try request("SETUP", "rtsp://x/1", try plist([
            "ekey": Data(ekey), "eiv": Data(count: 16), "name": "Test iPhone", "deviceID": "AA:BB",
            "timingPort": Int(timing.port),
        ]), type: "application/x-apple-binary-plist")
        XCTAssertEqual(setupStatus, 200)
        let setupPlist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: Data(setupReply), format: nil) as? [String: Any])
        XCTAssertGreaterThan((setupPlist["timingPort"] as? NSNumber)?.intValue ?? 0, 0)
        var query: [UInt8] = []
        for _ in 0..<20 where query.isEmpty { query = timing.receive()?.0 ?? [] }
        XCTAssertEqual(Array(query.prefix(2)), [0x80, 0xD2]) // the receiver asks us the time

        // Second SETUP opens the video stream.
        let connectionID: UInt64 = 0xF00D_F00D_F00D_F00D // above Int64.max, as iPhones send
        let (_, streamReply) = try request("SETUP", "rtsp://x/1", try plist([
            "streams": [["type": 110, "streamConnectionID": NSNumber(value: connectionID)]],
        ]), type: "application/x-apple-binary-plist")
        let streams = try XCTUnwrap((try PropertyListSerialization.propertyList(from: Data(streamReply), format: nil) as? [String: Any])?["streams"] as? [[String: Any]])
        let dataPort = try XCTUnwrap((streams.first?["dataPort"] as? NSNumber)?.uint16Value)

        let sessionKey = AirPlayKeys.sessionKey(fairPlayKey: try XCTUnwrap(phoneFairPlay.decryptKey(ekey)), sharedSecret: secret)
        let keys = AirPlayKeys.videoKeys(sessionKey: sessionKey, streamConnectionID: connectionID)
        let video = try Socket(localPort: dataPort)
        try video.write(Data(Self.mirrorPackets(sps: sps, pps: pps, frames: [[0, 0, 0, 2, 0x65, 1]], key: keys.key, iv: keys.iv)))
        wait(for: [started, framed], timeout: 5)
        // The pairing key the iPhone proved it holds, not anything it merely claimed.
        let keyHex = phoneIdentity.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(names.value, ["Test iPhone " + keyHex])

        // Disconnect from the Mac: the iPhone's control connection is closed.
        receiver.disconnect(stream: try XCTUnwrap(streamIDs.value.first))
        wait(for: [ended], timeout: 5)
        XCTAssertNil(control.readSome()) // closed on our side
    }

    func testTXTRecord() {
        XCTAssertEqual(BonjourService.txtRecord([("a", "1"), ("vv", "2")]), [3, 97, 61, 49, 4, 118, 118, 61, 50])
    }
}

extension AirPlayTests {
    /// Skipping pair-verify must not get a stream key: that's what ties a stream to an identity.
    func testSetupRequiresPairVerify() throws {
        let receiver = AirPlayReceiver(name: "T", identity: Curve25519.Signing.PrivateKey(), deviceID: [2, 0, 0, 0, 0, 2])
        try receiver.start()
        defer { receiver.stop() }
        let control = try Socket(localPort: try XCTUnwrap(receiver.port))
        var parser = RTSPParser()
        func send(_ method: String, _ path: String, _ body: [UInt8]) throws -> Int {
            try control.write(Data("\(method) \(path) RTSP/1.0\r\nCSeq: 1\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + Data(body))
            while true {
                if let reply = try parser.next() { return Int(reply.path) ?? 0 }
                guard let data = control.readSome() else { throw MirrorError("closed") }
                parser.append(data)
            }
        }
        XCTAssertEqual(try send("POST", "/fp-setup", [0x46, 0x50, 0x4C, 0x59, 3, 1, 1, 0, 0, 0, 0, 4, 2, 0, 1, 0xBB]), 200)
        XCTAssertEqual(try send("POST", "/fp-setup", [0x46, 0x50, 0x4C, 0x59, 3, 1, 3, 0, 0, 0, 0, 0x98, 1] + (13..<164).map { UInt8($0 & 0xFF) }), 200)
        let setup = Array(try PropertyListSerialization.data(fromPropertyList: ["ekey": Data(count: 72), "eiv": Data(count: 16)],
                                                             format: .binary, options: 0))
        XCTAssertEqual(try send("SETUP", "rtsp://x/1", setup), 400)
    }

    func testRejectsOversizedBodies() {
        var parser = RTSPParser()
        parser.append(Data("POST /fp-setup RTSP/1.0\r\nContent-Length: 2000000\r\n\r\n".utf8))
        XCTAssertThrowsError(try parser.next())
    }
}

final class Locked<T>: @unchecked Sendable {
    private var stored: T
    private let lock = NSLock()
    init(_ value: T) { stored = value }
    var value: T { lock.withLock { stored } }
    func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&stored) } }
}

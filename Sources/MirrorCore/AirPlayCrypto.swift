import CommonCrypto
import CryptoKit
import Foundation
import PlayFair

/// AES-128 in counter mode, as one continuous keystream across calls (a call may end
/// mid-block and the next one picks up from there). The counter is the whole 16-byte
/// block, big-endian, like OpenSSL's CTR mode that AirPlay senders use.
public final class AESCTR {
    private var cryptor: CCCryptorRef?
    private var counter: [UInt8]
    private var pad = [UInt8](repeating: 0, count: 16)
    private var padUsed = 16
    private var scratch: [UInt8] = []

    public init(key: [UInt8], iv: [UInt8]) {
        precondition(key.count == 16 && iv.count == 16)
        counter = iv
        CCCryptorCreate(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                        key, 16, nil, &cryptor)
    }

    deinit { CCCryptorRelease(cryptor) }

    /// Encrypts or decrypts in place.
    public func apply(_ buffer: UnsafeMutableRawBufferPointer) {
        guard let base = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
        let count = buffer.count
        var i = 0
        while i < count && padUsed < 16 { base[i] ^= pad[padUsed]; padUsed += 1; i += 1 }
        let blocks = (count - i) / 16
        if blocks > 0 {
            // Encrypt all the counter blocks in one call; much faster than block by block.
            let bytes = blocks * 16
            if scratch.count < bytes { scratch = [UInt8](repeating: 0, count: bytes) }
            scratch.withUnsafeMutableBufferPointer { s in
                for b in 0..<blocks { for j in 0..<16 { s[b * 16 + j] = counter[j] }; increment() }
                var moved = 0
                CCCryptorUpdate(cryptor, s.baseAddress, bytes, s.baseAddress, bytes, &moved)
                for j in 0..<bytes { base[i + j] ^= s[j] }
            }
            i += bytes
        }
        if i < count {
            nextPad()
            while i < count { base[i] ^= pad[padUsed]; padUsed += 1; i += 1 }
        }
    }

    public func apply(_ bytes: inout [UInt8]) { bytes.withUnsafeMutableBytes { apply($0) } }

    private func nextPad() {
        var moved = 0
        CCCryptorUpdate(cryptor, counter, 16, &pad, 16, &moved)
        increment()
        padUsed = 0
    }

    private func increment() {
        var j = 15
        while j >= 0 { counter[j] &+= 1; if counter[j] != 0 { break }; j -= 1 }
    }
}

enum AirPlayKeys {
    static func sha512(_ parts: [UInt8]...) -> [UInt8] {
        var hash = SHA512()
        for part in parts { hash.update(data: part) }
        return Array(hash.finalize())
    }

    /// After legacy pairing the FairPlay key is hashed with the pairing's shared secret.
    static func sessionKey(fairPlayKey: [UInt8], sharedSecret: [UInt8]?) -> [UInt8] {
        guard let sharedSecret else { return fairPlayKey }
        return Array(sha512(fairPlayKey, sharedSecret).prefix(16))
    }

    /// Key and IV for the screen video stream announced in SETUP.
    static func videoKeys(sessionKey: [UInt8], streamConnectionID: UInt64) -> (key: [UInt8], iv: [UInt8]) {
        (Array(sha512(Array("AirPlayStreamKey\(streamConnectionID)".utf8), sessionKey).prefix(16)),
         Array(sha512(Array("AirPlayStreamIV\(streamConnectionID)".utf8), sessionKey).prefix(16)))
    }
}

/// AirPlay "legacy" pair-setup / pair-verify: an Ed25519 identity and an X25519 key exchange.
/// It authenticates nothing (anyone can pair, like an Apple TV with no passcode), but the
/// shared secret it produces is mixed into the stream key.
final class LegacyPairing {
    private let identity: Curve25519.Signing.PrivateKey
    private var ours: Curve25519.KeyAgreement.PrivateKey?
    private var theirs: [UInt8] = []
    private var theirIdentity: Curve25519.Signing.PublicKey?
    private(set) var sharedSecret: [UInt8]?
    /// The client proved it holds the private half of this Ed25519 key (hex), in pair-verify.
    private(set) var verifiedIdentity: String?

    init(identity: Curve25519.Signing.PrivateKey) { self.identity = identity }

    /// pair-setup: the client sends its Ed25519 key, we answer with ours.
    func setup(_ body: [UInt8]) -> [UInt8]? {
        guard body.count == 32 else { return nil }
        return Array(identity.publicKey.rawRepresentation)
    }

    /// pair-verify. Step 1 returns our X25519 key + encrypted signature; step 2 returns [] when
    /// the client's signature checks out.
    func verify(_ body: [UInt8]) -> [UInt8]? {
        guard body.count >= 4 else { return nil }
        if body[0] == 1 {
            guard body.count == 68,
                  let their = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: body[4..<36]) else { return nil }
            theirIdentity = try? Curve25519.Signing.PublicKey(rawRepresentation: body[36..<68])
            let ours = Curve25519.KeyAgreement.PrivateKey()
            guard let secret = try? ours.sharedSecretFromKeyAgreement(with: their) else { return nil }
            self.ours = ours
            theirs = Array(body[4..<36])
            sharedSecret = secret.withUnsafeBytes { Array($0) }
            let ourKey = Array(ours.publicKey.rawRepresentation)
            guard var signature = try? Array(identity.signature(for: ourKey + theirs)) else { return nil }
            cipher().apply(&signature)
            return ourKey + signature
        }
        guard body.count == 68, let ours, let theirIdentity else { return nil }
        var signature = Array(body[4...])
        let cipher = cipher()
        var skipped = [UInt8](repeating: 0, count: 64) // the keystream continues after our signature
        cipher.apply(&skipped)
        cipher.apply(&signature)
        let message = theirs + Array(ours.publicKey.rawRepresentation)
        guard theirIdentity.isValidSignature(signature, for: message) else { return nil }
        verifiedIdentity = theirIdentity.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        return []
    }

    private func cipher() -> AESCTR {
        let secret = sharedSecret ?? []
        return AESCTR(key: Array(AirPlayKeys.sha512(Array("Pair-Verify-AES-Key".utf8), secret).prefix(16)),
                      iv: Array(AirPlayKeys.sha512(Array("Pair-Verify-AES-IV".utf8), secret).prefix(16)))
    }
}

/// The FairPlay exchange in /fp-setup, and recovery of the stream key from SETUP.
struct FairPlay {
    private var handshake: [UInt8]?

    mutating func respond(_ request: [UInt8]) -> [UInt8]? {
        switch request.count {
        case 16:
            var reply = [UInt8](repeating: 0, count: 142)
            return fairplay_setup_reply(request, &reply) == 0 ? reply : nil
        case 164:
            var reply = [UInt8](repeating: 0, count: 32)
            guard fairplay_handshake_reply(request, &reply) == 0 else { return nil }
            handshake = request
            return reply
        default:
            return nil
        }
    }

    func decryptKey(_ ekey: [UInt8]) -> [UInt8]? {
        guard let handshake, ekey.count == 72 else { return nil }
        var key = [UInt8](repeating: 0, count: 16)
        fairplay_decrypt_key(handshake, ekey, &key)
        return key
    }
}

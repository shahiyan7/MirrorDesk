import Foundation

/// Wire format of scrcpy-server 5.1. Client and server versions must match exactly.
public enum Wire {
    public static let serverVersion = "5.1"
    public static let maxPacketSize = 64 << 20

    public enum VideoHeader: Equatable {
        /// New capture session, e.g. after a rotation.
        case session(width: Int, height: Int)
        case media(config: Bool, keyFrame: Bool, pts: UInt64, size: Int)

        public static let length = 12

        public init(_ data: Data) {
            func be(_ offset: Int, _ count: Int) -> UInt64 {
                data.dropFirst(offset).prefix(count).reduce(0) { $0 << 8 | UInt64($1) }
            }
            let flags = be(0, 8)
            if flags >> 63 == 1 {
                self = .session(width: Int(be(4, 4)), height: Int(be(8, 4)))
            } else {
                self = .media(config: flags >> 62 & 1 == 1,
                              keyFrame: flags >> 61 & 1 == 1,
                              pts: flags & ((1 << 61) - 1),
                              size: Int(be(8, 4)))
            }
        }
    }
}

public enum KeyAction: UInt8, Sendable { case down = 0, up = 1 }
public enum TouchAction: UInt8, Sendable { case down = 0, up = 1, move = 2 }

public enum AndroidKey: UInt32, Sendable {
    case home = 3, back = 4
    case up = 19, down = 20, left = 21, right = 22
    case tab = 61, enter = 66, delete = 67, forwardDelete = 112
    case recents = 187
}

/// Position in the pixel space of the current video. The server silently ignores
/// events whose size doesn't match the live stream, so `width`/`height` matter.
public struct VideoPoint: Equatable, Sendable {
    public var x, y, width, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
}

public enum ControlMessage: Sendable {
    case key(AndroidKey, KeyAction, repeatCount: UInt32)
    case text(String)
    case touch(TouchAction, VideoPoint)
    case scroll(VideoPoint, dx: Float, dy: Float)
    case backOrScreenOn(KeyAction)
    case copy
    case paste(String)
    case rotate
    /// Restarts the encoder, which yields a fresh key frame.
    case resetVideo

    public static let maxTextBytes = 300
    private static let maxClipboardBytes = (1 << 18) - 14

    public func encoded() -> Data {
        var out = Data(capacity: 32)
        func u8(_ v: UInt8) { out.append(v) }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.bigEndian) { out.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { out.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.bigEndian) { out.append(contentsOf: $0) } }
        func point(_ p: VideoPoint) {
            u32(UInt32(bitPattern: Int32(p.x))); u32(UInt32(bitPattern: Int32(p.y)))
            u16(UInt16(p.width)); u16(UInt16(p.height))
        }
        func string(_ s: String, limit: Int) {
            let bytes = Self.truncate(s, to: limit)
            u32(UInt32(bytes.count)); out.append(bytes)
        }
        func fixed16(_ v: Float) -> UInt16 {
            let clamped = max(-1, min(1, v / 16))
            return UInt16(bitPattern: Int16(min(32767, clamped * 32768)))
        }

        switch self {
        case let .key(key, action, repeatCount):
            u8(0); u8(action.rawValue); u32(key.rawValue); u32(repeatCount); u32(0)
        case let .text(text):
            u8(1); string(text, limit: Self.maxTextBytes)
        case let .touch(action, p):
            u8(2); u8(action.rawValue)
            u64(UInt64(bitPattern: -2)) // generic finger
            point(p)
            u16(action == .up ? 0 : 0xffff) // pressure
            u32(0); u32(0)                  // mouse buttons: never set for touch
        case let .scroll(p, dx, dy):
            u8(3); point(p); u16(fixed16(dx)); u16(fixed16(dy)); u32(0)
        case let .backOrScreenOn(action):
            u8(4); u8(action.rawValue)
        case .copy:
            u8(8); u8(1)
        case let .paste(text):
            u8(9); u64(0); u8(1); string(text, limit: Self.maxClipboardBytes)
        case .rotate: u8(11)
        case .resetVideo: u8(17)
        }
        return out
    }

    /// UTF-8 truncation that never splits a character.
    static func truncate(_ text: String, to limit: Int) -> Data {
        let bytes = Array(text.utf8)
        guard bytes.count > limit else { return Data(bytes) }
        var end = limit
        while end > 0 && bytes[end] & 0xC0 == 0x80 { end -= 1 }
        return Data(bytes[..<end])
    }
}

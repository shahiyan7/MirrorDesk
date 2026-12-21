import Foundation
import MirrorCore

enum Quality: String, CaseIterable {
    case sharp, balanced, light
    var title: String {
        switch self {
        case .sharp: "Sharp (native resolution)"
        case .balanced: "Balanced (1920 px)"
        case .light: "Light (1280 px)"
        }
    }
}

enum Backdrop: String, CaseIterable {
    case graphite, black
    var title: String { self == .graphite ? "Graphite" : "Black" }
}

enum Settings {
    private static let store = UserDefaults.standard

    static var backdrop: Backdrop {
        get { store.string(forKey: "backdrop").flatMap(Backdrop.init) ?? .graphite }
        set { store.set(newValue.rawValue, forKey: "backdrop") }
    }
    /// A thin device bezel around each screen.
    static var deviceFrames: Bool {
        get { store.object(forKey: "deviceFrames") as? Bool ?? true }
        set { store.set(newValue, forKey: "deviceFrames") }
    }
    /// Ripples where you click a phone, so viewers can follow along.
    static var showClicks: Bool {
        get { store.object(forKey: "showClicks") as? Bool ?? true }
        set { store.set(newValue, forKey: "showClicks") }
    }
    /// Android shows 9:41, full battery and no notification icons while presenting.
    static var cleanStatusBar: Bool {
        get { store.object(forKey: "cleanStatusBar") as? Bool ?? true }
        set { store.set(newValue, forKey: "cleanStatusBar") }
    }

    /// Ask before an unknown iPhone's screen appears. Anyone on the same Wi-Fi can see MirrorDesk
    /// in Screen Mirroring, and the window is usually being shared in a meeting.
    static var askBeforeMirroring: Bool {
        get { store.object(forKey: "askBeforeMirroring") as? Bool ?? true }
        set { store.set(newValue, forKey: "askBeforeMirroring") }
    }
    /// Pairing keys of iPhones the user chose to always allow.
    static var trustedIPhones: [String] {
        get { store.stringArray(forKey: "trustedIPhones") ?? [] }
        set { store.set(newValue, forKey: "trustedIPhones") }
    }

    /// Live fps, bitrate and lag over each phone.
    static var showStats: Bool {
        get { store.bool(forKey: "showStats") }
        set { store.set(newValue, forKey: "showStats") }
    }

    static var quality: Quality {
        get { store.string(forKey: "quality").flatMap(Quality.init) ?? .balanced }
        set { store.set(newValue.rawValue, forKey: "quality") }
    }
    static var showTouches: Bool {
        get { store.object(forKey: "showTouches") as? Bool ?? true }
        set { store.set(newValue, forKey: "showTouches") }
    }
    static var hevc: Bool {
        get { store.bool(forKey: "hevc") }
        set { store.set(newValue, forKey: "hevc") }
    }

    static func sessionConfig(audio: Bool) -> AndroidSession.Config {
        var config = AndroidSession.Config()
        config.codec = hevc ? .h265 : .h264
        config.showTouches = showTouches
        config.audio = audio
        switch quality {
        case .sharp: config.maxSize = 0; config.bitRate = 24_000_000
        case .balanced: config.maxSize = 1920; config.bitRate = 16_000_000
        case .light: config.maxSize = 1280; config.bitRate = 6_000_000
        }
        return config
    }
}

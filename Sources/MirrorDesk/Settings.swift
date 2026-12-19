import Foundation
import MirrorCore

enum Quality: String, CaseIterable {
    case sharp, balanced, light
    var title: String {
        switch self {
        case .sharp: "Sharp (native resolution)"
        case .balanced: "Balanced (1920 px)"
        case .light: "Light (1280 px, best over Wi-Fi)"
        }
    }
}

enum Settings {
    private static let store = UserDefaults.standard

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

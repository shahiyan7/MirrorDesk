import AppKit
import MirrorCore

/// One phone on the stage. Subclasses own the connection. Main thread only.
@MainActor
class Device: NSObject {
    let id: String
    let name: String
    let renderer = VideoRenderer()
    private(set) lazy var tile = TileView(device: self)

    /// Asks the stage to lay itself out again.
    var onLayoutChange: () -> Void = {}

    var videoSize = CGSize(width: 1080, height: 2340) {
        didSet { if videoSize != oldValue { onLayoutChange() } }
    }
    /// Text shown instead of video; nil while mirroring.
    var status: String? = "Connecting…" { didSet { tile.refresh() } }
    var canRetry = false { didSet { tile.refresh() } }
    var audioEnabled = false { didSet { tile.refresh() } }
    /// Live stream numbers (fps, bitrate, lag), shown when Settings.showStats is on.
    var stats: String? { didSet { if stats != oldValue { tile.refreshStats() } } }
    var isHidden = false
    var isPoppedOut = false

    var canControl: Bool { false }
    var hasAudio: Bool { true }
    /// Wireless phones can be disconnected from here; cabled ones are unplugged.
    var canDisconnect: Bool { false }
    func disconnect() {}

    init(id: String, name: String) { self.id = id; self.name = name }

    func start() {}
    func stop() {}
    func restart() { stop(); start() }
    func send(_ message: ControlMessage) {}
    func toggleAudio() { audioEnabled.toggle(); restart() }
    func captureScreenshot(_ done: @escaping @Sendable (Data?) -> Void) { done(nil) }
    /// The video layer moved to another window.
    func didMoveWindow() {}
}

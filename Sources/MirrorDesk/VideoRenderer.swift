import AVFoundation
import MirrorCore

/// Feeds one AVSampleBufferDisplayLayer. Accepts compressed frames (Android; decoded by the
/// media engine inside the layer) and raw frames (iPhone). Called from the stream's own
/// thread, so video never waits for the UI.
final class VideoRenderer: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    private let renderer: AVSampleBufferVideoRenderer
    private let lock = NSLock()
    private var needsKeyFrame = true

    init() {
        renderer = layer.sampleBufferRenderer
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = .black
        layer.preventsDisplaySleepDuringVideoPlayback = true
    }

    /// Returns false when decoding can't continue until a key frame arrives.
    func enqueue(compressed sample: CMSampleBuffer, keyFrame: Bool) -> Bool {
        lock.withLock {
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                renderer.flush()
                needsKeyFrame = true
            }
            if needsKeyFrame && !keyFrame { return false }
            needsKeyFrame = false
            renderer.enqueue(sample)
            return true
        }
    }

    func enqueue(raw sample: CMSampleBuffer) {
        lock.withLock {
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
            guard renderer.isReadyForMoreMediaData else { return } // a newer frame is coming
            sample.displayImmediately()
            renderer.enqueue(sample)
        }
    }

    func reset() { lock.withLock { needsKeyFrame = true } }
}

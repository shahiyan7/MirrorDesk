import AVFoundation

/// Plays 48 kHz stereo s16 PCM, dropping audio rather than letting delay build up.
final class AudioPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let lock = NSLock()
    private var queued = 0
    private let maxQueued = 7_200 // 150 ms

    init() throws {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
        node.play()
    }

    func stop() { node.stop(); engine.stop() }

    func play(_ pcm: Data) {
        let frames = pcm.count / 4
        guard frames > 0, engine.isRunning, lock.withLock({ queued }) < maxQueued,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { raw in
            for i in 0..<frames {
                channels[0][i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: Int16.self))) / 32768
                channels[1][i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self))) / 32768
            }
        }
        lock.withLock { queued += frames }
        node.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.queued -= frames }
        }
    }
}

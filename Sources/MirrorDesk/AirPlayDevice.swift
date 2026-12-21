import AppKit
import CoreImage
import MirrorCore
import VideoToolbox

/// An iPhone or iPad mirroring over Wi-Fi (Control Center → Screen Mirroring → MirrorDesk).
/// The phone drives the connection, so there is nothing to start or retry from here; hiding
/// the tile only stops drawing it. View-only, like the USB iPhone.
@MainActor
final class AirPlayDevice: Device {
    let stream: UUID
    let decoder: AirPlayDecoder

    override var hasAudio: Bool { false }
    override var canDisconnect: Bool { true }
    var onDisconnect: () -> Void = {}
    override func disconnect() { onDisconnect() }

    init(peer: AirPlayReceiver.Peer, decoder: AirPlayDecoder) {
        stream = peer.stream
        self.decoder = decoder
        super.init(id: peer.id, name: peer.name)
        status = "Waiting for the picture…"
        decoder.onSize = { @Sendable [weak self] size in
            DispatchQueue.main.async {
                self?.videoSize = size
                self?.status = nil
            }
        }
        decoder.target.value = renderer // last: frames are shown (and sizes announced) from here on
    }

    override func restart() {}
    override func captureScreenshot(_ done: @escaping @Sendable (Data?) -> Void) { decoder.screenshot(done) }
}

/// Decodes one AirPlay stream on its own thread and hands the pictures to the tile's layer.
/// Decoding here rather than in the layer keeps the latest picture for screenshots.
final class AirPlayDecoder: @unchecked Sendable {
    let target = RendererBox()
    var onSize: @Sendable (CGSize) -> Void = { _ in }

    // Used only from the stream's thread, except `lastImage` (under `lock`).
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var size = CGSize.zero
    private var announced = false
    private let lock = NSLock()
    private var lastImage: CVImageBuffer?

    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    func handle(_ event: AirPlayMirrorStream.Event) {
        switch event {
        case .format(let format, let size):
            // A new configuration comes with rotation and resolution changes.
            if let session { VTDecompressionSessionInvalidate(session) }
            session = nil
            self.format = format
            if size != self.size { self.size = size; announced = false }
            var created: VTDecompressionSession?
            let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
            // The media engine, not the CPU; fall back to software only if there's no hardware path.
            let hardware = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
            if VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: hardware,
                                            imageBufferAttributes: attributes, outputCallback: nil,
                                            decompressionSessionOut: &created) != noErr {
                VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                             imageBufferAttributes: attributes, outputCallback: nil,
                                             decompressionSessionOut: &created)
            }
            // Real-time: decode each frame the moment it arrives, never batch for throughput.
            if let created { VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
            session = created
        case .frame(let sample, _):
            guard let session else { return }
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { [self] status, _, image, _, _ in
                guard status == noErr, let image else { return }
                show(image)
            }
        }
    }

    private func show(_ image: CVImageBuffer) {
        lock.withLock { lastImage = image }
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        target.value?.enqueue(raw: sample)
        if !announced, target.value != nil {
            announced = true // after the first picture, so the tile never shows the old one in the new shape
            onSize(size)
        }
    }

    func screenshot(_ done: @escaping @Sendable (Data?) -> Void) {
        guard let image = lock.withLock({ lastImage }) else { done(nil); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let picture = CIImage(cvImageBuffer: image)
            done(CIContext().pngRepresentation(of: picture, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
        }
    }
}

final class RendererBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: VideoRenderer?
    var value: VideoRenderer? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

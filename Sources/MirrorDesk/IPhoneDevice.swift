import AVFoundation
import CoreImage
import CoreMediaIO
import MirrorCore

/// A USB-connected iPhone or iPad, captured the way QuickTime does it.
/// Apple offers no public way to inject touches, so this is view-only.
@MainActor
final class IPhoneDevice: Device {
    private let capture: IPhoneCapture

    init(device: AVCaptureDevice) {
        let renderer = VideoRendererBox()
        capture = IPhoneCapture(device: device, target: renderer)
        super.init(id: device.uniqueID, name: device.localizedName)
        renderer.value = self.renderer
        capture.onSize = { @Sendable [weak self] size in
            DispatchQueue.main.async {
                self?.videoSize = size
                self?.status = nil
            }
        }
        capture.onError = { @Sendable [weak self] message in
            DispatchQueue.main.async {
                self?.status = message
                self?.canRetry = true
            }
        }
    }

    override func start() {
        canRetry = false
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            status = "Allow camera access in\nSystem Settings → Privacy & Security → Camera"
            canRetry = true
            return
        }
        status = "Unlock the iPhone and tap Trust"
        capture.start(audio: audioEnabled)
    }

    override func stop() { capture.stop() }

    override func toggleAudio() {
        guard !audioEnabled else { super.toggleAudio(); return }
        // macOS treats sound coming from the iPhone as a microphone.
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, granted, !self.audioEnabled else { return }
                self.audioEnabled = true
                self.restart()
            }
        }
    }

    override func captureScreenshot(_ done: @escaping @Sendable (Data?) -> Void) { capture.screenshot(done) }
}

private final class VideoRendererBox: @unchecked Sendable { var value: VideoRenderer? }

private final class IPhoneCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    var onSize: @Sendable (CGSize) -> Void = { _ in }
    var onError: @Sendable (String) -> Void = { _ in }

    private let device: AVCaptureDevice
    private let target: VideoRendererBox
    // Everything below is confined to `queue`.
    private let queue = DispatchQueue(label: "mirrordesk.iphone", qos: .userInteractive)
    private var session: AVCaptureSession?
    private var size = CGSize.zero
    private var lastImage: CVPixelBuffer?
    private var errorObserver: NSObjectProtocol?

    init(device: AVCaptureDevice, target: VideoRendererBox) { self.device = device; self.target = target }

    func start(audio: Bool) {
        queue.async { [self] in
            tearDown()
            let session = AVCaptureSession()
            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else { throw MirrorError("The iPhone screen is in use by another app") }
                session.beginConfiguration()
                session.addInput(input)
                let video = AVCaptureVideoDataOutput()
                video.alwaysDiscardsLateVideoFrames = true
                video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                video.setSampleBufferDelegate(self, queue: queue)
                guard session.canAddOutput(video) else { throw MirrorError("Cannot read the iPhone screen") }
                session.addOutput(video)
                if audio {
                    let preview = AVCaptureAudioPreviewOutput()
                    preview.volume = 1
                    if session.canAddOutput(preview) { session.addOutput(preview) }
                }
                session.commitConfiguration()
            } catch {
                onError(error.localizedDescription)
                return
            }
            errorObserver = NotificationCenter.default.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
                self?.onError(error?.localizedDescription ?? "iPhone capture stopped")
            }
            self.session = session
            session.startRunning()
        }
    }

    func stop() { queue.async { [self] in tearDown() } }

    private func tearDown() {
        if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
        errorObserver = nil
        session?.stopRunning()
        session = nil
        size = .zero
        lastImage = nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard session != nil, let image = CMSampleBufferGetImageBuffer(sample) else { return }
        lastImage = image
        let current = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        if current != size { size = current; onSize(current) } // first frame or rotation
        target.value?.enqueue(raw: sample)
    }

    func screenshot(_ done: @escaping @Sendable (Data?) -> Void) {
        queue.async { [self] in
            guard let lastImage else { done(nil); return }
            let image = CIImage(cvPixelBuffer: lastImage)
            done(CIContext().pngRepresentation(of: image, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
        }
    }
}

/// Publishes the list of connected iPhones and iPads.
@MainActor
final class IPhoneDiscovery {
    var onChange: ([AVCaptureDevice]) -> Void = { _ in }
    private var discovery: AVCaptureDevice.DiscoverySession?
    private var observation: NSKeyValueObservation?

    func start() {
        // macOS hides iOS screens from AVFoundation until a process opts in. Set once, for
        // the life of the app: toggling it makes the phone re-enumerate on USB.
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var allow: UInt32 = 1
        CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil,
                                  UInt32(MemoryLayout<UInt32>.size), &allow)

        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .muxed, position: .unspecified)
        self.discovery = discovery
        observation = discovery.observe(\.devices, options: [.initial, .new]) { @Sendable [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, let devices = self.discovery?.devices else { return }
                self.onChange(devices)
            }
        }
    }
}

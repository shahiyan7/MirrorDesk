// Headless check of the whole Android path: connect, hardware-decode, measure, save a frame.
// Usage: mirrorprobe <serial> <scrcpy-server> <out.png> [h264|h265] [seconds] [audio]
import CoreImage
import Foundation
import ImageIO
import MirrorCore
import UniformTypeIdentifiers
import VideoToolbox

let args = CommandLine.arguments
guard args.count >= 4 else {
    print("usage: mirrorprobe <serial> <scrcpy-server> <out.png> [h264|h265] [seconds] [audio]"); exit(2)
}
var config = AndroidSession.Config()
config.codec = args.count > 4 ? VideoCodec(rawValue: args[4]) ?? .h264 : .h264
config.audio = args.contains("audio")
let seconds = args.count > 5 ? Double(args[5]) ?? 5 : 5
let env = ProcessInfo.processInfo.environment
if let v = env["MP_BITRATE"].flatMap(Int.init) { config.bitRate = v }
if let v = env["MP_SIZE"].flatMap(Int.init) { config.maxSize = v }
if let v = env["MP_FPS"].flatMap(Int.init) { config.maxFPS = v }
if let v = env["MP_OPTS"] { config.codecOptions = v }

let adb = ADBClient()
try adb.ensureServer()
let session = AndroidSession(adb: adb, serial: args[1],
                             server: try Data(contentsOf: URL(fileURLWithPath: args[2])), config: config)

let lock = NSLock()
var frames = 0, audioBytes = 0, sizes: [String] = [], decodeTimes: [Double] = []
var lastImage: CVPixelBuffer?, decoder: VTDecompressionSession?, firstFrame: Date?
var size = (0, 0), endError: Error?, ended = false
let began = Date()

// Lag: arrival time minus the phone's capture time. The clocks differ by an unknown constant,
// so the smallest value is the baseline and anything above it is time spent queued on the way.
var arrivals: [(pts: Double, at: Double, bytes: Int)] = []
session.onPacket = { pts, bytes in
    let at = Double(DispatchTime.now().uptimeNanoseconds) / 1e3
    lock.withLock { arrivals.append((Double(pts), at, bytes)) }
}
session.onSize = { w, h in lock.withLock { sizes.append("\(w)x\(h)"); size = (w, h) } }
session.onAudio = { d in lock.withLock { audioBytes += d.count } }
session.onEnd = { e in lock.withLock { endError = e; ended = true } }
session.onVideo = { sample, _ in
    let format = CMSampleBufferGetFormatDescription(sample)!
    if let d = decoder, !VTDecompressionSessionCanAcceptFormatDescription(d, formatDescription: format) { decoder = nil }
    if decoder == nil {
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                                  imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &decoder)
        if status != noErr { print("decoder creation failed: \(status)"); return }
    }
    let t = DispatchTime.now().uptimeNanoseconds
    VTDecompressionSessionDecodeFrame(decoder!, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
        lock.withLock {
            guard status == noErr, let image else { print("decode error \(status)"); return }
            if firstFrame == nil { firstFrame = Date() }
            frames += 1; lastImage = image
            decodeTimes.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
        }
    }
}
session.start()

func wait(_ limit: Double, until done: () -> Bool) {
    let deadline = Date().addingTimeInterval(limit)
    while Date() < deadline && !done() { usleep(10_000) }
}
wait(30) { lock.withLock { firstFrame != nil || ended } }

// Swipe continuously: proves control works and keeps the encoder busy.
let end = Date().addingTimeInterval(seconds)
var up = true
while Date() < end && !lock.withLock({ ended }) {
    let (w, h) = lock.withLock { size }
    func at(_ f: Double) -> VideoPoint { VideoPoint(x: w / 2, y: Int(Double(h) * f), width: w, height: h) }
    let (a, b) = up ? (0.75, 0.3) : (0.3, 0.75)
    session.send(.touch(.down, at(a)))
    for i in 1...12 { session.send(.touch(.move, at(a + (b - a) * Double(i) / 12))); usleep(16_000) }
    session.send(.touch(.up, at(b)))
    usleep(250_000); up.toggle()
}
session.stop()
wait(3) { lock.withLock { ended } }

lock.withLock {
    let sorted = decodeTimes.sorted()
    print("codec: \(config.codec.rawValue)  sizes: \(sizes)  frames: \(frames)  audio bytes: \(audioBytes)")
    if let firstFrame { print(String(format: "time to first frame: %.2fs", firstFrame.timeIntervalSince(began))) }
    if !sorted.isEmpty {
        print(String(format: "decode ms: median %.2f  p95 %.2f  max %.2f", sorted[sorted.count / 2],
                     sorted[Int(Double(sorted.count) * 0.95)], sorted.last!))
    }
    if arrivals.count > 10 {
        let delay = arrivals.map { ($0.at - $0.pts) / 1000 }
        let base = delay.min()!
        let lag = delay.map { $0 - base }.sorted()
        let span = (arrivals.last!.at - arrivals.first!.at) / 1e6
        let tail = arrivals.suffix(30).map { ($0.at - $0.pts) / 1000 - base }.sorted()
        let gaps = zip(arrivals.dropFirst(), arrivals).map { ($0.at - $1.at) / 1000 }.sorted()
        print(String(format: "LAG ms: median %.0f  p95 %.0f  max %.0f  at end %.0f | fps %.1f  Mbps %.2f | gap p95 %.0f max %.0f",
                     lag[lag.count / 2], lag[Int(Double(lag.count) * 0.95)], lag.last!, tail[tail.count / 2],
                     Double(arrivals.count) / span, Double(arrivals.reduce(0) { $0 + $1.bytes }) * 8 / span / 1e6,
                     gaps[Int(Double(gaps.count) * 0.95)], gaps.last!))
    }
    if let endError { print("ended with error: \(endError.localizedDescription)") }
    print("clean shutdown: \(ended)")
    if let lastImage {
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(lastImage, options: nil, imageOut: &image)
        if let image, let out = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[3]) as CFURL,
                                                                UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(out, image, nil)
            print("saved frame: \(CGImageDestinationFinalize(out))")
        }
    }
}
exit(frames > 0 && endError == nil ? 0 : 1)

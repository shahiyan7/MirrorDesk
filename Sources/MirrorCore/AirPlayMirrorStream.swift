import CoreMedia
import Foundation

/// Decodes the TCP stream an iPhone sends while mirroring its screen: 128-byte headers, each
/// followed by a payload. Pictures are H.264 with 4-byte NAL lengths (ready for CoreMedia as
/// they are) and AES-CTR encrypted; codec configuration arrives in the clear as an avcC record.
public final class AirPlayMirrorStream {
    public enum Event {
        /// New codec configuration. `size` is the picture size in pixels.
        case format(CMVideoFormatDescription, size: CGSize)
        case frame(CMSampleBuffer, keyFrame: Bool)
    }

    private let cipher: AESCTR
    private var buffer: [UInt8] = []
    private var readOffset = 0
    public private(set) var format: CMVideoFormatDescription?
    /// Pictures whose NAL lengths didn't add up after decryption: a wrong key or damaged data.
    public private(set) var damagedFrames = 0

    public init(key: [UInt8], iv: [UInt8]) { cipher = AESCTR(key: key, iv: iv) }

    public func consume(_ data: Data) throws -> [Event] {
        buffer.append(contentsOf: data)
        var events: [Event] = []
        while buffer.count - readOffset >= 128 {
            let header = readOffset
            let size = Int(UInt32(buffer[header]) | UInt32(buffer[header + 1]) << 8 |
                           UInt32(buffer[header + 2]) << 16 | UInt32(buffer[header + 3]) << 24)
            guard size <= 64 * 1024 * 1024 else { throw MirrorError("Bad video packet") }
            guard buffer.count - header - 128 >= size else { break }
            let type = buffer[header + 4]
            let payload = header + 128
            readOffset = payload + size
            switch type {
            case 0:
                if let event = try frame(at: payload, count: size) { events.append(event) }
            case 1:
                if let event = try configuration(header: header, payload: payload, count: size) { events.append(event) }
            default:
                break // heartbeats and statistics
            }
        }
        if readOffset > 0 && readOffset * 2 > buffer.count {
            buffer.removeFirst(readOffset)
            readOffset = 0
        }
        return events
    }

    private func frame(at offset: Int, count: Int) throws -> Event? {
        guard count > 0, let memory = malloc(count) else { return nil }
        buffer.withUnsafeBytes { _ = memcpy(memory, $0.baseAddress! + offset, count) }
        cipher.apply(UnsafeMutableRawBufferPointer(start: memory, count: count)) // always, to keep the keystream in step
        guard let format else { free(memory); return nil }

        let p = memory.assumingMemoryBound(to: UInt8.self)
        var keyFrame = false, i = 0
        while i + 4 < count {
            let length = Int(p[i]) << 24 | Int(p[i + 1]) << 16 | Int(p[i + 2]) << 8 | Int(p[i + 3])
            guard length > 0, i + 4 + length <= count else { free(memory); damagedFrames += 1; return nil }
            if p[i + 4] & 0x1F == 5 { keyFrame = true }
            i += 4 + length
        }

        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: memory, blockLength: count, blockAllocator: kCFAllocatorMalloc,
            customBlockSource: nil, offsetToData: 0, dataLength: count, flags: 0, blockBufferOut: &block)
        guard status == noErr else { free(memory); throw MirrorError("Could not create block buffer (\(status))") }
        var sample: CMSampleBuffer?
        var size = count
        status = CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw MirrorError("Could not create sample buffer (\(status))") }
        sample.displayImmediately()
        return .frame(sample, keyFrame: keyFrame)
    }

    /// avcC: version, profile, compatibility, level, length size, SPS count, SPS length (16 bit),
    /// SPS, PPS count, PPS length (16 bit), PPS.
    private func configuration(header: Int, payload: Int, count: Int) throws -> Event? {
        guard count >= 8 else { return nil }
        let avcc = Array(buffer[payload..<payload + count])
        guard avcc[0] == 1 else { return nil } // not H.264 (we never offer HEVC)
        let spsLength = Int(avcc[6]) << 8 | Int(avcc[7])
        guard count >= 11 + spsLength else { return nil }
        let ppsLength = Int(avcc[9 + spsLength]) << 8 | Int(avcc[10 + spsLength])
        guard count >= 11 + spsLength + ppsLength else { return nil }
        let sps = Array(avcc[8..<8 + spsLength]), pps = Array(avcc[11 + spsLength..<11 + spsLength + ppsLength])

        var result: CMFormatDescription?
        let status = sps.withUnsafeBufferPointer { s in
            pps.withUnsafeBufferPointer { p in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: [s.baseAddress!, p.baseAddress!],
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4, formatDescriptionOut: &result)
            }
        }
        guard status == noErr, let result else { throw MirrorError("Could not read the iPhone's video format (\(status))") }
        format = result
        let size = CMVideoFormatDescriptionGetPresentationDimensions(result, usePixelAspectRatio: true, useCleanAperture: true)
        return .format(result, size: size)
    }
}

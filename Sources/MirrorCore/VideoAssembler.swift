import CoreMedia
import Foundation

public enum VideoCodec: String, Sendable, CaseIterable {
    case h264, h265
    var wireID: UInt32 { self == .h264 ? 0x6832_3634 : 0x6832_3635 }
}

/// Turns MediaCodec output (Annex B) into CMSampleBuffers VideoToolbox can decode.
///
/// The packet is received into malloc'd memory, its start codes are rewritten in
/// place as NAL lengths, and that same memory is handed to CoreMedia: no copies.
public final class VideoAssembler {
    private let codec: VideoCodec
    private var parameterSets: [UInt8: [UInt8]] = [:]
    public private(set) var format: CMVideoFormatDescription?

    public init(codec: VideoCodec) { self.codec = codec }

    struct NAL: Equatable {
        var prefix: Int  // offset of the start code
        var start: Int   // offset of the payload
        var end: Int
    }

    static func split(_ p: UnsafePointer<UInt8>, _ count: Int) -> [NAL] {
        var nals: [NAL] = []
        var i = 0
        while i + 2 < count {
            // The third byte decides how far we can skip.
            if p[i + 2] > 1 { i += 3; continue }
            if p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 1 {
                let prefix = (i > 0 && p[i - 1] == 0) ? i - 1 : i
                if !nals.isEmpty { nals[nals.count - 1].end = prefix }
                nals.append(NAL(prefix: prefix, start: i + 3, end: count))
                i += 3
            } else {
                i += 1
            }
        }
        return nals
    }

    private func type(_ byte: UInt8) -> UInt8 {
        codec == .h264 ? byte & 0x1F : (byte >> 1) & 0x3F
    }

    private var requiredSets: [UInt8] { codec == .h264 ? [7, 8] : [32, 33, 34] }

    /// Takes ownership of `memory`, which must come from `malloc`.
    /// Returns nil when the packet carries no picture (codec configuration).
    public func assemble(_ memory: UnsafeMutableRawPointer, count: Int) throws -> CMSampleBuffer? {
        var owned = true
        defer { if owned { free(memory) } }
        let p = memory.assumingMemoryBound(to: UInt8.self)

        var pictures: [NAL] = []
        var changed = false
        for nal in Self.split(p, count) where nal.end > nal.start {
            let kind = type(p[nal.start])
            if requiredSets.contains(kind) {
                let bytes = Array(UnsafeBufferPointer(start: p + nal.start, count: nal.end - nal.start))
                if parameterSets[kind] != bytes { parameterSets[kind] = bytes; changed = true }
            } else {
                pictures.append(nal)
            }
        }
        if changed || format == nil { try rebuildFormat() }
        guard let format, let first = pictures.first else { return nil }

        let contiguous = zip(pictures, pictures.dropFirst()).allSatisfy { $0.end == $1.prefix }
        var block: CMBlockBuffer?
        if contiguous && pictures.allSatisfy({ $0.start - $0.prefix == 4 }) {
            for nal in pictures { Self.writeLength(nal.end - nal.start, to: p + nal.prefix) }
            let length = pictures.last!.end - first.prefix
            try check(CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: memory, blockLength: count, blockAllocator: kCFAllocatorMalloc,
                customBlockSource: nil, offsetToData: first.prefix, dataLength: length,
                flags: 0, blockBufferOut: &block), "block buffer")
            owned = false
        } else {
            // Some encoders use 3-byte start codes: there's no room to rewrite in place.
            let length = pictures.reduce(0) { $0 + 4 + $1.end - $1.start }
            guard let copy = malloc(length) else { throw MirrorError("Out of memory") }
            var out = copy.assumingMemoryBound(to: UInt8.self)
            for nal in pictures {
                let size = nal.end - nal.start
                Self.writeLength(size, to: out)
                memcpy(out + 4, p + nal.start, size)
                out += 4 + size
            }
            let status = CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: copy, blockLength: length, blockAllocator: kCFAllocatorMalloc,
                customBlockSource: nil, offsetToData: 0, dataLength: length, flags: 0, blockBufferOut: &block)
            if status != noErr { free(copy) }
            try check(status, "block buffer")
        }

        var sample: CMSampleBuffer?
        var size = CMBlockBufferGetDataLength(block!)
        try check(CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample), "sample buffer")
        sample?.displayImmediately()
        return sample
    }

    private static func writeLength(_ length: Int, to p: UnsafeMutablePointer<UInt8>) {
        p[0] = UInt8(truncatingIfNeeded: length >> 24)
        p[1] = UInt8(truncatingIfNeeded: length >> 16)
        p[2] = UInt8(truncatingIfNeeded: length >> 8)
        p[3] = UInt8(truncatingIfNeeded: length)
    }

    private func rebuildFormat() throws {
        let sets = requiredSets.compactMap { parameterSets[$0] }
        guard sets.count == requiredSets.count else { return }
        // Keep all parameter sets in one allocation so the pointers stay valid.
        let joined = sets.flatMap { $0 }
        var result: CMFormatDescription?
        let status: OSStatus = joined.withUnsafeBufferPointer { base in
            var pointers: [UnsafePointer<UInt8>] = []
            var offset = 0
            for set in sets { pointers.append(base.baseAddress! + offset); offset += set.count }
            let sizes = sets.map(\.count)
            if codec == .h264 {
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &result)
            }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &result)
        }
        try check(status, "video format")
        format = result
    }

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw MirrorError("Could not create \(what) (\(status))") }
    }
}

extension CMSampleBuffer {
    /// Show as soon as decoded: live mirroring has no playback clock to wait for.
    public func displayImmediately() {
        guard let list = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: true),
              CFArrayGetCount(list) > 0 else { return }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dict,
                             Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
}

import Foundation
import CoreMedia
import MatrixProtocol

/// Helpers for the Annex B byte-stream format used on the wire (NAL units separated by start codes).
public enum AnnexB {
    public static let startCode = Data([0, 0, 0, 1])

    /// Split a byte stream into NAL units (without start codes).
    public static func nalUnits(_ data: Data) -> [Data] {
        var units = [Data]()
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            let p = buf.bindMemory(to: UInt8.self)
            let n = p.count
            var i = 0, start = -1
            while i + 2 < n {
                if p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 1 {
                    if start >= 0 {
                        var end = i
                        if end > start && p[end - 1] == 0 { end -= 1 }       // 4-byte start code
                        if end > start { units.append(Data(bytes: p.baseAddress! + start, count: end - start)) }
                    }
                    start = i + 3; i += 3
                } else { i += 1 }
            }
            if start >= 0 && start < n { units.append(Data(bytes: p.baseAddress! + start, count: n - start)) }
        }
        return units
    }

    /// Convert length-prefixed NAL units (as VideoToolbox emits) to Annex B.
    public static func fromLengthPrefixed(_ data: Data, lengthSize: Int = 4) -> Data {
        var out = Data(capacity: data.count + 16)
        var i = data.startIndex
        while i + lengthSize <= data.endIndex {
            var len = 0
            for k in 0..<lengthSize { len = len << 8 | Int(data[i + k]) }
            i += lengthSize
            guard len > 0, i + len <= data.endIndex else { break }
            out.append(startCode); out.append(data[i..<(i + len)])
            i += len
        }
        return out
    }

    public static func isParameterSet(_ nal: Data, codec: VideoCodec) -> Bool {
        guard let first = nal.first else { return false }
        if codec == .h264 { let t = first & 0x1F; return t == 7 || t == 8 }
        let t = (first >> 1) & 0x3F
        return t >= 32 && t <= 34          // VPS, SPS, PPS
    }
}

public enum MediaError: Error, CustomStringConvertible {
    case videoToolbox(String, OSStatus)
    case noParameterSets
    case source(String)
    public var description: String {
        switch self {
        case .videoToolbox(let what, let status): return "\(what) failed (\(status))"
        case .noParameterSets: return "no parameter sets seen yet; waiting for a keyframe"
        case .source(let s): return s
        }
    }
}

/// Turns Annex B access units into CMSampleBuffers, tracking parameter sets across keyframes.
/// Used by the decoder and by display layers that decode compressed samples themselves.
public final class SampleBufferBuilder {
    public let codec: VideoCodec
    public private(set) var formatDescription: CMVideoFormatDescription?
    private var parameterSets = [Data]()

    public init(codec: VideoCodec) { self.codec = codec }

    /// Returns the sample buffer and whether the format description changed (decoder must be rebuilt).
    public func makeSampleBuffer(annexB: Data, ptsMicros: UInt64) throws -> (CMSampleBuffer, formatChanged: Bool) {
        var params = [Data](), body = Data(capacity: annexB.count + 8)
        for nal in AnnexB.nalUnits(annexB) {
            if AnnexB.isParameterSet(nal, codec: codec) { params.append(nal); continue }
            var len = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &len) { body.append(contentsOf: $0) }
            body.append(nal)
        }
        var changed = false
        if !params.isEmpty && params != parameterSets {
            formatDescription = try Self.makeFormat(params, codec: codec)
            parameterSets = params; changed = true
        }
        guard let fd = formatDescription else { throw MediaError.noParameterSets }

        var block: CMBlockBuffer?
        var st = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: body.count, blockAllocator: nil,
                                                    customBlockSource: nil, offsetToData: 0, dataLength: body.count, flags: 0, blockBufferOut: &block)
        guard st == noErr, let block else { throw MediaError.videoToolbox("block buffer create", st) }
        st = body.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: body.count) }
        guard st == noErr else { throw MediaError.videoToolbox("block buffer fill", st) }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(clamping: ptsMicros), timescale: 1_000_000), decodeTimeStamp: .invalid)
        var size = body.count
        var sample: CMSampleBuffer?
        st = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: fd, sampleCount: 1, sampleTimingEntryCount: 1,
                                       sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard st == noErr, let sample else { throw MediaError.videoToolbox("sample buffer create", st) }
        return (sample, changed)
    }

    static func makeFormat(_ params: [Data], codec: VideoCodec) throws -> CMVideoFormatDescription {
        var fd: CMFormatDescription?
        let pointers = params.map { d -> UnsafePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count); return UnsafePointer(p)
        }
        defer { pointers.forEach { $0.deallocate() } }
        let sizes = params.map(\.count)
        let st: OSStatus
        if codec == .h264 {
            st = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: params.count, parameterSetPointers: pointers,
                                                                     parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
        } else {
            st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: params.count, parameterSetPointers: pointers,
                                                                     parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
        }
        guard st == noErr, let fd else { throw MediaError.videoToolbox("format description create", st) }
        return fd
    }
}

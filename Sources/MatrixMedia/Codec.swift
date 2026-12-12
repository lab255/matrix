import Foundation
import VideoToolbox
import CoreMedia
import MatrixProtocol

public struct EncodedFrame: Sendable {
    /// Annex B access unit; keyframes start with their parameter sets.
    public let data: Data
    public let isKeyframe: Bool
    public let ptsMicros: UInt64
}

/// Hardware encoder configured for interactive use: real time, no reordering, keyframes only on demand.
/// Standard rate control is used deliberately; on Apple silicon the "low latency" rate control mode
/// is slower and silently downgrades 4:2:2 to 4:2:0 (see PLAN.md findings).
public final class VideoEncoder {
    public struct Config: Sendable {
        public var codec: VideoCodec
        public var width: Int, height: Int
        public var fps: Double
        public var bitrate: Int
        public init(codec: VideoCodec, width: Int, height: Int, fps: Double, bitrate: Int) {
            self.codec = codec; self.width = width; self.height = height; self.fps = fps; self.bitrate = bitrate
        }
    }

    public let config: Config
    /// Called on a VideoToolbox thread, in presentation order.
    public var onFrame: ((EncodedFrame) -> Void)?
    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var wantKeyframe = true
    private var _errors = 0
    public var errors: Int { lock.lock(); defer { lock.unlock() }; return _errors }

    public init(config: Config) throws {
        self.config = config
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        var s: VTCompressionSession?
        let codecType = config.codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(config.width), height: Int32(config.height), codecType: codecType,
                                            encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard st == noErr, let s else { throw MediaError.videoToolbox("encoder create", st) }
        let profile: CFString
        switch config.codec {
        case .hevc422: profile = kVTProfileLevel_HEVC_Main42210_AutoLevel
        case .hevc: profile = kVTProfileLevel_HEVC_Main_AutoLevel
        case .h264: profile = kVTProfileLevel_H264_High_AutoLevel
        }
        let props: [(CFString, Any)] = [
            (kVTCompressionPropertyKey_RealTime, true),
            (kVTCompressionPropertyKey_AllowFrameReordering, false),
            (kVTCompressionPropertyKey_ProfileLevel, profile),
            (kVTCompressionPropertyKey_AverageBitRate, config.bitrate),
            (kVTCompressionPropertyKey_ExpectedFrameRate, config.fps),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, 1_000_000),
            (kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, true),
        ]
        for (k, v) in props {
            let r = VTSessionSetProperty(s, key: k, value: v as CFTypeRef)
            // Speed-over-quality is a hint some encoders reject; everything else is required.
            if r != noErr && k != kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality {
                VTCompressionSessionInvalidate(s)
                throw MediaError.videoToolbox("encoder property \(k)", r)
            }
        }
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
    }

    deinit { invalidate() }

    /// Encode only every Nth frame offered (1 encodes all). Lowers the frame rate when the content
    /// cannot be squeezed into the bitrate the path allows. Safe to call from any thread.
    public var frameDivisor: Int {
        get { lock.lock(); defer { lock.unlock() }; return divisor }
        set { lock.lock(); divisor = max(1, newValue); lock.unlock() }
    }
    private var divisor = 1
    private var offered = 0

    /// Change the target bitrate while running. Safe to call from any thread.
    public func setBitrate(_ bitsPerSecond: Int) {
        lock.lock(); let s = session; lock.unlock()
        if let s { VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bitsPerSecond as CFNumber) }
    }

    /// Encode at most one frame per this many microseconds (0: every frame offered), going by the
    /// frames' timestamps, for viewers who have no use for the full rate (see `ViewRate`). Unlike
    /// `frameDivisor`, which counts frames, it never passes over a frame that comes after a quiet
    /// spell, so a source that only sends frames when something changes still has its last change
    /// encoded. Safe to call from any thread.
    public var minimumInterval: UInt64 {
        get { lock.lock(); defer { lock.unlock() }; return interval }
        set { lock.lock(); interval = newValue; lock.unlock() }
    }
    private var interval: UInt64 = 0
    private var lastEncodedPts: UInt64?

    /// Make the next encoded frame a keyframe. Safe to call from any thread.
    public func requestKeyframe() { lock.lock(); wantKeyframe = true; lock.unlock() }

    /// Encode one frame. May be called from one thread while another calls `invalidate` or `requestKeyframe`.
    /// - Parameter skippable: the picture has not changed for a while, so this frame carries nothing
    ///   new and is only encoded if a keyframe is wanted.
    public func encode(_ pixelBuffer: CVPixelBuffer, ptsMicros: UInt64, skippable: Bool = false) {
        lock.lock()
        guard let session else { lock.unlock(); return }      // local strong reference outlives a concurrent invalidate
        if skippable && !wantKeyframe { lock.unlock(); return }
        offered += 1
        if divisor > 1 && offered % divisor != 0 && !wantKeyframe { lock.unlock(); return }
        // A tenth of the interval to spare, so frames arriving on a slightly uneven clock are not halved again.
        if interval > 0 && !wantKeyframe, let last = lastEncodedPts, ptsMicros >= last, ptsMicros - last < interval - interval / 10 { lock.unlock(); return }
        lastEncodedPts = ptsMicros
        let key = wantKeyframe; wantKeyframe = false
        lock.unlock()
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let codec = config.codec
        let st = VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer,
                                                 presentationTimeStamp: CMTime(value: Int64(clamping: ptsMicros), timescale: 1_000_000),
                                                 duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            // No error and no sample means the encoder chose to drop this frame; that needs no recovery.
            // If it was meant to be a keyframe, though, someone is still waiting for one.
            if status == noErr && sample == nil {
                if key { self.lock.lock(); self.wantKeyframe = true; self.lock.unlock() }
                return
            }
            guard status == noErr, let sample, let frame = VideoEncoder.package(sample, codec: codec, ptsMicros: ptsMicros) else {
                self.lock.lock(); self._errors += 1; self.wantKeyframe = true; self.lock.unlock()
                return
            }
            self.onFrame?(frame)
        }
        if st != noErr { lock.lock(); _errors += 1; wantKeyframe = true; lock.unlock() }
    }

    public func invalidate() {
        lock.lock(); let s = session; session = nil; lock.unlock()
        if let s { VTCompressionSessionInvalidate(s) }
    }

    static func package(_ sample: CMSampleBuffer, codec: VideoCodec, ptsMicros: UInt64) -> EncodedFrame? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        var raw = Data(count: length)
        let st = raw.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
        guard st == noErr else { return nil }
        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = arr.first?[kCMSampleAttachmentKey_NotSync] as? Bool { isKey = !notSync }
        var out = Data(capacity: length + 256)
        if isKey, let fd = CMSampleBufferGetFormatDescription(sample) {
            for ps in parameterSets(fd, codec: codec) { out.append(AnnexB.startCode); out.append(ps) }
        }
        out.append(AnnexB.fromLengthPrefixed(raw))
        return EncodedFrame(data: out, isKeyframe: isKey, ptsMicros: ptsMicros)
    }

    static func parameterSets(_ fd: CMFormatDescription, codec: VideoCodec) -> [Data] {
        var sets = [Data](); var count = 0; var index = 0
        repeat {
            var ptr: UnsafePointer<UInt8>?; var size = 0
            let st = codec == .h264
                ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: index, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: index, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            guard st == noErr, let ptr else { break }
            sets.append(Data(bytes: ptr, count: size))
            index += 1
        } while index < count
        return sets
    }
}

/// Hardware decoder for the wire format. Decoding is synchronous: `onFrame` is called before `decode` returns.
public final class VideoDecoder {
    public let codec: VideoCodec
    public var onFrame: ((CVPixelBuffer, UInt64) -> Void)?
    private let builder: SampleBufferBuilder
    private var session: VTDecompressionSession?
    private let outputFormat: OSType?

    /// - Parameter outputFormat: pixel format to deliver; nil keeps the decoder's native format.
    public init(codec: VideoCodec, outputFormat: OSType? = nil) {
        self.codec = codec; self.outputFormat = outputFormat; builder = SampleBufferBuilder(codec: codec)
    }
    deinit { if let s = session { VTDecompressionSessionInvalidate(s) } }

    public func decode(annexB: Data, ptsMicros: UInt64) throws {
        let (sample, changed) = try builder.makeSampleBuffer(annexB: annexB, ptsMicros: ptsMicros)
        if changed || session == nil {
            if let s = session { VTDecompressionSessionInvalidate(s) }
            var s: VTDecompressionSession?
            let attrs = outputFormat.map { [kCVPixelBufferPixelFormatTypeKey: $0] as CFDictionary }
            let st = VTDecompressionSessionCreate(allocator: nil, formatDescription: builder.formatDescription!, decoderSpecification: nil,
                                                  imageBufferAttributes: attrs, outputCallback: nil, decompressionSessionOut: &s)
            guard st == noErr, let s else { throw MediaError.videoToolbox("decoder create", st) }
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            session = s
        }
        var failure: OSStatus = noErr
        let st = VTDecompressionSessionDecodeFrame(session!, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            guard status == noErr, let image else { failure = status == noErr ? -1 : status; return }
            self?.onFrame?(image, ptsMicros)
        }
        guard st == noErr else { throw MediaError.videoToolbox("decode", st) }
        guard failure == noErr else { throw MediaError.videoToolbox("decode output", failure) }
    }
}

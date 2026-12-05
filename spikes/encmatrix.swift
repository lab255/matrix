// Phase 0 spike: which encoder settings does this Mac's hardware encoder accept, on synthetic frames?
import VideoToolbox
import Foundation

func fourcc(_ c: FourCharCode) -> String {
    let b = [UInt8((c >> 24) & 0xff), UInt8((c >> 16) & 0xff), UInt8((c >> 8) & 0xff), UInt8(c & 0xff)]
    return String(bytes: b, encoding: .ascii) ?? "\(c)"
}
func now() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
func pct(_ v: [Double], _ p: Double) -> Double { v.isEmpty ? .nan : v.sorted()[min(v.count - 1, Int(Double(v.count) * p))] }

let W = 1920, H = 1080

// Desktop-like content: flat background, high-contrast 1px "text" rows, a moving block, coloured edges.
func fill(_ pb: CVPixelBuffer, frame: Int) {
    CVPixelBufferLockBaseAddress(pb, []); defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    let fmt = CVPixelBufferGetPixelFormatType(pb)
    let tenBit = fmt == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    func luma(_ x: Int, _ y: Int) -> UInt8 {
        let bx = (frame * 8) % (W - 200)
        if x >= bx && x < bx + 200 && y >= 400 && y < 600 { return UInt8(60 + (x + y + frame) % 150) }
        if (y / 12) % 2 == 0 && y % 12 > 2 && y % 12 < 10 { return ((x * 7 + (y / 12) * 13) % 5 < 2) ? 30 : 225 }
        return 225
    }
    func chroma(_ x: Int, _ y: Int, _ c: Int) -> UInt8 { ((x / 3) % 2 == 0 && y % 40 < 20) ? (c == 0 ? 90 : 200) : 128 }
    if CVPixelBufferIsPlanar(pb) {
        for p in 0..<CVPixelBufferGetPlaneCount(pb) {
            let base = CVPixelBufferGetBaseAddressOfPlane(pb, p)!, bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, p)
            let pw = CVPixelBufferGetWidthOfPlane(pb, p), ph = CVPixelBufferGetHeightOfPlane(pb, p)
            let sx = W / pw, sy = H / ph
            for y in 0..<ph {
                let row = base.advanced(by: y * bpr)
                for x in 0..<pw {
                    if p == 0 {
                        let v = luma(x, y)
                        if tenBit { row.storeBytes(of: UInt16(v) << 8, toByteOffset: x * 2, as: UInt16.self) } else { row.storeBytes(of: v, toByteOffset: x, as: UInt8.self) }
                    } else {
                        for c in 0..<2 {
                            let v = chroma(x * sx, y * sy, c)
                            if tenBit { row.storeBytes(of: UInt16(v) << 8, toByteOffset: (x * 2 + c) * 2, as: UInt16.self) } else { row.storeBytes(of: v, toByteOffset: x * 2 + c, as: UInt8.self) }
                        }
                    }
                }
            }
        }
    } else {  // yuvs: Y0 Cb Y1 Cr
        let base = CVPixelBufferGetBaseAddress(pb)!, bpr = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<H {
            let row = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self)
            for x in 0..<W { row[x * 2] = luma(x, y); row[x * 2 + 1] = chroma(x & ~1, y, x & 1) }
        }
    }
}

struct Config { let name: String; let codec: CMVideoCodecType; let profile: CFString?; let pix: OSType; let lowLatency: Bool; var extra: [(CFString, Any)] = [] }

func run(_ c: Config, frames: Int = 120) {
    print("\n## \(c.name)  [input \(fourcc(c.pix))]")
    var spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
    if c.lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
    var s: VTCompressionSession?
    let st = VTCompressionSessionCreate(allocator: nil, width: Int32(W), height: Int32(H), codecType: c.codec, encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
    guard st == noErr, let s else { print("  create FAILED \(st)"); return }
    var props: [(CFString, Any)] = [
        (kVTCompressionPropertyKey_RealTime, true), (kVTCompressionPropertyKey_AllowFrameReordering, false),
        (kVTCompressionPropertyKey_AverageBitRate, 20_000_000), (kVTCompressionPropertyKey_ExpectedFrameRate, 60),
        (kVTCompressionPropertyKey_MaxKeyFrameInterval, 36000), (kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, true),
    ]
    if let p = c.profile { props.append((kVTCompressionPropertyKey_ProfileLevel, p)) }
    props += c.extra
    for (k, v) in props { let r = VTSessionSetProperty(s, key: k, value: v as CFTypeRef); if r != noErr { print("  set \(k) FAILED \(r)") } }
    let pr = VTCompressionSessionPrepareToEncodeFrames(s)
    if pr != noErr { print("  prepare FAILED \(pr)"); return }

    var pool = [CVPixelBuffer]()
    for i in 0..<8 {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, W, H, c.pix, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        guard let pb else { print("  pixel buffer create failed"); return }
        fill(pb, frame: i); pool.append(pb)
    }
    let lock = NSLock()
    var enc = [Double](), decT = [Double](), sizes = [Int](), keys = 0, errs = 0, firstErr: OSStatus = 0, outFmt = "", order = [Int64]()
    var dec: VTDecompressionSession?
    let start = now()
    for i in 0..<frames {
        let due = start + Double(i) / 60.0
        let wait = due - now(); if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        let t0 = now()
        let fp: CFDictionary? = (i == 60) ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let r = VTCompressionSessionEncodeFrame(s, imageBuffer: pool[i % pool.count], presentationTimeStamp: CMTime(value: Int64(i), timescale: 60), duration: .invalid, frameProperties: fp, infoFlagsOut: nil) { status, _, sb in
            let t1 = now()
            guard status == noErr, let sb else { lock.lock(); errs += 1; if firstErr == 0 { firstErr = status }; lock.unlock(); return }
            var isKey = true
            if let a = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]], let ns = a.first?[kCMSampleAttachmentKey_NotSync] as? Bool { isKey = !ns }
            if dec == nil, let fd = CMSampleBufferGetFormatDescription(sb) {
                VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &dec)
                if let dec { VTSessionSetProperty(dec, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
            }
            var dt = Double.nan
            if let dec {
                let d0 = now()
                VTDecompressionSessionDecodeFrame(dec, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { ds, _, img, _, _ in
                    if ds == noErr, let img { dt = (now() - d0) * 1000; if outFmt.isEmpty { outFmt = fourcc(CVPixelBufferGetPixelFormatType(img)) } }
                }
            }
            lock.lock()
            enc.append((t1 - t0) * 1000); if !dt.isNaN { decT.append(dt) }
            sizes.append(CMSampleBufferGetTotalSampleSize(sb)); if isKey { keys += 1 }
            order.append(CMSampleBufferGetPresentationTimeStamp(sb).value)
            lock.unlock()
        }
        if r != noErr { lock.lock(); errs += 1; if firstErr == 0 { firstErr = r }; lock.unlock() }
    }
    VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
    VTCompressionSessionInvalidate(s)
    lock.lock(); defer { lock.unlock() }
    if errs > 0 { print("  encode errors=\(errs) first=\(firstErr)") }
    guard !sizes.isEmpty else { print("  no output"); return }
    let inOrder = order == order.sorted()
    let nonKey = sizes.sorted()
    print(String(format: "  frames=%d keyframes=%d inOrder=%@ decodedAs=%@", sizes.count, keys, inOrder ? "yes" : "NO", outFmt))
    print(String(format: "  encode p50=%.2f p95=%.2f max=%.2f ms | decode p50=%.2f p95=%.2f ms", pct(enc, 0.5), pct(enc, 0.95), enc.max()!, pct(decT, 0.5), pct(decT, 0.95)))
    print(String(format: "  bitrate=%.1f Mbps | frame bytes p50=%d max=%d", Double(sizes.reduce(0, +)) * 8 / (Double(sizes.count) / 60) / 1e6, nonKey[nonKey.count / 2], nonKey.last!))
}

let nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
let yuvs = kCVPixelFormatType_422YpCbCr8_yuvs
let p422_8 = kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange
let p422_10 = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
let hevc = kCMVideoCodecType_HEVC, h264 = kCMVideoCodecType_H264
let main = kVTProfileLevel_HEVC_Main_AutoLevel, m422 = kVTProfileLevel_HEVC_Main42210_AutoLevel
run(Config(name: "HEVC Main", codec: hevc, profile: main, pix: nv12, lowLatency: false))
run(Config(name: "HEVC Main + low-latency rate control", codec: hevc, profile: main, pix: nv12, lowLatency: true))
run(Config(name: "HEVC Main 4:2:2 10, yuvs input", codec: hevc, profile: m422, pix: yuvs, lowLatency: false))
run(Config(name: "HEVC Main 4:2:2 10, 8-bit biplanar 4:2:2 input", codec: hevc, profile: m422, pix: p422_8, lowLatency: false))
run(Config(name: "HEVC Main 4:2:2 10, 10-bit biplanar 4:2:2 input", codec: hevc, profile: m422, pix: p422_10, lowLatency: false))
run(Config(name: "HEVC Main 4:2:2 10 + low-latency rate control", codec: hevc, profile: m422, pix: p422_10, lowLatency: true))
run(Config(name: "HEVC Main, yuvs input (encoder converts to 4:2:0)", codec: hevc, profile: main, pix: yuvs, lowLatency: false))
run(Config(name: "H.264 High + low-latency rate control", codec: h264, profile: kVTProfileLevel_H264_High_AutoLevel, pix: nv12, lowLatency: true))
run(Config(name: "H.264 High", codec: h264, profile: kVTProfileLevel_H264_High_AutoLevel, pix: nv12, lowLatency: false))

// Phase 0 spike: capture -> HEVC encode -> decode on one Mac, with per-stage timing.
// Optional --flash: toggles a patch on the display feeding the capture card and
// times how long the change takes to arrive as a captured frame.
import AVFoundation
import VideoToolbox
import AppKit

let args = CommandLine.arguments
func opt(_ name: String, _ def: String) -> String {
    if let i = args.firstIndex(of: "--" + name), i + 1 < args.count { return args[i + 1] }
    return def
}
let wantFmt = opt("fmt", "420v")            // capture format: 420v | yuvs
let seconds = Double(opt("seconds", "6"))!
let bitrate = Int(opt("bitrate", "20000000"))!
let profile = opt("profile", "main")        // main | main10 | main422
let codecName = opt("codec", "hevc")        // hevc | h264
let lowLatency = args.contains("--lowlatency")
let flash = args.contains("--flash")
let flashPeriod = Double(opt("flashperiod", "0.35"))!
let recordPath = opt("record", "")          // dump raw captured frames to this file
let recordCount = Int(opt("recordframes", "90"))!

func fourcc(_ c: FourCharCode) -> String {
    let b = [UInt8((c >> 24) & 0xff), UInt8((c >> 16) & 0xff), UInt8((c >> 8) & 0xff), UInt8(c & 0xff)]
    return String(bytes: b, encoding: .ascii) ?? "\(c)"
}
func hostNow() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
func pct(_ v: [Double], _ p: Double) -> Double {
    if v.isEmpty { return .nan }
    let s = v.sorted(); return s[min(s.count - 1, Int(Double(s.count) * p))]
}
func line(_ name: String, _ v: [Double]) {
    print(String(format: "  %-34s n=%-4d p50=%6.2f  p95=%6.2f  max=%6.2f ms", name, v.count, pct(v, 0.5), pct(v, 0.95), v.max() ?? .nan))
}

final class Pipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let lock = NSLock()
    var enc: VTCompressionSession?
    var dec: VTDecompressionSession?
    var delivery = [Double](), encode = [Double](), decode = [Double](), total = [Double]()
    var bytes = [Int](), keyframes = 0, captured = 0, dropped = 0, encErr = 0, decErr = 0
    var firstPTS = 0.0, lastPTS = 0.0
    var lumaMin = 255.0, lumaMax = 0.0
    var flashLat = [Double](), pending = false, targetWhite = false, toggleTime = 0.0
    var reportedCapture = false, reportedDecode = false
    var recorded = [Data](), recordHeader = Data()

    // Raw corpus: 16-byte header (magic MXRW, fourcc, width, height as big-endian u32), then tightly packed frames.
    func record(_ pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if recordHeader.isEmpty {
            for v in [UInt32(0x4D585257), CVPixelBufferGetPixelFormatType(pb), UInt32(w), UInt32(h)] {
                withUnsafeBytes(of: v.bigEndian) { recordHeader.append(contentsOf: $0) }
            }
        }
        var d = Data()
        if CVPixelBufferIsPlanar(pb) {
            for p in 0..<CVPixelBufferGetPlaneCount(pb) {
                let base = CVPixelBufferGetBaseAddressOfPlane(pb, p)!, bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, p)
                for y in 0..<CVPixelBufferGetHeightOfPlane(pb, p) { d.append(Data(bytes: base.advanced(by: y * bpr), count: w)) }
            }
        } else {
            let base = CVPixelBufferGetBaseAddress(pb)!, bpr = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<h { d.append(Data(bytes: base.advanced(by: y * bpr), count: w * 2)) }
        }
        recorded.append(d)
    }

    func setupEncoder(width: Int32, height: Int32) {
        var spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
        let codec = codecName == "h264" ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: width, height: height, codecType: codec,
                                            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                                            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                            compressionSessionOut: &s)
        print("encoder create (\(codecName), lowLatency=\(lowLatency)): status=\(st)")
        guard st == noErr, let s else { exit(2) }
        func set(_ k: CFString, _ v: Any) {
            let r = VTSessionSetProperty(s, key: k, value: v as CFTypeRef)
            if r != noErr { print("  set \(k) -> FAILED \(r)") }
        }
        set(kVTCompressionPropertyKey_RealTime, true)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, 60)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 36000)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, true)
        if codecName == "hevc" {
            let p: CFString = profile == "main422" ? kVTProfileLevel_HEVC_Main42210_AutoLevel
                : profile == "main10" ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel
            set(kVTCompressionPropertyKey_ProfileLevel, p)
        }
        func prop(_ k: CFString) -> String {
            var v: Unmanaged<CFTypeRef>?
            let r = withUnsafeMutablePointer(to: &v) { VTSessionCopyProperty(s, key: k, allocator: nil, valueOut: $0) }
            guard r == noErr, let v else { return "? (\(r))" }
            return "\(v.takeRetainedValue())"
        }
        print("  hardware=\(prop(kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder)) encoderID=\(prop(kVTCompressionPropertyKey_EncoderID))")
        VTCompressionSessionPrepareToEncodeFrames(s)
        enc = s
    }

    func meanLuma(_ pb: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let type = CVPixelBufferGetPixelFormatType(pb)
        var base: UnsafeMutableRawPointer?, bpr = 0, step = 1, off = 0
        if CVPixelBufferIsPlanar(pb) {
            base = CVPixelBufferGetBaseAddressOfPlane(pb, 0); bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        } else {
            base = CVPixelBufferGetBaseAddress(pb); bpr = CVPixelBufferGetBytesPerRow(pb); step = 2
            off = (type == kCVPixelFormatType_422YpCbCr8) ? 1 : 0   // 2vuy: Y is the odd byte; yuvs: even
        }
        guard let base else { return 0 }
        var sum = 0, n = 0
        for y in stride(from: h / 2 - 32, to: h / 2 + 32, by: 4) {
            let row = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: w / 2 - 32, to: w / 2 + 32, by: 4) { sum += Int(row[x * step + off]); n += 1 }
        }
        return Double(sum) / Double(n)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        lock.lock(); dropped += 1; lock.unlock()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let arrival = hostNow()
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !reportedCapture {
            reportedCapture = true
            print("first captured frame: \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) pixfmt=\(fourcc(CVPixelBufferGetPixelFormatType(pb))) planar=\(CVPixelBufferIsPlanar(pb))")
            setupEncoder(width: Int32(CVPixelBufferGetWidth(pb)), height: Int32(CVPixelBufferGetHeight(pb)))
        }
        let luma = meanLuma(pb)
        if !recordPath.isEmpty && recorded.count < recordCount && captured >= 30 { record(pb) }
        lock.lock()
        captured += 1
        if firstPTS == 0 { firstPTS = pts.seconds }
        lastPTS = pts.seconds
        delivery.append((arrival - pts.seconds) * 1000)
        lumaMin = min(lumaMin, luma); lumaMax = max(lumaMax, luma)
        if pending && ((targetWhite && luma > 150) || (!targetWhite && luma < 70)) {
            flashLat.append((arrival - toggleTime) * 1000); pending = false
        }
        lock.unlock()

        guard let enc else { return }
        let t0 = hostNow()
        let st = VTCompressionSessionEncodeFrame(enc, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
                                                 frameProperties: nil, infoFlagsOut: nil) { [self] status, _, sbuf in
            let t1 = hostNow()
            guard status == noErr, let sbuf else { lock.lock(); encErr += 1; lock.unlock(); return }
            var isKey = true
            if let arr = CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: false) as? [[CFString: Any]],
               let notSync = arr.first?[kCMSampleAttachmentKey_NotSync] as? Bool { isKey = !notSync }
            let size = CMSampleBufferGetTotalSampleSize(sbuf)
            if dec == nil, let fd = CMSampleBufferGetFormatDescription(sbuf) {
                let dspec = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary
                var d: VTDecompressionSession?
                let r = VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: dspec,
                                                     imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &d)
                print("decoder create: status=\(r)")
                if let d { VTSessionSetProperty(d, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
                dec = d
            }
            guard let dec else { return }
            let d0 = hostNow()
            let ds = VTDecompressionSessionDecodeFrame(dec, sampleBuffer: sbuf, flags: [], infoFlagsOut: nil) { [self] dstatus, _, img, _, _ in
                let d1 = hostNow()
                lock.lock(); defer { lock.unlock() }
                guard dstatus == noErr, let img else { decErr += 1; return }
                if !reportedDecode {
                    reportedDecode = true
                    print("first decoded frame: \(CVPixelBufferGetWidth(img))x\(CVPixelBufferGetHeight(img)) pixfmt=\(fourcc(CVPixelBufferGetPixelFormatType(img)))")
                }
                encode.append((t1 - t0) * 1000); decode.append((d1 - d0) * 1000)
                total.append((d1 - arrival) * 1000)
                bytes.append(size); if isKey { keyframes += 1 }
            }
            if ds != noErr { lock.lock(); decErr += 1; lock.unlock() }
        }
        if st != noErr { lock.lock(); encErr += 1; lock.unlock() }
    }

    func report() {
        lock.lock(); defer { lock.unlock() }
        let span = lastPTS - firstPTS
        print("\nresults: captured=\(captured) dropped=\(dropped) encErr=\(encErr) decErr=\(decErr) fps=\(String(format: "%.2f", span > 0 ? Double(captured - 1) / span : 0)) keyframes=\(keyframes)")
        print(String(format: "  centre luma range %.0f..%.0f", lumaMin, lumaMax))
        line("capture PTS -> delivered", delivery)
        line("encode", encode)
        line("decode", decode)
        line("delivered -> decoded (total)", total)
        if !bytes.isEmpty {
            let tot = bytes.reduce(0, +)
            let sorted = bytes.sorted()
            print(String(format: "  bitrate=%.2f Mbps  frame bytes p50=%d max=%d", Double(tot) * 8 / max(span, 0.001) / 1e6, sorted[sorted.count / 2], sorted.last!))
        }
        if flash { line("screen toggle -> frame delivered", flashLat) }
        if !recordPath.isEmpty {
            var out = recordHeader; for d in recorded { out.append(d) }
            do { try out.write(to: URL(fileURLWithPath: recordPath)); print("  recorded \(recorded.count) frames (\(out.count / 1_000_000) MB) -> \(recordPath)") }
            catch { print("  record failed: \(error)") }
        }
    }
}

// --- main ---
let sem = DispatchSemaphore(value: 0)
var granted = false
AVCaptureDevice.requestAccess(for: .video) { g in granted = g; sem.signal() }
sem.wait()
print("camera access granted=\(granted)")
guard granted else { exit(3) }

let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
guard let device = devices.first(where: { $0.localizedName.contains(opt("device", "HD60")) }) else { print("device not found: \(devices.map(\.localizedName))"); exit(4) }
guard let format = device.formats.first(where: { fourcc(CMFormatDescriptionGetMediaSubType($0.formatDescription)) == wantFmt }) else { print("format \(wantFmt) not offered"); exit(5) }

let session = AVCaptureSession()
let pipeline = Pipeline()
session.beginConfiguration()
let input = try AVCaptureDeviceInput(device: device)
session.addInput(input)
let output = AVCaptureVideoDataOutput()
output.alwaysDiscardsLateVideoFrames = true
output.videoSettings = [:]                    // deliver the device-native pixel format, no conversion
output.setSampleBufferDelegate(pipeline, queue: DispatchQueue(label: "capture", qos: .userInteractive))
session.addOutput(output)
session.commitConfiguration()
try device.lockForConfiguration()
device.activeFormat = format
// The card advertises 60.00024 fps, and a duration outside the range (such as 1/60 s) raises an exception.
if let fastest = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
    device.activeVideoMinFrameDuration = fastest.minFrameDuration
    device.activeVideoMaxFrameDuration = fastest.minFrameDuration
}
device.unlockForConfiguration()
print("capturing \(device.localizedName) fmt=\(wantFmt) for \(seconds)s")

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
var window: NSWindow?
if flash {
    for s in NSScreen.screens { print("screen: \(s.localizedName) frame=\(s.frame) maxFPS=\(s.maximumFramesPerSecond)") }
    let screen = NSScreen.screens.first(where: { $0.localizedName.contains("Elgato") || $0.localizedName.contains("HD60") }) ?? NSScreen.screens.last!
    print("flash patch on screen: \(screen.localizedName)")
    let side: CGFloat = 320
    let r = NSRect(x: screen.frame.midX - side / 2, y: screen.frame.midY - side / 2, width: side, height: side)
    let w = NSWindow(contentRect: r, styleMask: .borderless, backing: .buffered, defer: false)
    w.level = .screenSaver
    w.ignoresMouseEvents = true
    w.contentView!.wantsLayer = true
    w.contentView!.layer!.backgroundColor = NSColor.black.cgColor
    w.orderFrontRegardless()
    window = w
    Timer.scheduledTimer(withTimeInterval: flashPeriod, repeats: true) { _ in
        pipeline.lock.lock()
        let white = !pipeline.targetWhite
        pipeline.lock.unlock()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        w.contentView!.layer!.backgroundColor = (white ? NSColor.white : NSColor.black).cgColor
        CATransaction.commit(); CATransaction.flush()
        let t = hostNow()
        pipeline.lock.lock(); pipeline.targetWhite = white; pipeline.toggleTime = t; pipeline.pending = true; pipeline.lock.unlock()
    }
}
session.startRunning()
DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
    session.stopRunning()
    if let e = pipeline.enc { VTCompressionSessionCompleteFrames(e, untilPresentationTimeStamp: .invalid) }
    pipeline.report()
    exit(0)
}
app.run()

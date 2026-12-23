import Foundation
import CoreVideo
import MatrixTransport

/// Something that produces uncompressed frames with capture timestamps on the host clock.
public protocol FrameSource: AnyObject {
    var width: Int { get }
    var height: Int { get }
    var fps: Double { get }
    /// Start delivering frames. The handler is called on a source-owned queue.
    func start(_ handler: @escaping (CVPixelBuffer, UInt64) -> Void) throws
    func stop()
}

/// A source that can capture fewer frames a second than it was built for, and more again later,
/// while it runs: capturing what nobody will be shown is the costliest part of a frame never sent.
public protocol RateAdjustableSource: FrameSource {
    /// Capture at most `fps` frames a second (never more than `self.fps`). Safe from any thread.
    func setFrameRate(_ fps: Double)
}

/// A source whose picture can change size while it runs, and that notices. It keeps delivering the
/// old size; whoever uses it builds it again.
public protocol ResizingSource: FrameSource {
    /// Called once, on any thread. Set before `start`.
    var onResize: (() -> Void)? { get set }
}

/// A source that already knows how much of each picture changed, so the server need not compare
/// every sample of every frame to find out (see `FrameChangeDetector`).
public protocol ChangeReportingSource: FrameSource {
    /// As `start`, with the share of the picture that changed since the previous frame: 0 for a
    /// frame identical to the one before, up to 1. It must never be 0 for a frame that differs.
    func start(reportingChanges handler: @escaping (CVPixelBuffer, UInt64, Double) -> Void) throws
}

public enum PixelBuffers {
    public static func make(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        return pb
    }

    /// Mean of the luma plane's centre region, for tests and signal checks.
    public static func centreLuma(_ pb: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let planar = CVPixelBufferIsPlanar(pb)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(pb, 0) : CVPixelBufferGetBaseAddress(pb) else { return 0 }
        let bpr = planar ? CVPixelBufferGetBytesPerRowOfPlane(pb, 0) : CVPixelBufferGetBytesPerRow(pb)
        let type = CVPixelBufferGetPixelFormatType(pb)
        let tenBit = type == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange || type == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let step = planar ? (tenBit ? 2 : 1) : 2
        let off = planar ? (tenBit ? 1 : 0) : (type == kCVPixelFormatType_422YpCbCr8 ? 1 : 0)
        var sum = 0, n = 0
        for y in stride(from: max(0, h / 2 - 16), to: min(h, h / 2 + 16), by: 2) {
            let row = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: max(0, w / 2 - 16), to: min(w, w / 2 + 16), by: 2) { sum += Int(row[x * step + off]); n += 1 }
        }
        return n == 0 ? 0 : Double(sum) / Double(n)
    }
}

/// Paces a handler at a fixed frame rate using absolute deadlines, so timer jitter does not accumulate.
final class FramePacer {
    private let queue: DispatchQueue
    private var timer: DispatchSourceTimer?
    init(label: String) { queue = DispatchQueue(label: label, qos: .userInteractive) }
    func start(fps: Double, _ tick: @escaping (Int) -> Void) {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        var n = 0
        t.schedule(deadline: .now(), repeating: 1.0 / fps, leeway: .microseconds(200))
        t.setEventHandler { tick(n); n += 1 }
        timer = t; t.resume()
    }
    func stop() { timer?.cancel(); timer = nil }
}

/// Synthetic desktop-like content: text-like rows, a moving block and coloured edges.
/// Needs no hardware or permissions, so the whole pipeline can be tested anywhere.
public final class TestPatternSource: FrameSource {
    public let width: Int, height: Int, fps: Double
    private let format: OSType
    private var frames = [CVPixelBuffer]()
    private let pacer = FramePacer(label: "matrix.testpattern")

    /// - Parameter calm: only a small square moves between frames, like a desktop with a blinking
    ///   cursor. The default pattern changes large areas every frame, which is a demanding worst case.
    public init(width: Int = 1920, height: Int = 1080, fps: Double = 60, format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                variants: Int = 12, calm: Bool = false) {
        self.width = width; self.height = height; self.fps = fps; self.format = format
        for i in 0..<variants {
            if let pb = PixelBuffers.make(width: width, height: height, format: format) {
                TestPatternSource.render(pb, frame: i, variants: variants, calm: calm); frames.append(pb)
            }
        }
    }

    public func start(_ handler: @escaping (CVPixelBuffer, UInt64) -> Void) throws {
        guard !frames.isEmpty else { throw MediaError.source("could not allocate test pattern frames") }
        let frames = self.frames
        pacer.start(fps: fps) { n in handler(frames[n % frames.count], hostMicros()) }
    }

    public func stop() { pacer.stop() }

    /// Brightness of the centre block for a given variant; lets tests verify decoded content.
    public static func centreValue(frame: Int, variants: Int) -> UInt8 { UInt8(40 + (frame % variants) * (180 / max(1, variants - 1))) }

    static func render(_ pb: CVPixelBuffer, frame: Int, variants: Int, calm: Bool = false) {
        CVPixelBufferLockBaseAddress(pb, []); defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let type = CVPixelBufferGetPixelFormatType(pb)
        let tenBit = type == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange || type == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let centre = centreValue(frame: calm ? 0 : frame, variants: variants)
        let blockX = calm ? w / 4 : (frame * max(1, w / (variants * 2))) % max(1, w - w / 8)
        let dotX = 40 + frame * 6, dotY = h - 80
        func luma(_ x: Int, _ y: Int) -> UInt8 {
            if calm && x >= dotX && x < dotX + 24 && y >= dotY && y < dotY + 24 { return 20 }            // the only thing that moves
            if abs(x - w / 2) < w / 16 && abs(y - h / 2) < h / 16 { return centre }                      // flat centre block
            if x >= blockX && x < blockX + w / 8 && y >= h / 8 && y < h / 4 { return UInt8(60 + (x + y) % 150) }   // moving block
            if (y / 12) % 2 == 0 && y % 12 > 2 && y % 12 < 10 { return ((x * 7 + (y / 12) * 13) % 5 < 2) ? 30 : 225 }  // "text"
            return 225
        }
        func chroma(_ x: Int, _ y: Int, _ c: Int) -> UInt8 {
            if abs(x - w / 2) < w / 16 && abs(y - h / 2) < h / 16 { return 128 }
            return ((x / 3) % 2 == 0 && y % 40 < 20) ? (c == 0 ? 90 : 200) : 128
        }
        if CVPixelBufferIsPlanar(pb) {
            for p in 0..<CVPixelBufferGetPlaneCount(pb) {
                let base = CVPixelBufferGetBaseAddressOfPlane(pb, p)!, bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, p)
                let pw = CVPixelBufferGetWidthOfPlane(pb, p), ph = CVPixelBufferGetHeightOfPlane(pb, p)
                let sx = max(1, w / pw), sy = max(1, h / ph)
                for y in 0..<ph {
                    let row = base.advanced(by: y * bpr)
                    for x in 0..<pw {
                        if p == 0 {
                            let v = luma(x, y)
                            if tenBit { row.storeBytes(of: UInt16(v) << 8, toByteOffset: x * 2, as: UInt16.self) }
                            else { row.storeBytes(of: v, toByteOffset: x, as: UInt8.self) }
                        } else {
                            for c in 0..<2 {
                                let v = chroma(x * sx, y * sy, c)
                                if tenBit { row.storeBytes(of: UInt16(v) << 8, toByteOffset: (x * 2 + c) * 2, as: UInt16.self) }
                                else { row.storeBytes(of: v, toByteOffset: x * 2 + c, as: UInt8.self) }
                            }
                        }
                    }
                }
            }
        } else {            // packed yuvs: Y0 Cb Y1 Cr
            let base = CVPixelBufferGetBaseAddress(pb)!, bpr = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<h {
                let row = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self)
                for x in 0..<w { row[x * 2] = luma(x, y); row[x * 2 + 1] = chroma(x & ~1, y, x & 1) }
            }
        }
    }
}

/// Replays a raw capture recorded by the spike tool (`--record`), looping forever.
/// File layout: 16-byte header (magic "MXRW", fourcc, width, height as big-endian u32), then tightly packed frames.
public final class FileSource: FrameSource {
    public let width: Int, height: Int, fps: Double
    public let format: OSType
    public let frameCount: Int
    private let data: Data
    private let frameSize: Int
    private let pacer = FramePacer(label: "matrix.filesource")

    public init(path: String, fps: Double = 60) throws {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe), d.count >= 16 else {
            throw MediaError.source("cannot read \(path)")
        }
        func u32(_ o: Int) -> UInt32 { d.subdata(in: o..<(o + 4)).reduce(0) { $0 << 8 | UInt32($1) } }
        guard u32(0) == 0x4D58_5257 else { throw MediaError.source("\(path) is not a Matrix raw capture") }
        format = u32(4); width = Int(u32(8)); height = Int(u32(12)); self.fps = fps
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: frameSize = width * height * 3 / 2
        case kCVPixelFormatType_422YpCbCr8_yuvs, kCVPixelFormatType_422YpCbCr8: frameSize = width * height * 2
        default: throw MediaError.source("unsupported pixel format in \(path)")
        }
        frameCount = (d.count - 16) / frameSize
        guard frameCount > 0 else { throw MediaError.source("\(path) contains no complete frame") }
        data = d
    }

    public func frame(_ index: Int) -> CVPixelBuffer? {
        guard let pb = PixelBuffers.make(width: width, height: height, format: format) else { return nil }
        CVPixelBufferLockBaseAddress(pb, []); defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        var offset = 16 + (index % frameCount) * frameSize
        data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            if CVPixelBufferIsPlanar(pb) {
                for p in 0..<CVPixelBufferGetPlaneCount(pb) {
                    let base = CVPixelBufferGetBaseAddressOfPlane(pb, p)!, bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, p)
                    for y in 0..<CVPixelBufferGetHeightOfPlane(pb, p) {
                        memcpy(base.advanced(by: y * bpr), src.baseAddress! + offset, width); offset += width
                    }
                }
            } else {
                let base = CVPixelBufferGetBaseAddress(pb)!, bpr = CVPixelBufferGetBytesPerRow(pb)
                for y in 0..<height { memcpy(base.advanced(by: y * bpr), src.baseAddress! + offset, width * 2); offset += width * 2 }
            }
        }
        return pb
    }

    public func start(_ handler: @escaping (CVPixelBuffer, UInt64) -> Void) throws {
        pacer.start(fps: fps) { [weak self] n in
            guard let self, let pb = self.frame(n) else { return }
            handler(pb, hostMicros())
        }
    }

    public func stop() { pacer.stop() }
}

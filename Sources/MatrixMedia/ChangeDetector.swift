import Foundation
import CoreVideo

/// Tells whether a captured frame differs from the one before it.
///
/// A machine being managed sits still most of the time. Frames identical to the previous one need
/// not be encoded or sent at all, which takes an idle screen's bandwidth to nearly nothing. The
/// comparison is over every visible sample, so a single changed pixel counts as a change.
public struct FrameChangeDetector {
    /// The picture is hashed in this many horizontal bands, so the share that changed can be estimated.
    public static let bands = 64
    private var last: [UInt64]?
    public init() {}

    /// One hash per horizontal band, over every plane's visible bytes (row padding is skipped; it may hold anything).
    static func fingerprint(_ pb: CVPixelBuffer) -> [UInt64] {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        var out = [UInt64](repeating: 0x9E37_79B9_7F4A_7C15, count: bands)
        let k: UInt64 = 0xFF51_AFD7_ED55_8CCD
        /// Hash one row with four independent lanes (so the multiplies overlap in the pipeline) and fold it into its band.
        func mix(_ base: UnsafeRawPointer, _ count: Int, into band: Int) {
            var h0: UInt64 = 0xC2B2_AE3D_27D4_EB4F, h1: UInt64 = 0x1656_67B1_9E37_79F9, h2: UInt64 = 0x27D4_EB2F_1656_67C5, h3: UInt64 = 0x8563_9CB1_2F4A_7C15
            var i = 0
            while i + 32 <= count {
                h0 = (h0 ^ base.loadUnaligned(fromByteOffset: i, as: UInt64.self)) &* k
                h1 = (h1 ^ base.loadUnaligned(fromByteOffset: i + 8, as: UInt64.self)) &* k
                h2 = (h2 ^ base.loadUnaligned(fromByteOffset: i + 16, as: UInt64.self)) &* k
                h3 = (h3 ^ base.loadUnaligned(fromByteOffset: i + 24, as: UInt64.self)) &* k
                h0 ^= h0 >> 29; h1 ^= h1 >> 31; h2 ^= h2 >> 30; h3 ^= h3 >> 28
                i += 32
            }
            while i < count { h0 = (h0 ^ UInt64(base.load(fromByteOffset: i, as: UInt8.self))) &* k; h0 ^= h0 >> 29; i += 1 }
            var folded = (out[band] ^ h0) &* k
            folded = (folded ^ h1) &* k; folded = (folded ^ h2) &* k; folded = (folded ^ h3) &* k
            out[band] = folded ^ (folded >> 32)
        }
        if CVPixelBufferIsPlanar(pb) {
            let type = CVPixelBufferGetPixelFormatType(pb)
            let narrow: Set<OSType> = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                       kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange]
            let wide: Set<OSType> = [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                                     kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange]
            for p in 0..<CVPixelBufferGetPlaneCount(pb) {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, p) else { continue }
                let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, p), rows = CVPixelBufferGetHeightOfPlane(pb, p)
                // Bytes actually used per row: luma is one sample per pixel, chroma planes interleave two per sample.
                // For a layout not known here the whole row is hashed; padding can then only cause a
                // false "changed", never a missed change.
                let bytesPerSample = narrow.contains(type) ? 1 : wide.contains(type) ? 2 : 0
                let used = bytesPerSample == 0 ? bpr : min(bpr, CVPixelBufferGetWidthOfPlane(pb, p) * (p == 0 ? 1 : 2) * bytesPerSample)
                for y in 0..<rows { mix(UnsafeRawPointer(base) + y * bpr, used, into: y * bands / max(1, rows)) }
            }
        } else if let base = CVPixelBufferGetBaseAddress(pb) {
            let bpr = CVPixelBufferGetBytesPerRow(pb), rows = CVPixelBufferGetHeight(pb)
            let type = CVPixelBufferGetPixelFormatType(pb)
            let packed422 = type == kCVPixelFormatType_422YpCbCr8_yuvs || type == kCVPixelFormatType_422YpCbCr8
            let used = packed422 ? min(bpr, CVPixelBufferGetWidth(pb) * 2) : bpr
            for y in 0..<rows { mix(UnsafeRawPointer(base) + y * bpr, used, into: y * bands / max(1, rows)) }
        }
        return out
    }

    /// The share of the picture's bands that differ from the previous frame: 0 when identical, 1 for
    /// the first frame. Any changed sample makes its band count, so 0 really means nothing changed.
    public mutating func changedFraction(_ pb: CVPixelBuffer) -> Double {
        let f = FrameChangeDetector.fingerprint(pb)
        defer { last = f }
        guard let l = last, l.count == f.count else { return 1 }
        var n = 0
        for i in 0..<f.count where f[i] != l[i] { n += 1 }
        return Double(n) / Double(f.count)
    }

    /// True if `pb` differs from the previous frame given to this detector (and for the first frame).
    public mutating func changed(_ pb: CVPixelBuffer) -> Bool { changedFraction(pb) > 0 }
}

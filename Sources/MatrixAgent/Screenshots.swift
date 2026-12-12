import Foundation
import CoreImage
import CoreVideo
import ImageIO
import UniformTypeIdentifiers

/// The size a screenshot is sent at, and the space the pointer tools' coordinates are in.
///
/// Claude reads an image at most 1568 pixels on its long edge and 1568 visual tokens (a token per
/// 28 × 28 pixels; newer models allow more), and shrinks a larger one before it looks, so that
/// positions it reads off the picture would be in a space the server does not know about. Sending
/// the picture at the size it will be read at keeps the two the same: x and y in the tools are
/// pixels of the last screenshot.
public enum ScreenshotSize {
    public static let standardEdge = 1568, standardTokens = 1568
    public static let highEdge = 2576, highTokens = 4784

    /// The largest size with the same shape that fits both limits (the picture's own size if it does).
    public static func fit(width: Int, height: Int, maxEdge: Int = standardEdge, maxTokens: Int = standardTokens) -> (width: Int, height: Int) {
        func up28(_ v: Int) -> Int { (v + 27) / 28 }
        func fits(_ w: Int, _ h: Int) -> Bool { up28(w) * 28 <= maxEdge && up28(h) * 28 <= maxEdge && up28(w) * up28(h) <= maxTokens }
        guard width > 0, height > 0 else { return (max(width, 1), max(height, 1)) }
        if fits(width, height) { return (width, height) }
        if height > width { let r = fit(width: height, height: width, maxEdge: maxEdge, maxTokens: maxTokens); return (r.height, r.width) }
        let aspect = Double(width) / Double(height)
        func h(_ w: Int) -> Int { max(Int((Double(w) / aspect).rounded(.toNearestOrEven)), 1) }
        var lo = 1, hi = width                      // lo always fits; hi never does
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if fits(mid, h(mid)) { lo = mid } else { hi = mid }
        }
        return (lo, h(lo))
    }

    /// A position in a picture of `size` as the target's absolute pointer coordinates (0…32767).
    public static func pointer(x: Double, y: Double, in size: (width: Int, height: Int)) -> (x: UInt16, y: UInt16) {
        func axis(_ v: Double, _ n: Int) -> UInt16 {
            let clamped = min(max(v, 0), Double(max(n - 1, 0)))
            // The middle of the pixel named, so that the last pixel maps to the far edge.
            return UInt16(min(32767, max(0, ((clamped + 0.5) / Double(max(n, 1)) * 32767).rounded())))
        }
        return (axis(x, size.width), axis(y, size.height))
    }
}

/// Decoded pictures as PNG or JPEG files.
public enum ImageEncoding {
    public enum Format: String { case png, jpeg }
    private static let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])

    public static func encode(_ pb: CVPixelBuffer, width: Int, height: Int, format: Format, quality: Double = 0.85) throws -> Data {
        var image = CIImage(cvPixelBuffer: pb)
        let sw = Double(width) / image.extent.width, sh = Double(height) / image.extent.height
        if abs(sw - 1) > 0.0001 || abs(sh - 1) > 0.0001 {
            let f = CIFilter(name: "CILanczosScaleTransform")!
            f.setValue(image, forKey: kCIInputImageKey)
            f.setValue(sh, forKey: kCIInputScaleKey)
            f.setValue(sw / sh, forKey: kCIInputAspectRatioKey)
            image = f.outputImage ?? image
        }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let cg = context.createCGImage(image, from: rect, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else {
            throw ToolError("could not render the picture")
        }
        let out = NSMutableData()
        let type = (format == .png ? UTType.png : UTType.jpeg).identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(out, type, 1, nil) else { throw ToolError("could not encode the picture") }
        CGImageDestinationAddImage(dest, cg, format == .jpeg ? [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary : nil)
        guard CGImageDestinationFinalize(dest) else { throw ToolError("could not encode the picture") }
        return out as Data
    }
}

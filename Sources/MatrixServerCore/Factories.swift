import Foundation
import CoreVideo
import CoreGraphics
import MatrixMedia
import MatrixHID

/// Builds real frame sources and HID links from configuration.
public enum Factories {
    static func fourcc(_ s: String?) -> OSType? {
        guard let s, s.utf8.count == 4 else { return nil }
        return s.utf8.reduce(0) { $0 << 8 | OSType($1) }
    }

    public static func source(_ t: TargetConfig) throws -> FrameSource {
        let s = t.source
        switch s.kind {
        case "test":
            return TestPatternSource(width: s.width ?? 1920, height: s.height ?? 1080, fps: s.fps ?? 60,
                                     format: fourcc(s.format) ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                     variants: s.still == true ? 1 : 12, calm: s.calm ?? false)
        case "file":
            guard let path = s.path else { throw MediaError.source("target \(t.id): file source needs a path") }
            return try FileSource(path: (path as NSString).expandingTildeInPath, fps: s.fps ?? 60)
        case "uvc":
            return try UVCSource(match: s.device, pixelFormat: s.format, width: s.width, height: s.height, fps: s.fps)
        case "screen":
            return try ScreenSource(displayID: ScreenSource.resolveDisplay(s.device), width: s.width, height: s.height, fps: s.fps,
                                    pixelFormat: fourcc(s.format) ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, showsCursor: s.cursor ?? true)
        default:
            throw MediaError.source("target \(t.id): unknown source kind \(s.kind)")
        }
    }

    public static func audio(_ t: TargetConfig) throws -> AudioSource {
        guard let a = t.audio else { throw MediaError.source("target \(t.id) has no audio configured") }
        switch a.kind {
        case "tone": return ToneSource(frequency: a.frequency ?? 440)
        case "capture":
            guard let device = a.device else { throw MediaError.source("target \(t.id): capture audio needs a device") }
            return try CaptureAudioSource(match: device)
        default: throw MediaError.source("target \(t.id): unknown audio kind \(a.kind)")
        }
    }

    public static func hid(_ t: TargetConfig, log: @escaping (String) -> Void = { _ in }) -> HIDLink? {
        guard let serial = t.serial else { return nil }
        if serial == "sim" { return SimulatedBridge() }
        if serial == "local" {
            // This Mac's own keyboard and pointer, on whichever of the target's displays is being shown.
            return LocalInputLink(displays: t.sources.map { s in
                { (s.kind == "screen" ? try? ScreenSource.resolveDisplay(s.device) : nil) ?? CGMainDisplayID() }
            })
        }
        do { return try SerialLink(path: serial) } catch { log("target \(t.id): \(error)"); return nil }
    }
}

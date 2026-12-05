import Foundation
import AVFoundation
import MatrixTransport

/// A UVC capture card. Requires camera permission, so the process must be an app bundle with a
/// camera usage description that the user has approved.
public final class UVCSource: NSObject, FrameSource, AVCaptureVideoDataOutputSampleBufferDelegate {
    public private(set) var width: Int
    public private(set) var height: Int
    public private(set) var fps: Double
    private let device: AVCaptureDevice
    private let format: AVCaptureDevice.Format
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "matrix.uvc", qos: .userInteractive)
    private var handler: ((CVPixelBuffer, UInt64) -> Void)?

    /// Pixel format the source will capture in, as a fourcc.
    public var formatName: String { UVCSource.fourcc(CMFormatDescriptionGetMediaSubType(format.formatDescription)) }

    public static func fourcc(_ c: FourCharCode) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8((c >> $0) & 0xff) }, encoding: .ascii) ?? "\(c)"
    }

    public static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
    }

    /// - Parameters:
    ///   - match: substring of the device name, or its unique ID. Nil picks the first external device.
    ///   - pixelFormat: fourcc such as "yuvs" (4:2:2) or "420v". Nil prefers 4:2:2.
    public init(match: String?, pixelFormat: String?, width: Int? = nil, height: Int? = nil, fps: Double? = nil) throws {
        let all = UVCSource.devices()
        guard let d = all.first(where: { match == nil || $0.uniqueID == match || $0.localizedName.localizedCaseInsensitiveContains(match!) }) else {
            throw MediaError.source("no capture device matching \(match ?? "any") (found: \(all.map(\.localizedName)))")
        }
        device = d
        func score(_ f: AVCaptureDevice.Format) -> Int {
            let dim = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let sub = UVCSource.fourcc(CMFormatDescriptionGetMediaSubType(f.formatDescription))
            let maxFps = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            if let pixelFormat, sub != pixelFormat { return -1 }
            if let width, Int(dim.width) != width { return -1 }
            if let height, Int(dim.height) != height { return -1 }
            if let fps, maxFps + 0.5 < fps { return -1 }
            // Prefer uncompressed 4:2:2, then resolution, then frame rate.
            return (sub == "yuvs" || sub == "2vuy" ? 1_000_000_000 : 0) + Int(dim.width) * Int(dim.height) + Int(maxFps)
        }
        guard let best = d.formats.max(by: { score($0) < score($1) }), score(best) >= 0 else {
            throw MediaError.source("\(d.localizedName) offers no format matching the request")
        }
        format = best
        let dim = CMVideoFormatDescriptionGetDimensions(best.formatDescription)
        self.width = Int(dim.width); self.height = Int(dim.height)
        let maxFps = best.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 60
        self.fps = min(fps ?? maxFps, maxFps)
        super.init()
    }

    public func start(_ handler: @escaping (CVPixelBuffer, UInt64) -> Void) throws {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw MediaError.source("camera access has not been granted to this app")
        }
        self.handler = handler
        var started = false
        defer { if !started { stop() } }             // a failed start must not leave inputs attached for the next attempt
        session.beginConfiguration()
        var committed = false
        defer { if !committed { session.commitConfiguration() } }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw MediaError.source("cannot attach \(device.localizedName)") }
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [:]                      // device-native pixel format, no conversion
        output.setSampleBufferDelegate(self, queue: queue)
        session.addOutput(output)
        session.commitConfiguration(); committed = true
        try device.lockForConfiguration()
        device.activeFormat = format
        let duration = UVCSource.frameDuration(fps: fps, ranges: format.videoSupportedFrameRateRanges.map {
            (min: $0.minFrameRate, max: $0.maxFrameRate, shortest: $0.minFrameDuration, longest: $0.maxFrameDuration) })
        if let duration {
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
        }
        device.unlockForConfiguration()
        session.startRunning()
        started = true
    }

    /// The frame duration to ask a device for. AVFoundation raises an Objective-C exception (which
    /// ends the process) for a duration outside the format's ranges, and capture cards advertise
    /// rates such as 60.00024 fps, so 1/60 s is not acceptable there: a rate at the edge of a range
    /// must use the range's own duration. Nil means leave the device's default alone.
    static func frameDuration(fps: Double, ranges: [(min: Double, max: Double, shortest: CMTime, longest: CMTime)]) -> CMTime? {
        func distance(_ r: (min: Double, max: Double, shortest: CMTime, longest: CMTime)) -> Double {
            fps > r.max ? fps - r.max : (fps < r.min ? r.min - fps : 0)
        }
        guard let r = ranges.min(by: { distance($0) < distance($1) }) else { return nil }
        let wanted = CMTime(value: 1, timescale: CMTimeScale(max(1, fps.rounded())))
        if CMTimeCompare(wanted, r.shortest) <= 0 { return r.shortest }
        if CMTimeCompare(wanted, r.longest) >= 0 { return r.longest }
        return wanted
    }

    public func stop() {
        session.stopRunning()
        for i in session.inputs { session.removeInput(i) }
        for o in session.outputs { session.removeOutput(o) }
        handler = nil
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = hostMicros()
        // Capture timestamps are on the host clock; fall back to arrival time if one looks wrong.
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds * 1_000_000
        let stamp = pts.isFinite && pts > 0 && abs(pts - Double(now)) < 1_000_000 ? UInt64(pts) : now
        handler?(pb, stamp)
    }
}

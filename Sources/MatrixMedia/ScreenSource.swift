import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import AppKit
import MatrixTransport

/// The server Mac's own display, captured with ScreenCaptureKit. Lets a Mac share its own screen
/// without a capture card. Needs the Screen Recording permission, which macOS grants per app bundle.
public final class ScreenSource: NSObject, ChangeReportingSource, RateAdjustableSource, ResizingSource, SCStreamOutput, SCStreamDelegate {
    public let width: Int, height: Int, fps: Double
    public let displayID: CGDirectDisplayID
    private let display: SCDisplay
    private let pixelFormat: OSType
    private let showsCursor: Bool
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "matrix.screen", qos: .userInteractive)
    // Guarded by `queue`.
    private var handler: ((CVPixelBuffer, UInt64, Double) -> Void)?
    private var last: CVPixelBuffer?
    private var lastAt: UInt64 = 0
    private var repeater: DispatchSourceTimer?
    public var onResize: (() -> Void)?
    /// The display's size in pixels when this was built; nil where the configuration says what size to capture at.
    private var displaySize: (Int, Int)?
    /// The capture's configuration as last applied, and the rate it was last asked for. Guarded by `queue`.
    private var configuration: SCStreamConfiguration?
    private var running: SCStream?

    /// Displays macOS currently has active, main display first.
    public static func displays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let main = CGMainDisplayID()
        return ids.prefix(Int(count)).sorted { a, b in a == main && b != main }
    }

    /// How many displays are connected, awake or not. A display that is asleep is online but, on
    /// many panels, not active, so `displays()` leaves it out.
    public static func onlineDisplayCount() -> Int {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        return Int(count)
    }

    /// `displays()`, after waking any that are asleep: a display left out because it was dark when
    /// the server started would not be offered at all. Waits at most `timeout` seconds for them.
    public static func displaysWakingSleepers(timeout: TimeInterval = 3) -> [CGDirectDisplayID] {
        var found = displays()
        guard found.count < onlineDisplayCount() || found.isEmpty else { return found }
        DisplayWake.shared.declareUserActivity("Matrix: listing displays to share")
        let deadline = Date() + timeout
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            found = displays()
            if !found.isEmpty && found.count >= onlineDisplayCount() { break }
        }
        return found
    }

    /// What macOS calls a display ("Built-in Retina Display", "DELL U2723QE"), or "Display n" by its
    /// position in `displays()` when it has no name to give. Call on the main thread.
    public static func displayName(_ id: CGDirectDisplayID) -> String {
        let number = NSDeviceDescriptionKey("NSScreenNumber")
        if let screen = NSScreen.screens.first(where: { ($0.deviceDescription[number] as? NSNumber)?.uint32Value == id }) { return screen.localizedName }
        return "Display \((displays().firstIndex(of: id) ?? 0) + 1)"
    }

    /// Resolve a display from configuration: nil or "main" is the main display; "id:<n>" is the
    /// display whose CGDirectDisplayID is n; a bare number is an index into `displays()` (0, 1, …)
    /// if there is such an index, and otherwise a CGDirectDisplayID.
    public static func resolveDisplay(_ match: String?) throws -> CGDirectDisplayID {
        try resolveDisplay(match, among: displays(), main: CGMainDisplayID())
    }

    /// The same, for a given list of displays (main display first).
    ///
    /// A bare number is ambiguous where a display's identifier is itself a small number (with
    /// displays 1 and 5, "1" as an index is display 5). It stays an index first, as configurations
    /// written by hand have always meant it; whatever knows the identifier says "id:<n>".
    public static func resolveDisplay(_ match: String?, among all: [CGDirectDisplayID], main: CGDirectDisplayID) throws -> CGDirectDisplayID {
        guard !all.isEmpty else { throw MediaError.source("no active display") }
        guard let match, match != "main" else { return main }
        if match.hasPrefix("id:") {
            if let n = UInt32(match.dropFirst(3)), all.contains(n) { return n }
        } else if let n = UInt32(match) {
            if Int(n) < all.count { return all[Int(n)] }
            if all.contains(n) { return n }
        }
        throw MediaError.source("no display matching \(match) (active: \(all.map(String.init).joined(separator: ", ")))")
    }

    /// Whether this process may record the screen. Asking (`request: true`) shows the system prompt once.
    @discardableResult
    public static func access(request: Bool) -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        return request ? CGRequestScreenCaptureAccess() : false
    }

    /// - Parameters:
    ///   - width, height: size to capture at. Default: the display's pixel size, at most `maxWidth` wide.
    ///   - pixelFormat: `420v` (default) or another format ScreenCaptureKit offers, such as `BGRA`.
    public init(displayID: CGDirectDisplayID, width: Int? = nil, height: Int? = nil, fps: Double? = nil,
                pixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, showsCursor: Bool = true, maxWidth: Int = 3840) throws {
        guard ScreenSource.access(request: false) else {
            throw MediaError.source("screen recording has not been allowed for this app (System Settings > Privacy & Security > Screen & System Audio Recording)")
        }
        let sem = DispatchSemaphore(value: 0)
        var content: SCShareableContent?, failure: Error?
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { c, e in content = c; failure = e; sem.signal() }
        guard sem.wait(timeout: .now() + 10) == .success else { throw MediaError.source("ScreenCaptureKit did not answer") }
        guard let content else { throw MediaError.source("cannot list displays: \(failure.map { "\($0)" } ?? "unknown error")") }
        guard let d = content.displays.first(where: { $0.displayID == displayID }) else {
            throw MediaError.source("display \(displayID) is not available to ScreenCaptureKit")
        }
        display = d; self.displayID = displayID
        // The display's real pixel size, not its size in points.
        let mode = CGDisplayCopyDisplayMode(displayID)
        var w = mode?.pixelWidth ?? d.width, h = mode?.pixelHeight ?? d.height
        if let width, let height { w = width; h = height }
        else if let width { h = h * width / max(1, w); w = width }
        else if let height { w = w * height / max(1, h); h = height }
        else if w > maxWidth { h = h * maxWidth / w; w = maxWidth }
        self.width = w & ~1; self.height = h & ~1
        if width == nil, height == nil, let mode { displaySize = (mode.pixelWidth, mode.pixelHeight) }
        let refresh = mode?.refreshRate ?? 0
        self.fps = fps ?? (refresh > 0 ? min(refresh, 60) : 60)
        self.pixelFormat = pixelFormat; self.showsCursor = showsCursor
        super.init()
    }

    public func start(_ handler: @escaping (CVPixelBuffer, UInt64) -> Void) throws {
        try start(reportingChanges: { pb, pts, _ in handler(pb, pts) })
    }

    /// ScreenCaptureKit only delivers a complete frame when something on the display changed, and
    /// says which parts did, so nobody has to compare the pictures to find out. The repeats sent
    /// while the screen is still are known to be unchanged.
    public func start(reportingChanges handler: @escaping (CVPixelBuffer, UInt64, Double) -> Void) throws {
        let cfg = SCStreamConfiguration()
        cfg.width = width; cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps.rounded())))
        cfg.pixelFormat = pixelFormat
        cfg.showsCursor = showsCursor
        cfg.queueDepth = 6
        cfg.scalesToFit = true
        cfg.colorSpaceName = CGColorSpace.sRGB
        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        queue.sync { self.handler = handler; self.last = nil; self.lastAt = 0 }
        let sem = DispatchSemaphore(value: 0)
        var failure: Error?
        s.startCapture { e in failure = e; sem.signal() }
        guard sem.wait(timeout: .now() + 10) == .success else { throw MediaError.source("screen capture did not start") }
        if let failure { queue.sync { self.handler = nil }; throw MediaError.source("cannot capture the screen: \(failure)") }
        stream = s
        queue.sync { self.configuration = cfg; self.running = s }
        // ScreenCaptureKit sends nothing while the screen is still. The server reads a source that
        // goes quiet as a lost signal, so repeat the last picture a few times a second; unchanged
        // frames are recognised and cost nothing on the wire.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.25, repeating: 0.25)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            // Someone chose another resolution (a display that is asleep has none).
            if let size = self.displaySize, let mode = CGDisplayCopyDisplayMode(self.displayID), (mode.pixelWidth, mode.pixelHeight) != size {
                self.displaySize = nil
                self.onResize?()
            }
            guard let pb = self.last, let h = self.handler else { return }
            let now = hostMicros()
            if now - self.lastAt > 200_000 { self.lastAt = now; h(pb, now, 0) }
        }
        repeater = t; t.resume()
    }

    /// ScreenCaptureKit takes a new frame interval while it runs; frames already queued are unaffected.
    public func setFrameRate(_ fps: Double) {
        let rate = max(1, min(fps, self.fps))
        queue.async { [weak self] in
            guard let self, let s = self.running, let cfg = self.configuration else { return }
            let interval = CMTime(value: 1_000, timescale: CMTimeScale(max(1, (rate * 1_000).rounded())))
            guard cfg.minimumFrameInterval != interval else { return }
            cfg.minimumFrameInterval = interval
            s.updateConfiguration(cfg) { _ in }       // a refusal leaves the old rate; the encoder still paces itself
        }
    }

    public func stop() {
        queue.sync { running = nil; configuration = nil }
        repeater?.cancel(); repeater = nil
        if let s = stream {
            let sem = DispatchSemaphore(value: 0)
            s.stopCapture { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 5)
        }
        stream = nil
        queue.sync { handler = nil; last = nil }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // Only complete frames carry a picture; idle and blank notifications do not.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw), status != .complete { return }
        let now = hostMicros()
        let first = last == nil
        last = pb; lastAt = now
        let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        handler?(pb, now, first ? 1 : ScreenSource.changedShare(dirtyRects: info?[.dirtyRects] as? [Any], height: CVPixelBufferGetHeight(pb)))
    }

    /// The share of the picture's horizontal bands (as `FrameChangeDetector` counts them) that the
    /// dirty rectangles touch, in pixels of the captured picture. A complete frame always changed
    /// something, so it is never less than one band, even when the rectangles are missing or odd.
    static func changedShare(dirtyRects: [Any]?, height: Int) -> Double {
        let bands = FrameChangeDetector.bands
        let rects = (dirtyRects ?? []).compactMap { ($0 as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) } }
        guard height > 0, !rects.isEmpty else { return 1 }
        var touched = [Bool](repeating: false, count: bands)
        for r in rects where !r.isEmpty {
            let top = max(0, min(bands - 1, Int(r.minY) * bands / height))
            let bottom = max(top, min(bands - 1, (Int(r.maxY.rounded(.up)) - 1) * bands / height))
            for b in top...bottom { touched[b] = true }
        }
        return max(1, Double(touched.filter { $0 }.count)) / Double(bands)
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        // The server notices the silence and builds the source again.
        queue.async { [weak self] in self?.repeater?.cancel(); self?.repeater = nil; self?.handler = nil; self?.last = nil }
    }
}

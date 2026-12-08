import AppKit
import CoreMedia
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox
import Vision
import MatrixMedia
import MatrixProtocol

// Screenshots and text recognition: a still of the picture on show, taken only when asked for.
//
// The picture is drawn by an AVSampleBufferDisplayLayer, which decodes for itself and does not
// hand out its pixels. So a still is decoded a second time, here: the viewer asks the server for
// a keyframe (a whole picture by itself), and decodes that and the few frames that follow it.
// While nobody asks, the video path pays one nil check per frame.

/// One still being taken. Fed from the network queue; decodes on a queue of its own.
final class FrameGrab {
    /// The first frame after a keyframe is coarser than the ones that refine it, so a few more are
    /// decoded when they come. A picture that stands still sends none, and the wait runs out.
    static let refiningFrames = 4
    static let refiningWait: TimeInterval = 0.25
    /// How long to wait for the keyframe before giving up (no signal, or the connection stalled).
    static let timeout: TimeInterval = 3

    private let queue = DispatchQueue(label: "matrix.viewer.grab", qos: .userInitiated)
    private let codec: VideoCodec
    private var decoder: VideoDecoder?
    private var last: CVPixelBuffer?
    private var fed = 0
    private var finished = false
    private var waiters: [(CGImage?) -> Void]
    /// Called once the still is settled, so the session can let go of it.
    private let onDone: (FrameGrab) -> Void
    /// The keyframe has come (kept by the caller of `offer`, on its queue). Until then the
    /// session asks for it again now and then: the server answers such requests only so often.
    private(set) var sawKeyframe = false

    /// - Parameter done: called on the main queue, with nil if no picture arrived in time.
    init(codec: VideoCodec, done: @escaping (CGImage?) -> Void, onDone: @escaping (FrameGrab) -> Void) {
        self.codec = codec; waiters = [done]; self.onDone = onDone
        queue.asyncAfter(deadline: .now() + Self.timeout) { [weak self] in self?.finish() }
    }

    /// Someone else wants the same still.
    func add(_ done: @escaping (CGImage?) -> Void) {
        queue.async {
            if self.finished { DispatchQueue.main.async { done(nil) } } else { self.waiters.append(done) }
        }
    }

    /// A frame of the stream on show, in order. Frames before the keyframe are of no use.
    func offer(_ f: VideoFrame) {
        let payload = f.payload, pts = f.ptsMicros, key = f.isKeyframe
        if !sawKeyframe { guard key else { return }; sawKeyframe = true }
        queue.async { [weak self] in
            guard let self, !self.finished else { return }
            if self.decoder == nil {
                guard key else { return }
                let d = VideoDecoder(codec: self.codec, outputFormat: kCVPixelFormatType_32BGRA)
                d.onFrame = { [weak self] image, _ in self?.last = image }
                self.decoder = d
                self.queue.asyncAfter(deadline: .now() + Self.refiningWait) { [weak self] in self?.finish() }
            }
            do { try self.decoder?.decode(annexB: payload, ptsMicros: pts) } catch { self.finish(); return }
            self.fed += 1
            if self.fed > Self.refiningFrames { self.finish() }
        }
    }

    /// The stream is gone (the connection dropped, or another target or display is on show): settle
    /// now, without a picture. One half decoded would be of what is no longer on show.
    func cancel() { queue.async { self.last = nil; self.finish() } }

    private func finish() {
        guard !finished else { return }
        finished = true
        var image: CGImage?
        if let last { VTCreateCGImageFromCVPixelBuffer(last, options: nil, imageOut: &image) }
        decoder = nil; last = nil
        let waiters = self.waiters; self.waiters = []
        onDone(self)
        DispatchQueue.main.async { waiters.forEach { $0(image) } }
    }
}

enum Screenshot {
    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    /// Where screenshots go: the folder chosen in Settings, or the Desktop.
    static var folder: URL {
        if let path = ViewerSettings.current.screenshotFolder, !path.isEmpty { return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true) }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop")
    }

    /// Write the picture as a PNG, at the size it has on the target, under a name that is not taken.
    static func save(_ image: CGImage, server: String, target: String?, date: Date = Date()) throws -> URL {
        guard let data = png(image) else { throw CocoaError(.fileWriteUnknown) }
        let dir = folder
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = ScreenshotName.unused(stem: ScreenshotName.stem(server: server, target: target, date: date)) {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
        let url = dir.appendingPathComponent(name)
        // Never over a file that appeared meanwhile.
        try data.write(to: url, options: .withoutOverwriting)
        return url
    }

    static func copy(_ image: CGImage) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        // One picture pixel per point: pasted, it is the size it has on the target.
        return pasteboard.writeObjects([NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))])
    }
}

enum TextRecognition {
    private static var warmed = false

    /// The first request in a run of the app loads Vision's models, which can take many seconds.
    /// Started when the person begins choosing what to read, so that less of it is left to wait for.
    static func warmUp() {
        guard !warmed else { return }
        warmed = true
        DispatchQueue.global(qos: .utility).async {
            let size = 96
            guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.setFillColor(gray: 1, alpha: 1); context.fill(CGRect(x: 0, y: 0, width: size, height: size))
            // Something to read: a blank picture stops at finding no text, before the model that reads it is loaded.
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Abc 123", attributes: [.font: NSFont.systemFont(ofSize: 20)]))
            context.textPosition = CGPoint(x: 8, y: 40)
            CTLineDraw(line, context)
            guard let image = context.makeImage() else { return }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
            try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        }
    }

    /// Any of these languages is written in Cyrillic, so Cyrillic letters in a result are meant.
    private static func usesCyrillic(_ languages: [String]) -> Bool {
        let cyrillic: Set = ["ru", "uk", "be", "bg", "sr", "mk", "kk", "ky", "mn", "tg"]
        return languages.contains { cyrillic.contains(String($0.prefix(2)).lowercased()) }
    }

    /// The text in a picture, top to bottom, a line per line found. Runs off the main queue and
    /// calls back on it. Accurate, and without language correction: screens hold code, paths and
    /// firmware settings, which a dictionary would "correct" into something else.
    static func recognise(_ image: CGImage, done: @escaping (String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            // Small selections hold small text: let it look for letters down to a sliver of the height.
            request.minimumTextHeight = 0
            let cyrillic = usesCyrillic(request.recognitionLanguages + Locale.preferredLanguages)
            try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            let found = (request.results ?? []).compactMap { o -> RecognisedText.Piece? in
                guard let best = o.topCandidates(1).first else { return nil }
                return RecognisedText.Piece(box: o.boundingBox, text: best.string)
            }
            var text = RecognisedText.lines(found).joined(separator: "\n")
            if !cyrillic { text = RecognisedText.withoutLookalikes(text) }
            DispatchQueue.main.async { done(text) }
        }
    }
}

/// Dragging a rectangle over the picture, as the system's own screenshot selection does: the
/// rest dims, Esc cancels, Return takes the whole picture. It holds the keyboard while it is up,
/// so nothing typed or clicked reaches the target meanwhile.
final class SelectionOverlay: NSView {
    /// The rectangle chosen, in this view's coordinates; nil if it was cancelled.
    var onFinish: ((CGRect?) -> Void)?
    /// The picture's rectangle now, which the selection is kept within.
    var picture: () -> CGRect = { .zero }
    private var pictureRect: CGRect { picture() }
    private var start: CGPoint?
    private var selection: CGRect? { didSet { needsDisplay = true } }
    private var done = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Select text to copy")
        setAccessibilityHelp("Drag over the text to copy. Press Return to copy all the text on the screen, or Escape to cancel.")
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    /// Going elsewhere (another Mac, another window's field) gives the selection up.
    override func resignFirstResponder() -> Bool {
        DispatchQueue.main.async { self.finish(nil) }
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        // Dim everything but the selection; before there is one, only a little, so the text stays readable.
        NSColor(white: 0, alpha: selection == nil ? 0.2 : 0.45).setFill()
        let shade = NSBezierPath(rect: bounds)
        if let selection { shade.append(NSBezierPath(rect: selection)); shade.windingRule = .evenOdd }
        shade.fill()
        guard let selection else { return }
        // White with a dark hairline around it: seen over any picture, and with Increase Contrast.
        let outline = NSBezierPath(rect: selection.insetBy(dx: -0.5, dy: -0.5))
        outline.lineWidth = HUD.increaseContrast ? 2 : 1
        NSColor(white: 0, alpha: 0.6).setStroke()
        NSBezierPath(rect: selection.insetBy(dx: -1.5, dy: -1.5)).stroke()
        NSColor.white.setStroke(); outline.stroke()
    }

    private func clamped(_ p: CGPoint) -> CGPoint {
        let r = pictureRect.intersection(bounds)
        return CGPoint(x: min(max(p.x, r.minX), r.maxX), y: min(max(p.y, r.minY), r.maxY))
    }

    override func mouseDown(with event: NSEvent) {
        let p = clamped(convert(event.locationInWindow, from: nil))
        start = p; selection = CGRect(origin: p, size: .zero)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let p = clamped(convert(event.locationInWindow, from: nil))
        selection = CGRect(x: min(start.x, p.x), y: min(start.y, p.y), width: abs(p.x - start.x), height: abs(p.y - start.y))
    }
    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        start = nil
        // A click without a drag is not a choice: wait for a rectangle (or Return, or Esc).
        guard let s = selection, s.width >= 4, s.height >= 4 else { selection = nil; return }
        finish(s)
    }
    override func rightMouseDown(with event: NSEvent) { finish(nil) }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 0x35: finish(nil)                                      // Esc
        case 36, 76: finish(pictureRect.intersection(bounds))       // Return, Enter: all of it
        default: break                                              // nothing typed here goes anywhere
        }
    }
    override func cancelOperation(_ sender: Any?) { finish(nil) }
    /// Command shortcuts wait too, rather than acting on a Mac that is half way through a selection.
    override func performKeyEquivalent(with event: NSEvent) -> Bool { window?.firstResponder === self && !isViewerShortcut(event) }

    private func finish(_ rect: CGRect?) {
        guard !done else { return }
        done = true
        onFinish?(rect)
    }
}

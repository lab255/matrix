import CoreGraphics
import Foundation
import MatrixProtocol
import MatrixHID

// The viewer's logic that needs no window: how long to wait before reconnecting, what counts as
// a pairing code, and where the picture sits in its view. Kept free of AppKit and of the app's
// state so the tests can call it directly.

extension String {
    /// With its first letter in upper case: the server's messages start in lower case, and here
    /// they are shown as sentences.
    var capitalizingFirst: String { prefix(1).uppercased() + dropFirst() }

    /// A connection error as it is worth showing: the system's wording, without the name of the
    /// type it came wrapped in ("POSIXErrorCode(rawValue: 61): Connection refused").
    var tidiedReason: String {
        replacingOccurrences(of: #"POSIXErrorCode\(rawValue: \d+\): "#, with: "", options: .regularExpression)
    }
}

/// How long to wait before each attempt to reconnect to a Mac that dropped.
enum ReconnectBackoff {
    /// Seconds before attempt 1, 2, 3 and 4; later attempts keep the last one. A Mac that is
    /// restarting comes back within the first few, and one that is gone is not hammered.
    static let schedule: [TimeInterval] = [2, 4, 8, 15]

    /// - Parameter attempt: 1 for the first attempt after the connection dropped.
    static func delay(attempt: Int) -> TimeInterval {
        schedule[min(max(attempt, 1), schedule.count) - 1]
    }
}

/// The six-digit code a Mac shows when another pairs with it.
enum PairingCode {
    static let length = 6

    /// The digits in typed or pasted text, at most six: "123 456", "123-456" and "１２３４５６" all
    /// give 1…6. Anything that is not a digit is skipped, so a code can be pasted as it was shown.
    static func digits(in text: String) -> [Int] {
        Array(text.compactMap { $0.isNumber ? $0.wholeNumberValue : nil }.filter { (0...9).contains($0) }.prefix(length))
    }

    /// What typing or pasting `text` into box `index` does to the boxes. A complete code replaces
    /// all of them, wherever it was pasted; anything shorter goes in from that box onwards.
    /// - Returns: the boxes, and the box to move to next (nil once the code is complete).
    static func entering(_ text: String, at index: Int, into boxes: [Int?]) -> (boxes: [Int?], next: Int?) {
        var boxes = boxes
        while boxes.count < length { boxes.append(nil) }
        let typed = digits(in: text)
        guard !typed.isEmpty else { return (boxes, index) }
        var at = typed.count == length ? 0 : min(max(index, 0), length - 1)
        for d in typed where at < length { boxes[at] = d; at += 1 }
        return (boxes, boxes.contains(nil) ? min(at, length - 1) : nil)
    }

    /// The code as one string, once every box is filled.
    static func code(_ boxes: [Int?]) -> String? {
        guard boxes.count == length, !boxes.contains(nil) else { return nil }
        return boxes.compactMap { $0 }.map(String.init).joined()
    }
}

/// How the picture is fitted into its view.
enum ScalingMode: String, Codable, CaseIterable {
    /// The whole picture, as large as fits, at its own proportions.
    case fit
    /// One picture pixel per screen pixel: sharp, and panned when it is larger than the view.
    case actual
}

/// Where the picture sits in its view, and what a point in the view means on the target.
struct VideoGeometry: Equatable {
    var mode = ScalingMode.fit
    /// The picture's size in pixels.
    var videoSize = CGSize(width: 1920, height: 1080)
    /// The size of the screen the picture is of, in pixels, where it is known. A picture sent smaller
    /// (a slow connection, or a quality chosen here) still takes the room of the real one at actual
    /// size, rather than shrinking and growing with the connection.
    var screenSize: CGSize?
    /// The view's size in points.
    var viewSize = CGSize.zero
    /// Screen pixels per point where the view is.
    var backingScale: CGFloat = 2
    /// Actual size, larger than the view: how far the picture is scrolled, in points from its
    /// left and from its top.
    var pan = CGPoint.zero

    private var fullSize: CGSize {
        guard let s = screenSize, s.width > videoSize.width, s.height > 0, videoSize.height > 0,
              abs(s.width / s.height / (videoSize.width / videoSize.height) - 1) < 0.02 else { return videoSize }
        return s
    }

    /// The picture's size in points.
    var pictureSize: CGSize {
        switch mode {
        case .actual:
            let full = fullSize
            return CGSize(width: full.width / max(backingScale, 1), height: full.height / max(backingScale, 1))
        case .fit:
            guard videoSize.width > 0, videoSize.height > 0, viewSize.width > 0, viewSize.height > 0 else { return .zero }
            let scale = min(viewSize.width / videoSize.width, viewSize.height / videoSize.height)
            // Never a hair larger than the view through rounding: a fitted picture has nothing to scroll.
            return CGSize(width: min(videoSize.width * scale, viewSize.width), height: min(videoSize.height * scale, viewSize.height))
        }
    }

    /// How far the picture can be scrolled each way: zero where it fits.
    var maxPan: CGPoint {
        let p = pictureSize
        return CGPoint(x: max(0, p.width - viewSize.width), y: max(0, p.height - viewSize.height))
    }

    var clampedPan: CGPoint {
        let m = maxPan
        return CGPoint(x: min(max(pan.x, 0), m.x), y: min(max(pan.y, 0), m.y))
    }

    /// The picture's rectangle in the view (origin bottom left, as AppKit has it). Centred where it
    /// is smaller than the view, scrolled by `pan` where it is larger, and on whole screen pixels so
    /// that actual size stays sharp.
    var videoRect: CGRect {
        let p = pictureSize, pan = clampedPan
        let x = p.width <= viewSize.width ? (viewSize.width - p.width) / 2 : -pan.x
        // `pan.y` counts from the picture's top, and the view's origin is at the bottom.
        let y = p.height <= viewSize.height ? (viewSize.height - p.height) / 2 : viewSize.height - p.height + pan.y
        let s = max(backingScale, 1)
        return CGRect(x: (x * s).rounded() / s, y: (y * s).rounded() / s, width: p.width, height: p.height)
    }

    /// A point in the view as the absolute pointer position the target's HID device reports:
    /// 0…32767 across the picture, y from the top. Points outside the picture go to its nearest edge.
    func absolute(_ point: CGPoint) -> (x: UInt16, y: UInt16)? {
        let r = videoRect
        guard r.width > 0, r.height > 0 else { return nil }
        let x = min(max((point.x - r.minX) / r.width, 0), 1), y = min(max(1 - (point.y - r.minY) / r.height, 0), 1)
        return (UInt16(x * 32767), UInt16(y * 32767))
    }

    /// The width of the band along each edge of the view where the pointer scrolls the picture.
    static let edgeBand: CGFloat = 28

    /// How fast the picture scrolls, in points a second, with the pointer at `point`: nothing in
    /// the middle, faster the nearer the edge, and only towards picture that is out of view.
    func edgePanVelocity(at point: CGPoint, fastest: CGFloat = 1400) -> CGPoint {
        let m = maxPan, pan = clampedPan, band = Self.edgeBand
        func speed(_ depth: CGFloat) -> CGFloat { fastest * min(max(depth / band, 0), 1) }
        var v = CGPoint.zero
        if m.x > 0 {
            if point.x < band, pan.x > 0 { v.x = -speed(band - point.x) }
            else if point.x > viewSize.width - band, pan.x < m.x { v.x = speed(point.x - (viewSize.width - band)) }
        }
        if m.y > 0 {
            // The top of the view is at its greatest y; `pan.y` grows downwards.
            if point.y > viewSize.height - band, pan.y > 0 { v.y = -speed(point.y - (viewSize.height - band)) }
            else if point.y < band, pan.y < m.y { v.y = speed(band - point.y) }
        }
        return v
    }

    /// The view size that shows the whole picture with nothing around it: the picture's own size
    /// at actual size, and for `fit` the current width with the height that matches. Never larger
    /// than `limit` (what the screen has room for), keeping the picture's proportions.
    func snugViewSize(limit: CGSize) -> CGSize {
        guard videoSize.width > 0, videoSize.height > 0 else { return viewSize }
        var size: CGSize
        switch mode {
        case .actual: size = pictureSize
        case .fit: size = CGSize(width: viewSize.width, height: viewSize.width * videoSize.height / videoSize.width)
        }
        let shrink = min(1, limit.width / size.width, limit.height / size.height)
        if shrink < 1 { size = CGSize(width: size.width * shrink, height: size.height * shrink) }
        return CGSize(width: size.width.rounded(), height: size.height.rounded())
    }
}

extension VideoGeometry {
    /// A rectangle dragged in the view (AppKit's bottom-left origin) as the part of the picture it
    /// covers, in picture pixels counted from the top left, as an image is cropped. Whatever lies
    /// outside the picture is cut off; nil if nothing of the picture is left, or it is under a pixel.
    func pixelRect(for selection: CGRect) -> CGRect? {
        let r = videoRect
        guard r.width > 0, r.height > 0, videoSize.width > 0, videoSize.height > 0 else { return nil }
        let inside = selection.standardized.intersection(r)
        guard !inside.isNull, inside.width > 0, inside.height > 0 else { return nil }
        let sx = videoSize.width / r.width, sy = videoSize.height / r.height
        // Outwards to whole pixels: a letter cut through at the edge reads worse than a little margin.
        let left = ((inside.minX - r.minX) * sx).rounded(.down), right = ((inside.maxX - r.minX) * sx).rounded(.up)
        let top = ((r.maxY - inside.maxY) * sy).rounded(.down), bottom = ((r.maxY - inside.minY) * sy).rounded(.up)
        let pixels = CGRect(x: left, y: top, width: right - left, height: bottom - top)
            .intersection(CGRect(origin: .zero, size: videoSize))
        guard !pixels.isNull, pixels.width >= 1, pixels.height >= 1 else { return nil }
        return pixels
    }
}

/// How well the picture is getting here, as the signal bars say it.
enum ConnectionQuality: Int, Equatable, CaseIterable {
    /// Not connected, or nothing measured yet.
    case unknown, poor, fair, good

    /// Up to these the connection is good: the pointer feels attached to the hand, and no frame
    /// went missing lately.
    static let goodLatencyMs = 60.0, goodGaps = 0
    /// Up to these it is fair: usable, with a lag that can be felt. Beyond, poor.
    static let fairLatencyMs = 150.0, fairGaps = 3

    /// - Parameters:
    ///   - latencyMs: the median delay from the target's screen to this one; nil if not measured yet.
    ///   - recentGaps: frames that went missing over the last few seconds (`StreamStats.gapWindow`).
    static func rate(latencyMs: Double?, recentGaps: Int) -> ConnectionQuality {
        guard let latencyMs else { return .unknown }
        if latencyMs <= goodLatencyMs && recentGaps <= goodGaps { return .good }
        if latencyMs <= fairLatencyMs && recentGaps <= fairGaps { return .fair }
        return .poor
    }

    /// How much of the bars symbol is filled in: the states differ in shape, not only in colour.
    var bars: Double {
        switch self { case .unknown: return 0; case .poor: return 0.3; case .fair: return 0.65; case .good: return 1 }
    }

    var word: String {
        switch self { case .unknown: return "unknown"; case .poor: return "poor"; case .fair: return "fair"; case .good: return "good" }
    }
}

/// What the viewer knows about the stream on show, refreshed once a second.
struct StreamStats: Equatable {
    /// How many seconds "recent" gaps are counted over.
    static let gapWindow = 10

    var codec = ""
    var width = 0, height = 0
    /// Smaller than was asked for, because the connection is slow.
    var reduced = false
    var fps = 0
    /// Median and 95th-percentile delay from the target's screen to this one, in milliseconds.
    /// They keep their last values while the picture stands still (no frames, nothing to measure).
    var p50: Double?, p95: Double?
    /// Video received over the last second, in bits; nil before the first second is up.
    var bitsPerSecond: Int?
    /// Frames that went missing: since connecting, and over the last `gapWindow` seconds.
    var gaps = 0, recentGaps = 0
    var decodeErrors = 0

    var quality: ConnectionQuality { ConnectionQuality.rate(latencyMs: p50, recentGaps: recentGaps) }

    /// For VoiceOver and tooltips: "Connection good, 12 ms".
    var summary: String {
        guard quality != .unknown, let p50 else { return "Connection not measured yet" }
        return "Connection \(quality.word), \(Self.milliseconds(p50))"
    }

    /// The value at a fraction of the way through sorted samples (0.5 for the median); nil if there are none.
    static func percentile(_ sorted: [Double], _ fraction: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        return sorted[min(sorted.count - 1, max(0, Int(Double(sorted.count) * fraction)))]
    }

    static func milliseconds(_ ms: Double) -> String { "\(Int(max(0, ms).rounded())) ms" }

    /// A codec as the protocol names it, in the words people know it by.
    static func codecName(_ raw: String) -> String {
        switch raw {
        case "hevc422": return "HEVC 4:2:2"
        case "hevc": return "HEVC"
        case "h264": return "H.264"
        default: return raw
        }
    }

    /// "850 kbit/s", "12.4 Mbit/s", "20 Mbit/s".
    static func bitrate(_ bitsPerSecond: Int) -> String {
        let mbit = Double(bitsPerSecond) / 1_000_000
        if mbit < 1 { return "\(Int((Double(bitsPerSecond) / 1000).rounded())) kbit/s" }
        return mbit < 19.95 ? String(format: "%.1f Mbit/s", mbit) : "\(Int(mbit.rounded())) Mbit/s"
    }
}

/// Naming a screenshot's file the way macOS names its own.
enum ScreenshotName {
    /// "Studio Mac Build server 2026-12-09 at 10.15.30": the Mac, its target where that says more
    /// than the Mac's own name, and the time. Characters a file name cannot hold are replaced.
    static func stem(server: String, target: String?, date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let stamp = String(format: "%04d-%02d-%02d at %02d.%02d.%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        var names = [tidy(server)]
        if let target, !tidy(target).isEmpty, tidy(target) != names[0] { names.append(tidy(target)) }
        return (names.filter { !$0.isEmpty } + [stamp]).joined(separator: " ")
    }

    /// The first name that is free: the stem itself, then "… 2", "… 3".
    static func unused(stem: String, ext: String = "png", exists: (String) -> Bool) -> String {
        var name = "\(stem).\(ext)", n = 1
        while exists(name), n < 1000 { n += 1; name = "\(stem) \(n).\(ext)" }
        return name
    }

    /// A name as part of a file name: no path separators or control characters, no leading dot
    /// (that would hide the file), and not so long that the time would not fit after it.
    private static func tidy(_ name: String) -> String {
        let cleaned = String(name.map { c -> Character in
            c == "/" || c == ":" || c == "\\" || c.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) ? "-" : c
        }).trimmingCharacters(in: .whitespaces)
        let visible = cleaned.drop { $0 == "." }
        return String(visible.prefix(80)).trimmingCharacters(in: .whitespaces)
    }
}

/// How the displays of a target are offered in the toolbar.
enum DisplaySwitcher {
    /// Two or three are a segmented control; more than that, a pop-up.
    static func usesSegments(count: Int) -> Bool { (2...3).contains(count) }

    /// What each segment says: the displays' own names where those are short, their numbers otherwise
    /// (the names then go in the tooltips).
    static func segmentTitles(_ names: [String], longest: Int = 14) -> [String] {
        let unique = Set(names).count == names.count
        if unique, names.allSatisfy({ !$0.isEmpty && $0.count <= longest }) { return names }
        return names.indices.map { String($0 + 1) }
    }
}

/// A power cycle the server is running on a target (`TargetInfo.powerStep`), in words.
enum PowerCycle {
    static func describe(step: String) -> String {
        switch step {
        case "off": return "Holding the power button to switch off…"
        case "wait": return "Switched off. Waiting before switching on…"
        case "on": return "Pressing the power button to switch on…"
        default: return "In progress…"
        }
    }

    /// What stopping the cycle at this step is called, or nil where there is nothing left to stop.
    /// It is not "Cancel": the hold that switches the machine off cannot be taken back once it has
    /// begun, so stopping only skips the press that would start it again, and the machine stays off.
    /// During the last step that press is already under way.
    static func stopTitle(step: String) -> String? { step == "on" ? nil : "Leave Off" }

    /// The same for VoiceOver, which reads the step and has no button to look at.
    static func announcement(step: String, canStop: Bool) -> String {
        let said = describe(step: step).replacingOccurrences(of: "…", with: ".")
        return canStop && stopTitle(step: step) != nil ? "\(said) Leave Off stops here and leaves it switched off." : said
    }
}

/// What the sheet asks before a power button is pressed, and whether it needs asking at all.
enum PowerQuestion {
    struct Sheet: Equatable {
        var title: String, text: String, button: String
    }

    /// The buttons belong to whoever is in control. Taking control from somebody is never done
    /// on the quiet: the sheet says so, and what it asks is then also "and take control from them?".
    static func takeover(_ target: String) -> String { "Another viewer is in control of \(target). This takes control from them." }

    private static func sheet(_ title: String, _ text: String, _ button: String, target: String, heldByOther: Bool) -> Sheet {
        Sheet(title: title, text: heldByOther ? "\(text)\n\n\(takeover(target))" : text, button: button)
    }

    /// A short press. On a machine that is off or asleep it is what starts it, and nobody is asked.
    /// On one that is showing a picture it begins a shutdown (or sleep), which is worth a question;
    /// so is taking control from someone to do it. Nil: press without asking.
    static func press(target: String, showingPicture: Bool, heldByOther: Bool) -> Sheet? {
        guard showingPicture || heldByOther else { return nil }
        let text = showingPicture
            ? "\(target) is showing a picture, so it is running. A short press of the power button asks its system to shut down or sleep, as it would for someone standing at the machine."
            : "A short press of the power button starts a machine that is off, or wakes one that is asleep."
        return sheet("Press the power button of \(target)?", text, "Press Power Button", target: target, heldByOther: heldByOther)
    }

    static func hold(target: String, heldByOther: Bool) -> Sheet {
        sheet("Force \(target) off?", "The power button is held for six seconds, until the machine cuts its power. Anything not saved on \(target) is lost.", "Force Off",
              target: target, heldByOther: heldByOther)
    }

    static func reset(target: String, heldByOther: Bool) -> Sheet {
        sheet("Reset \(target)?", "The reset button is pressed and the machine restarts at once. Anything not saved on \(target) is lost.", "Reset",
              target: target, heldByOther: heldByOther)
    }

    static func cycle(target: String, heldByOther: Bool) -> Sheet {
        sheet("Power cycle \(target)?", "The power button is held until the machine switches off, and pressed again a few seconds later to start it. Anything not saved on \(target) is lost. The server finishes the cycle even if this Mac disconnects; stopping it part-way leaves \(target) switched off.", "Power Cycle",
              target: target, heldByOther: heldByOther)
    }
}

/// Which of the server's error codes are about a paste: the answer to a dry run, or to the typing
/// itself. Only those end a paste that is waiting or under way. Any other error (the power
/// buttons are not wired, a display is gone) leaves it typing, and its Stop button with it.
/// What the picture says about waking a target: while the server wakes it, and when there is no
/// picture and a wake might bring one.
enum WakeStatus {
    enum State: Equatable {
        /// The server is waking the target's displays and waiting for their picture.
        case waking
        /// No picture, and the target can be woken: offer to.
        case asleepOrOff
        /// Nothing to say about waking.
        case none
    }

    /// - Parameters:
    ///   - waking: the server says it is waking the target (`TargetInfo.waking`).
    ///   - showingPicture: a picture is on show (there is a signal and a frame has arrived).
    ///   - canWake: the target can be woken and this viewer may ask (`wake`, and not view-only).
    ///   - noSignal: the server reports no picture from the display on show.
    /// While a picture is on show a wake changes nothing visible, so nothing is said: a viewer
    /// arriving wakes the server Mac every time, and saying "Waking" over a working picture would
    /// only alarm.
    static func state(waking: Bool, showingPicture: Bool, canWake: Bool, noSignal: Bool) -> State {
        if showingPicture { return .none }
        if waking { return .waking }
        return noSignal && canWake ? .asleepOrOff : .none
    }

    static func wakingText(_ target: String) -> String { "Waking \(target)…" }
    static let wakingDetail = "Its display was asleep or showing the screen saver. The picture is on its way."
    static let asleepDetail = "It may be asleep or switched off. Wake it to bring the picture back."
    /// What is said, and read out, once a wake has been asked for.
    static func sent(_ target: String) -> (text: String, detail: String) {
        ("Wake sent to \(target)", "A display that was asleep shows its picture within seconds; a machine that was off can take a minute.")
    }
}

enum PasteErrors {
    static let codes: Set<String> = ["layout", "too_large", "hid_unavailable", "no_control", "no_target", "busy"]
    static func endsPaste(_ code: String) -> Bool { codes.contains(code) }
}

/// Where the marks that sit over the picture go: the recording badge along the top, the pills
/// along the bottom. A target's menu bar or taskbar is at one of those edges, so they keep off
/// the picture where they can and get out of the pointer's way where they cannot.
enum HUDPlacement {
    /// How far from the edge of the view an item goes, and whether it then lies over the picture.
    /// - Parameters:
    ///   - item: the item's height.
    ///   - band: the black strip between that edge of the view and the picture (none, or less, when the picture fills the view).
    ///   - inset: how far from the edge it goes when the picture fills the view.
    ///   - margin: the least room to leave between it and the edge of the view.
    static func edgeOffset(item: CGFloat, band: CGFloat, inset: CGFloat, margin: CGFloat = 6) -> (offset: CGFloat, overPicture: Bool) {
        let band = max(0, band)
        // Room to spare: in the middle of the strip.
        if band >= item + 2 * margin { return ((band - item) / 2, false) }
        // Otherwise as far into the strip as it will go, so that it covers as little of the picture as it can.
        let offset = max(margin, inset - band)
        return (offset, offset + item > band)
    }

    /// The pointer is on the item or close to it, so the item should let what is under it show.
    static func yields(to pointer: CGPoint?, frame: CGRect, reach: CGFloat = 28) -> Bool {
        guard let pointer, !frame.isEmpty else { return false }
        return frame.insetBy(dx: -reach, dy: -reach).contains(pointer)
    }
}

/// Text found in a picture, put back into reading order.
enum RecognisedText {
    /// One run of words, with its box as a fraction of the picture, origin at the bottom left.
    struct Piece: Equatable {
        var box: CGRect
        var text: String
    }

    /// Cyrillic letters that look exactly like Latin ones. Read without a dictionary, a screen's
    /// Latin capitals come back as these now and then ("AHCI" as "АНСІ"): the same to the eye, and
    /// useless to paste into a search or a shell.
    private static let lookalikes: [Character: Character] = [
        "А": "A", "В": "B", "Е": "E", "К": "K", "М": "M", "Н": "H", "О": "O", "Р": "P", "С": "C", "Т": "T", "Х": "X", "І": "I", "Ј": "J", "Ѕ": "S",
        "а": "a", "е": "e", "о": "o", "р": "p", "с": "c", "у": "y", "х": "x", "і": "i", "ј": "j", "ѕ": "s",
    ]

    /// The text with such look-alikes put back to Latin, word by word, and only in words whose
    /// Cyrillic letters are all look-alikes: a word with any other Cyrillic letter is Cyrillic and stays.
    /// For readers who do not use a Cyrillic language; the caller decides that.
    static func withoutLookalikes(_ text: String) -> String {
        var out = "", word = ""
        func flush() {
            let foreign = word.filter { $0.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) } }
            out += !foreign.isEmpty && foreign.allSatisfy({ lookalikes[$0] != nil }) ? String(word.map { lookalikes[$0] ?? $0 }) : word
            word = ""
        }
        for c in text {
            if c.isWhitespace { flush(); out.append(c) } else { word.append(c) }
        }
        flush()
        return out
    }

    /// Pieces at about the same height are one line, read left to right; lines run top to bottom.
    /// Columns side by side (a settings screen's names and values) so stay on their lines.
    static func lines(_ pieces: [Piece]) -> [String] {
        var rows = [[Piece]]()
        for piece in pieces.sorted(by: { $0.box.midY > $1.box.midY }) {
            if let first = rows.last?.first, abs(first.box.midY - piece.box.midY) < min(first.box.height, piece.box.height) * 0.5 {
                rows[rows.count - 1].append(piece)
            } else {
                rows.append([piece])
            }
        }
        return rows.map { $0.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: "  ") }
    }
}

/// Video for a picture nobody can see is stopped. A Mac that is not the one on show in its
/// window, a window that is minimised, hidden or covered, and a screen that has gone to sleep all
/// still cost a capture, an encoder and a network stream on the server and a decoder here, every
/// frame, for nothing. Once a picture has been out of sight for `delay` seconds its stream is
/// given up (the server stops capturing if nobody else watches), and asked for again the moment
/// it can be seen; the last picture stays up meanwhile. The delay keeps a quick look elsewhere
/// (⌘Tab and back, a glance at another Mac) from costing a new keyframe each time.
struct VideoPause: Equatable {
    static let delay: TimeInterval = 3
    enum Action: Equatable { case pause, resume }

    private(set) var paused = false
    private var hiddenSince: Date?

    /// Say whether the picture can be seen now; returns what to do about it, if anything.
    mutating func update(visible: Bool, now: Date) -> Action? {
        if visible {
            hiddenSince = nil
            guard paused else { return nil }
            paused = false
            return .resume
        }
        guard !paused else { return nil }
        let since = hiddenSince ?? now
        hiddenSince = since
        guard now.timeIntervalSince(since) >= VideoPause.delay else { return nil }
        paused = true
        return .pause
    }

    /// A new subscription has just been asked for (another target, a reconnect): it is running.
    mutating func reset() { paused = false; hiddenSince = nil }
}

/// How many frames a second a picture on show is worth (see `ViewRate`). The one being worked in
/// gets every frame the server has. One that is only being looked at (another app or window has
/// the keyboard) moves smoothly enough at 30, and saves the server encoding, the network carrying
/// and this Mac decoding half of them. In Low Power Mode both halve again.
enum FrameRatePolicy {
    /// Nil: every frame.
    static func wanted(inFront: Bool, lowPower: Bool) -> Double? {
        switch (inFront, lowPower) {
        case (true, false): return nil
        case (false, false), (true, true): return 30
        case (false, true): return 15
        }
    }

    /// The same with the most the person wants for this Mac (`PictureQuality.fps`).
    static func wanted(inFront: Bool, lowPower: Bool, atMost: Int?) -> Double? {
        [wanted(inFront: inFront, lowPower: lowPower), atMost.map(Double.init)].compactMap { $0 }.min()
    }
}

/// How good a picture to ask a Mac for (see `ViewQuality`), as chosen here and kept with it.
/// Nothing set is automatic: full size, less while the connection is slow.
struct PictureQuality: Codable, Hashable {
    /// The most lines, for a smaller picture than the screen's own.
    var height: Int?
    /// The most bits a second.
    var bitrate: Int?
    /// The most frames a second.
    var fps: Int?
    /// Keep the size when the connection is slow, and drop frames instead.
    var keepsSize: Bool?

    static let automatic = PictureQuality()
    /// The simple choices. What each gives up is said where it is chosen.
    static let presets: [(name: String, detail: String, quality: PictureQuality)] = [
        ("Automatic", "Full size, reduced while the connection is slow.", automatic),
        ("Sharpest", "Always full size. A slow connection drops frames instead.", PictureQuality(keepsSize: true)),
        ("Smoothest", "Up to 720 lines, so that movement keeps up.", PictureQuality(height: 720)),
        ("Low Data", "Up to 720 lines, 30 frames and 4 Mbit a second.", PictureQuality(height: 720, bitrate: 4_000_000, fps: 30)),
    ]
    var preset: (name: String, detail: String, quality: PictureQuality)? { Self.presets.first { $0.quality == self } }

    static let bitrates = [20, 10, 5, 2].map { $0 * 1_000_000 }
    static let frameRates = [60, 30, 15]

    /// The heights worth offering for a screen: smaller than its own, and the one chosen in any case.
    static func heights(below screen: Int?, chosen: Int?) -> [Int] {
        var out = [2160, 1440, 1080, 720, 540].filter { $0 < (screen ?? .max) }
        if let chosen, !out.contains(chosen) { out.append(chosen); out.sort(by: >) }
        return out
    }

    /// "1280 × 720", as a screen of `size` comes out at `height` lines; "720 lines" if its size is not known.
    static func sizeName(height: Int, of size: (width: Int, height: Int)?) -> String {
        guard let size, size.height > 0 else { return "\(height) lines" }
        let share = min(1, Double(height) / Double(size.height))
        return "\(Int((Double(size.width) * share).rounded()) & ~1) × \(Int((Double(size.height) * share).rounded()) & ~1)"
    }

    /// What the server is asked for. The frame rate goes separately (see `FrameRatePolicy`).
    func request(tid: Int) -> ViewQuality { ViewQuality(tid: tid, height: height, bitrate: bitrate, fixedSize: keepsSize) }
}

/// The resolution wanted of a shared Mac's own display while it is viewed here.
enum DisplayWish: Equatable {
    /// Whichever is nearest to the size of the window the picture is in.
    case matchWindow
    case mode(DisplayMode)

    /// The resolution whose size and shape are nearest to a view of `size` points: a display of
    /// 1440 × 900 points then looks the size it would if this Mac had it.
    static func nearest(to size: CGSize, in modes: [DisplayMode]) -> DisplayMode? {
        guard size.width >= 1, size.height >= 1 else { return nil }
        func distance(_ m: DisplayMode) -> Double { abs(log(Double(m.width) / size.width)) + abs(log(Double(m.height) / size.height)) }
        return modes.filter { $0.width > 0 && $0.height > 0 }.min { distance($0) < distance($1) }
    }
}

/// Keyboard layouts as people know them; the server's names are short.
enum LayoutName {
    private static let known = ["us": "US", "uk": "British", "uk-windows": "British (Windows)", "de": "German", "fr": "French (Windows)", "fr-linux": "French (Linux)"]
    static func title(_ name: String) -> String {
        if let t = known[name] { return t }
        if name.hasPrefix(MacLayout.prefix) {
            // "Swedish-Pro", "SwissFrench" and "Spanish-ISO", with the words apart.
            let short = name.dropFirst(MacLayout.prefix.count).replacingOccurrences(of: "-", with: " ")
            return short.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression) + " (Mac)"
        }
        return (name as NSString).lastPathComponent
    }
}

/// How this Mac's keyboard and a target's go together, and what to say about it.
enum KeyboardMatch: Equatable {
    /// Every key gives the same at both ends, or it cannot matter.
    case same
    /// They differ, and what is typed here is found on the target's keyboard.
    case translated
    /// They differ, and keys go by position because that was asked for (or the server cannot do better).
    case positions
    /// This keyboard is not a US one, and nobody has said what the target's is.
    case unknown

    /// - Parameters:
    ///   - host: this Mac's layout; nil if macOS did not say.
    ///   - target: the name the server gives the target's layout, and how it knows it.
    ///   - translates: the server takes characters, and the person has not asked for positions.
    static func state(host: KeyboardLayout?, target: String, source: String?, translates: Bool) -> KeyboardMatch {
        guard let host else { return .same }
        let differs: Bool
        switch source {
        // The target's own system named it, as this one does.
        case "detected": differs = host.name != target && !(Layouts.all[target].map { sameKeys(host, $0) } ?? false)
        case "configured", "chosen": differs = !(Layouts.all[target].map { sameKeys(host, $0) } ?? (target == MacLayout.prefix + host.name))
        // Most machines are set to US, and most people with another keyboard know it when they are not.
        default: return sameKeys(host, Layouts.us) ? .same : .unknown
        }
        return !differs ? .same : translates ? .translated : .positions
    }

    /// Letters, digits and the punctuation of plain text are on the same keys. (What Option or
    /// AltGr give is left out: PCs and Macs always differ there.)
    static func sameKeys(_ a: KeyboardLayout, _ b: KeyboardLayout) -> Bool {
        "abcdefghijklmnopqrstuvwxyz0123456789.,-/;'\"?!:_()".allSatisfy { a.chords(for: $0) == b.chords(for: $0) }
    }
}

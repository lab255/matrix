import CoreGraphics
import Foundation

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
    /// The view's size in points.
    var viewSize = CGSize.zero
    /// Screen pixels per point where the view is.
    var backingScale: CGFloat = 2
    /// Actual size, larger than the view: how far the picture is scrolled, in points from its
    /// left and from its top.
    var pan = CGPoint.zero

    /// The picture's size in points.
    var pictureSize: CGSize {
        switch mode {
        case .actual:
            return CGSize(width: videoSize.width / max(backingScale, 1), height: videoSize.height / max(backingScale, 1))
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

import CoreGraphics

/// Where the picture of a remote screen sits in the view: fitted, or zoomed in on a part of it.
public struct Viewport: Equatable {
    public static let zoomRange: ClosedRange<CGFloat> = 1...8

    public var view = CGSize.zero { didSet { settle() } }
    public var content = CGSize.zero { didSet { settle() } }
    /// 1 shows the whole picture.
    public private(set) var zoom: CGFloat = 1
    /// The point of the picture (0...1 on each axis) in the middle of the view.
    public private(set) var focus = CGPoint(x: 0.5, y: 0.5)

    public init() {}

    private var scale: CGFloat {
        guard view.width > 0, view.height > 0, content.width > 0, content.height > 0 else { return 0 }
        return min(view.width / content.width, view.height / content.height) * zoom
    }

    /// The whole picture's frame in the view; parts of it are outside when zoomed in.
    public var picture: CGRect {
        let size = CGSize(width: content.width * scale, height: content.height * scale)
        return CGRect(x: view.width / 2 - focus.x * size.width, y: view.height / 2 - focus.y * size.height, width: size.width, height: size.height)
    }

    /// The point of the picture (0...1) under a point of the view; nil beside the picture.
    public func position(at p: CGPoint) -> CGPoint? {
        let r = picture
        guard r.width > 0, r.height > 0, p.x >= r.minX, p.x <= r.maxX, p.y >= r.minY, p.y <= r.maxY else { return nil }
        return CGPoint(x: (p.x - r.minX) / r.width, y: (p.y - r.minY) / r.height)
    }

    /// Zoom by `factor`, keeping what is under `anchor` where it is.
    public mutating func zoom(by factor: CGFloat, around anchor: CGPoint) {
        guard factor.isFinite, factor > 0, scale > 0 else { return }
        let r = picture
        let held = CGPoint(x: (anchor.x - r.minX) / r.width, y: (anchor.y - r.minY) / r.height)
        zoom = min(max(zoom * factor, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        let size = picture.size
        focus = CGPoint(x: held.x + (view.width / 2 - anchor.x) / size.width, y: held.y + (view.height / 2 - anchor.y) / size.height)
        settle()
    }

    /// Move the picture with the fingers.
    public mutating func pan(by d: CGSize) {
        let size = picture.size
        guard size.width > 0, size.height > 0 else { return }
        focus.x -= d.width / size.width; focus.y -= d.height / size.height
        settle()
    }

    /// Move the picture as little as shows `p` (0...1) with `margin` points around it.
    public mutating func reveal(_ p: CGPoint, margin: CGFloat = 48) {
        let r = picture
        guard r.width > 0, r.height > 0 else { return }
        let at = CGPoint(x: r.minX + p.x * r.width, y: r.minY + p.y * r.height)
        let mx = min(margin, view.width / 2), my = min(margin, view.height / 2)
        pan(by: CGSize(width: min(max(at.x, mx), view.width - mx) - at.x, height: min(max(at.y, my), view.height - my) - at.y))
    }

    public mutating func reset() { zoom = 1; focus = CGPoint(x: 0.5, y: 0.5) }

    /// Never show more black than there has to be: an axis that fits is centred, the other has no gap at its edges.
    private mutating func settle() {
        let size = picture.size
        guard size.width > 0, size.height > 0 else { return }
        func clamp(_ f: CGFloat, _ view: CGFloat, _ size: CGFloat) -> CGFloat {
            let half = view / 2 / size
            return half >= 0.5 ? 0.5 : min(max(f, half), 1 - half)
        }
        focus = CGPoint(x: clamp(focus.x, view.width, size.width), y: clamp(focus.y, view.height, size.height))
    }
}

import CoreGraphics
import MatrixProtocol

/// How a finger works the remote pointer.
public enum TouchMode: String, CaseIterable, Sendable {
    /// The screen is a trackpad: the pointer moves with the finger, wherever that is.
    case trackpad
    /// The pointer goes where the finger touches.
    case direct
}

/// The remote pointer, as this device moves it. Positions are always sent as absolute ones, so the
/// two ends cannot drift apart.
public struct RemotePointer: Equatable {
    /// 0...1 on each axis of the remote display.
    public private(set) var position = CGPoint(x: 0.5, y: 0.5)
    /// Buttons held, as `InputEvent.mouseButtons` has them.
    public private(set) var buttons: UInt8 = 0

    public static let left: UInt8 = 1, right: UInt8 = 2, middle: UInt8 = 4

    public init() {}

    public static func event(at p: CGPoint) -> InputEvent {
        func wire(_ v: CGFloat) -> UInt16 { UInt16((min(max(v, 0), 1) * 32767).rounded()) }
        return .mouseAbs(x: wire(p.x), y: wire(p.y))
    }

    public mutating func move(to p: CGPoint) -> InputEvent {
        position = CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1))
        return Self.event(at: position)
    }

    /// Move as a trackpad does: `d` points of finger over a picture shown at `picture` points.
    /// Quick strokes go further than slow ones.
    public mutating func move(by d: CGSize, picture: CGSize, speed: CGFloat = 1) -> InputEvent {
        guard picture.width > 0, picture.height > 0 else { return Self.event(at: position) }
        let length = (d.width * d.width + d.height * d.height).squareRoot()
        let gain = speed * min(1 + length / 12, 3)
        return move(to: CGPoint(x: position.x + d.width * gain / picture.width, y: position.y + d.height * gain / picture.height))
    }

    /// Nil when that is what is held already.
    public mutating func hold(_ mask: UInt8) -> InputEvent? {
        guard mask != buttons else { return nil }
        buttons = mask
        return .mouseButtons(mask: mask)
    }

    public mutating func click(_ button: UInt8) -> [InputEvent] {
        let was = buttons
        return [.mouseButtons(mask: was | button), .mouseButtons(mask: was & ~button)]
    }

    public mutating func released() { buttons = 0 }
}

/// Turns the movement of two fingers into wheel events: what is on the screen follows the fingers.
/// The parts of a step too small to send are kept for the next.
public struct ScrollAccumulator: Equatable {
    /// 1/120ths of a detent for a point of movement.
    static let perPoint: CGFloat = 3
    private var rest = CGSize.zero
    public init() {}

    public mutating func add(_ d: CGSize) -> InputEvent? {
        rest.width += d.width * Self.perPoint; rest.height += d.height * Self.perPoint
        let x = min(max(rest.width.rounded(.towardZero), -32767), 32767), y = min(max(rest.height.rounded(.towardZero), -32767), 32767)
        guard x != 0 || y != 0 else { return nil }
        rest.width -= x; rest.height -= y
        // Fingers going down bring in what is above (up is positive); going right, what is to the left (right is positive).
        return .wheel(dy: Int16(y), dx: Int16(-x))
    }
    public mutating func reset() { rest = .zero }
}

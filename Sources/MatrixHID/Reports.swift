import Foundation

/// HID modifier bits as they appear in the first byte of a keyboard report.
public struct Modifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let leftCtrl = Modifiers(rawValue: 0x01), leftShift = Modifiers(rawValue: 0x02)
    public static let leftAlt = Modifiers(rawValue: 0x04), leftGui = Modifiers(rawValue: 0x08)
    public static let rightCtrl = Modifiers(rawValue: 0x10), rightShift = Modifiers(rawValue: 0x20)
    public static let rightAlt = Modifiers(rawValue: 0x40), rightGui = Modifiers(rawValue: 0x80)
    /// AltGr is the right Alt key.
    public static let altGr = rightAlt
}

/// Tracks which keys are held and renders the 6-key boot-protocol report (without the reserved byte).
public struct KeyboardState: Equatable, Sendable {
    public private(set) var modifiers: UInt8 = 0
    public private(set) var keys: [UInt8] = []      // press order, no duplicates
    public init() {}

    /// Returns true if the state changed.
    @discardableResult public mutating func press(_ usage: UInt16) -> Bool {
        if usage >= 0xE0 && usage <= 0xE7 {
            let bit = UInt8(1) << UInt8(usage - 0xE0)
            if modifiers & bit != 0 { return false }
            modifiers |= bit; return true
        }
        guard usage >= 0x04 && usage <= 0xDF else { return false }
        let u = UInt8(usage)
        if keys.contains(u) { return false }
        keys.append(u); return true
    }

    @discardableResult public mutating func release(_ usage: UInt16) -> Bool {
        if usage >= 0xE0 && usage <= 0xE7 {
            let bit = UInt8(1) << UInt8(usage - 0xE0)
            if modifiers & bit == 0 { return false }
            modifiers &= ~bit; return true
        }
        guard let i = keys.firstIndex(of: UInt8(truncatingIfNeeded: usage)), usage <= 0xDF else { return false }
        keys.remove(at: i); return true
    }

    public mutating func releaseAll() { modifiers = 0; keys.removeAll() }

    /// 7 bytes: modifiers then six key slots. More than six keys reports ErrorRollOver (0x01) in every slot.
    public var report: Data {
        var d = Data([modifiers])
        if keys.count > 6 { d.append(Data(repeating: 0x01, count: 6)) }
        else { d.append(contentsOf: keys); d.append(Data(count: 6 - keys.count)) }
        return d
    }

    public static func report(modifiers: UInt8, key: UInt8) -> Data { Data([modifiers, key, 0, 0, 0, 0, 0]) }
}

public enum MouseReport {
    public static func absolute(buttons: UInt8, x: UInt16, y: UInt16, wheel: Int8 = 0, pan: Int8 = 0) -> Data {
        let cx = min(x, 32767), cy = min(y, 32767)
        return Data([buttons, UInt8(cx & 0xff), UInt8(cx >> 8), UInt8(cy & 0xff), UInt8(cy >> 8), UInt8(bitPattern: wheel), UInt8(bitPattern: pan)])
    }

    /// Relative moves larger than one report can carry are split into several.
    public static func relative(buttons: UInt8, dx: Int, dy: Int, wheel: Int8 = 0, pan: Int8 = 0) -> [Data] {
        var out = [Data](); var rx = dx, ry = dy; var first = true
        repeat {
            let sx = max(-127, min(127, rx)), sy = max(-127, min(127, ry))
            out.append(Data([buttons, UInt8(bitPattern: Int8(sx)), UInt8(bitPattern: Int8(sy)),
                             UInt8(bitPattern: first ? wheel : 0), UInt8(bitPattern: first ? pan : 0)]))
            rx -= sx; ry -= sy; first = false
        } while rx != 0 || ry != 0
        return out
    }
}

/// Accumulates high-resolution scroll (1/120 detent units) into whole HID wheel detents.
public struct WheelAccumulator: Sendable {
    private var remY = 0, remX = 0
    public init() {}
    public mutating func add(dy: Int, dx: Int) -> (wheel: Int8, pan: Int8) {
        remY += dy; remX += dx
        let wy = max(-127, min(127, remY / 120)), wx = max(-127, min(127, remX / 120))
        remY -= wy * 120; remX -= wx * 120
        return (Int8(wy), Int8(wx))
    }
}

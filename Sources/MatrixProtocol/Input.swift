import Foundation

/// Input events sent by the controlling client on the input channel.
/// Wire layout: `type u8 | tid u16 | fields`. Keys are USB HID usages (keyboard page 0x07),
/// including modifiers 0xE0...0xE7, so they are independent of the client's keyboard layout.
public enum InputEvent: Equatable, Sendable {
    case keyDown(usage: UInt16)
    case keyUp(usage: UInt16)
    /// Absolute pointer position, 0...32767 on each axis across the target's screen.
    case mouseAbs(x: UInt16, y: UInt16)
    case mouseRel(dx: Int16, dy: Int16)
    /// Full button state. bit0 left, bit1 right, bit2 middle, bit3 back, bit4 forward.
    case mouseButtons(mask: UInt8)
    /// Scroll in 1/120ths of a detent; positive `dy` scrolls up, positive `dx` scrolls right.
    case wheel(dy: Int16, dx: Int16)
    /// Consumer page (0x0C) usage, for example volume and media keys.
    case consumer(usage: UInt16, down: Bool)
    case releaseAll
    /// A key down that also says what it stands for on the client's keyboard: `char` with the Shift
    /// and Alt held, `base` with nothing held (Unicode scalars; 0 for none). `dead`: the key is an
    /// accent waiting for its letter, and `char` is the accent. The server uses them to find the
    /// same character on a target whose layout differs (`KeyTranslator`). The key goes up with
    /// `keyUp` and the same usage. Only sent to servers whose `welcome` lists `keyCharFeature`.
    case keyChar(usage: UInt16, char: UInt32, base: UInt32, dead: Bool = false)

    public static let keyCharFeature = "input.keychar"

    var type: UInt8 {
        switch self {
        case .keyDown: return 1; case .keyUp: return 2; case .mouseAbs: return 3; case .mouseRel: return 4
        case .mouseButtons: return 5; case .wheel: return 6; case .consumer: return 7; case .releaseAll: return 8
        case .keyChar: return 9
        }
    }

    public func encode(tid: UInt16) -> Data {
        var w = ByteWriter(capacity: 8)
        w.u8(type); w.u16(tid)
        switch self {
        case .keyDown(let u), .keyUp(let u): w.u16(u)
        case .mouseAbs(let x, let y): w.u16(x); w.u16(y)
        case .mouseRel(let dx, let dy): w.i16(dx); w.i16(dy)
        case .mouseButtons(let m): w.u8(m)
        case .wheel(let dy, let dx): w.i16(dy); w.i16(dx)
        case .consumer(let u, let down): w.u16(u); w.u8(down ? 1 : 0)
        case .releaseAll: break
        case .keyChar(let u, let c, let b, let dead): w.u16(u); w.u32(c); w.u32(b); w.u8(dead ? 1 : 0)
        }
        return w.data
    }

    public static func decode(_ data: Data) throws -> (tid: UInt16, event: InputEvent) {
        var r = ByteReader(data)
        let type = try r.u8(), tid = try r.u16()
        let e: InputEvent
        switch type {
        case 1: e = .keyDown(usage: try r.u16())
        case 2: e = .keyUp(usage: try r.u16())
        case 3: e = .mouseAbs(x: try r.u16(), y: try r.u16())
        case 4: e = .mouseRel(dx: try r.i16(), dy: try r.i16())
        case 5: e = .mouseButtons(mask: try r.u8())
        case 6: e = .wheel(dy: try r.i16(), dx: try r.i16())
        case 7: e = .consumer(usage: try r.u16(), down: try r.u8() != 0)
        case 8: e = .releaseAll
        case 9: e = .keyChar(usage: try r.u16(), char: try r.u32(), base: try r.u32(), dead: try r.u8() & 1 != 0)
        default: throw ByteError.invalid("input type \(type)")
        }
        return (tid, e)
    }
}

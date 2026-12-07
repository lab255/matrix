import Foundation
import CoreGraphics
import ApplicationServices

/// A "bridge" for the server Mac itself: speaks the HID bridge protocol like `SimulatedBridge`, and
/// turns each delivered report into macOS input events on one display. The controller, typing engine
/// and paste work unchanged. Posting events needs the Accessibility permission; until it is granted
/// the link reports the target as not listening, so clients show input as unavailable.
public final class LocalInputLink: HIDLink {
    private let bridge = SimulatedBridge(queueSize: 32, autoDrain: true)
    private let injector: MacEventInjector
    private var trustedCheckedAt = DispatchTime(uptimeNanoseconds: 0)
    public var onBytes: ((Data) -> Void)? {
        get { bridge.onBytes }
        set { bridge.onBytes = newValue }
    }

    public init(displayID: CGDirectDisplayID) {
        injector = MacEventInjector(displayID: displayID)
        bridge.recordsDelivered = false
        bridge.usbConfigured = LocalInputLink.trusted(prompt: false)
        bridge.onDeliver = { [injector] r in injector.apply(r) }
    }

    /// Whether this process may post input events. `prompt: true` shows the system prompt once.
    @discardableResult
    public static func trusted(prompt: Bool) -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary)
    }

    public func write(_ data: Data) {
        // Heartbeats arrive four times a second; notice a permission granted or revoked within a second.
        let now = DispatchTime.now()
        if now.uptimeNanoseconds - trustedCheckedAt.uptimeNanoseconds > 1_000_000_000 {
            trustedCheckedAt = now
            bridge.usbConfigured = LocalInputLink.trusted(prompt: false)
        }
        bridge.write(data)
    }
}

/// Replays HID reports as CGEvents: keyboard reports are compared with the previous one to find the
/// keys pressed and released, pointer reports move the cursor and press buttons on one display.
final class MacEventInjector {
    let displayID: CGDirectDisplayID
    private let source = CGEventSource(stateID: .hidSystemState)
    private var keyModifiers: UInt8 = 0
    private var keys = Set<UInt8>()
    private var buttons: UInt8 = 0
    // Click counting, so double and triple clicks are recognised.
    private var lastDown: (button: UInt8, at: UInt64, point: CGPoint)?
    private var clickCount = 1

    /// HID keyboard usages to macOS virtual key codes: the inverse of `KeyMaps.macVirtualKey`.
    static let virtualKey: [UInt8: CGKeyCode] = {
        var m = [UInt8: CGKeyCode]()
        for (vk, usage) in KeyMaps.macVirtualKey where usage <= 0xFF {
            if m[UInt8(usage)] == nil || vk < m[UInt8(usage)]! { m[UInt8(usage)] = CGKeyCode(vk) }
        }
        return m
    }()
    /// Modifier bits of the keyboard report (left ctrl, shift, alt, gui, then right) as virtual key codes.
    static let modifierKeys: [CGKeyCode] = [0x3B, 0x38, 0x3A, 0x37, 0x3E, 0x3C, 0x3D, 0x36]

    init(displayID: CGDirectDisplayID) { self.displayID = displayID }

    func apply(_ r: SimulatedBridge.Report) {
        let p = [UInt8](r.payload)
        switch r.type {
        case .keyboard where p.count == 7: keyboard(modifiers: p[0], keys: Array(p[1...6]))
        case .mouseAbs where p.count == 7:
            let x = Double(UInt16(p[1]) | UInt16(p[2]) << 8), y = Double(UInt16(p[3]) | UInt16(p[4]) << 8)
            let b = CGDisplayBounds(displayID)
            let point = CGPoint(x: b.minX + min(1, x / 32767) * (b.width - 1), y: b.minY + min(1, y / 32767) * (b.height - 1))
            pointer(buttons: p[0], to: point, delta: nil, wheel: Int8(bitPattern: p[5]), pan: Int8(bitPattern: p[6]))
        case .mouseRel where p.count == 5:
            let dx = Int8(bitPattern: p[1]), dy = Int8(bitPattern: p[2])
            let b = CGDisplayBounds(displayID)
            let here = CGEvent(source: nil)?.location ?? CGPoint(x: b.midX, y: b.midY)
            let point = CGPoint(x: max(b.minX, min(b.maxX - 1, here.x + CGFloat(dx))), y: max(b.minY, min(b.maxY - 1, here.y + CGFloat(dy))))
            pointer(buttons: p[0], to: point, delta: (Int64(dx), Int64(dy)), wheel: Int8(bitPattern: p[3]), pan: Int8(bitPattern: p[4]))
        // Consumer (media) keys are not injected locally.
        default: break
        }
    }

    // MARK: keyboard

    private var flags: CGEventFlags {
        var f = CGEventFlags()
        let m = keyModifiers
        if m & 0x11 != 0 { f.insert(.maskControl) }
        if m & 0x22 != 0 { f.insert(.maskShift) }
        if m & 0x44 != 0 { f.insert(.maskAlternate) }
        if m & 0x88 != 0 { f.insert(.maskCommand) }
        return f
    }

    private func keyboard(modifiers: UInt8, keys newKeys: [UInt8]) {
        if newKeys.contains(0x01) { return }            // rollover error: keep the previous state
        let changed = keyModifiers ^ modifiers
        for bit in 0..<8 where changed & (1 << bit) != 0 {
            let down = modifiers & (1 << bit) != 0
            if down { keyModifiers |= 1 << bit } else { keyModifiers &= ~(1 << bit) }
            postKey(MacEventInjector.modifierKeys[bit], down: down)
        }
        let now = Set(newKeys.filter { $0 != 0 })
        for k in keys.subtracting(now) { if let vk = MacEventInjector.virtualKey[k] { postKey(vk, down: false) } }
        for k in newKeys where k != 0 && !keys.contains(k) { if let vk = MacEventInjector.virtualKey[k] { postKey(vk, down: true) } }
        keys = now
    }

    private func postKey(_ vk: CGKeyCode, down: Bool) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: down) else { return }
        e.flags = flags
        e.post(tap: .cghidEventTap)
    }

    // MARK: pointer

    private func pointer(buttons new: UInt8, to point: CGPoint, delta: (Int64, Int64)?, wheel: Int8, pan: Int8) {
        let old = buttons
        // Movement first, as a drag when a button is held.
        let held = old & 0x07
        let moveType: CGEventType = held & 1 != 0 ? .leftMouseDragged : held & 2 != 0 ? .rightMouseDragged : held & 4 != 0 ? .otherMouseDragged : .mouseMoved
        if let e = CGEvent(mouseEventSource: source, mouseType: moveType, mouseCursorPosition: point, mouseButton: held & 2 != 0 ? .right : held & 4 != 0 ? .center : .left) {
            if let delta { e.setIntegerValueField(.mouseEventDeltaX, value: delta.0); e.setIntegerValueField(.mouseEventDeltaY, value: delta.1) }
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
        for bit: UInt8 in [1, 2, 4] where (old ^ new) & bit != 0 {
            let down = new & bit != 0
            let (type, button): (CGEventType, CGMouseButton) = switch bit {
                case 1: (down ? .leftMouseDown : .leftMouseUp, .left)
                case 2: (down ? .rightMouseDown : .rightMouseUp, .right)
                default: (down ? .otherMouseDown : .otherMouseUp, .center)
            }
            if down {
                let now = DispatchTime.now().uptimeNanoseconds
                if let l = lastDown, l.button == bit, now - l.at < 500_000_000, abs(l.point.x - point.x) < 5, abs(l.point.y - point.y) < 5 { clickCount += 1 }
                else { clickCount = 1 }
                lastDown = (bit, now, point)
            }
            guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { continue }
            e.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
        buttons = new
        if wheel != 0 || pan != 0,
           // HID pan is positive to the right; macOS's horizontal wheel is positive to the left.
           let e = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: Int32(wheel), wheel2: -Int32(pan), wheel3: 0) {
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }
}

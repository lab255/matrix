import Foundation
import MatrixProtocol

/// Modifier keys, as USB HID usages.
public enum ModifierKey: UInt16, CaseIterable, Sendable {
    case control = 0xE0, shift = 0xE1, option = 0xE2, command = 0xE3
}

/// The modifier buttons over the on-screen keyboard: a tap holds one for the next key, a second
/// keeps it down until a third.
public struct StickyModifiers: Equatable {
    public enum State: Equatable, Sendable { case off, once, locked }
    private var states = [ModifierKey: State]()
    public init() {}

    public subscript(_ key: ModifierKey) -> State { states[key] ?? .off }
    public mutating func tap(_ key: ModifierKey) {
        switch self[key] { case .off: states[key] = .once; case .once: states[key] = .locked; case .locked: states[key] = .off }
    }
    public var held: [ModifierKey] { ModifierKey.allCases.filter { self[$0] != .off } }
    /// A key was pressed: the ones for one key only are let go of.
    public mutating func used() { states = states.filter { $0.value == .locked } }
    public mutating func clear() { states = [:] }
}

/// Keys that are not text.
public enum SpecialKey: UInt16, CaseIterable, Sendable {
    case enter = 0x28, escape = 0x29, delete = 0x2A, tab = 0x2B, space = 0x2C
    case f1 = 0x3A, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12
    case home = 0x4A, pageUp = 0x4B, forwardDelete = 0x4C, end = 0x4D, pageDown = 0x4E
    case right = 0x4F, left = 0x50, down = 0x51, up = 0x52
}

public enum Typing {
    /// Longer text is given to the server to type (`paste`) rather than sent key by key.
    public static let mostKeys = 32

    /// Where a US keyboard has a character. The server finds the same character on the target's
    /// own layout if it can (`InputEvent.keyChar`).
    static let us: [Character: (usage: UInt16, shift: Bool)] = {
        var t = [Character: (usage: UInt16, shift: Bool)]()
        for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() {
            t[c] = (0x04 + UInt16(i), false); t[Character(c.uppercased())] = (0x04 + UInt16(i), true)
        }
        for (i, c) in "1234567890".enumerated() { t[c] = (0x1E + UInt16(i), false) }
        for (i, c) in "!@#$%^&*()".enumerated() { t[c] = (0x1E + UInt16(i), true) }
        let others: [UInt16] = [0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38]
        for (c, u) in zip("-=[]\\;'`,./", others) { t[c] = (u, false) }
        for (c, u) in zip("_+{}|:\"~<>?", others) { t[c] = (u, true) }
        t[" "] = (SpecialKey.space.rawValue, false)
        t["\n"] = (SpecialKey.enter.rawValue, false); t["\t"] = (SpecialKey.tab.rawValue, false)
        return t
    }()

    /// The on-screen keyboard makes curly quotes and long dashes; what a person at a keyboard means is these.
    public static func plain(_ text: String) -> String {
        var s = text
        for (a, b) in [("\u{2018}", "'"), ("\u{2019}", "'"), ("\u{201C}", "\""), ("\u{201D}", "\""), ("\u{2013}", "-"), ("\u{00A0}", " "), ("\r\n", "\n"), ("\r", "\n")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        return s
    }

    public static func press(_ usage: UInt16, holding: [ModifierKey] = []) -> [InputEvent] {
        holding.map { .keyDown(usage: $0.rawValue) } + [.keyDown(usage: usage), .keyUp(usage: usage)] + holding.reversed().map { .keyUp(usage: $0.rawValue) }
    }

    /// The keys that type one character; nil if a US keyboard has none for it.
    /// - Parameter characters: the server takes `keyChar`.
    public static func press(_ c: Character, holding: [ModifierKey] = [], characters: Bool) -> [InputEvent]? {
        guard let key = us[c] else { return nil }
        // Return and Tab are keys, not text.
        guard characters, c != "\n", c != "\t", let scalar = c.unicodeScalars.first else {
            return press(key.usage, holding: key.shift && !holding.contains(.shift) ? holding + [.shift] : holding)
        }
        let mods = key.shift && !holding.contains(.shift) ? holding + [.shift] : holding
        let base = us.first { $0.value.usage == key.usage && !$0.value.shift }?.key.unicodeScalars.first?.value ?? 0
        let shortcut = holding.contains(.command) || holding.contains(.control)
        let char = shortcut && !mods.filter({ $0 == .shift || $0 == .option }).isEmpty ? 0 : scalar.value
        return mods.map { .keyDown(usage: $0.rawValue) } + [.keyChar(usage: key.usage, char: char, base: base), .keyUp(usage: key.usage)]
            + mods.reversed().map { .keyUp(usage: $0.rawValue) }
    }

    /// The keys for some text, or nil if it is better pasted: it is long, or has characters a US keyboard lacks.
    public static func keys(for text: String, characters: Bool) -> [InputEvent]? {
        guard text.count <= mostKeys else { return nil }
        var out = [InputEvent]()
        for c in text { guard let e = press(c, characters: characters) else { return nil }; out += e }
        return out
    }
}

/// A keyboard attached to this device. iOS gives HID usages as they are.
public struct HardwareKeyboard: Equatable {
    private var down = Set<UInt16>()
    public init() {}

    /// - Parameters:
    ///   - text: what the key types with the modifiers held; `base` without any.
    ///   - characters: the server takes `keyChar`.
    public mutating func press(_ usage: UInt16, text: String, base: String, characters: Bool) -> [InputEvent] {
        guard (0x04...0xE7).contains(usage), down.insert(usage).inserted else { return [] }
        // Arrows and the like come with names for text, and the keypad is the same everywhere.
        guard characters, usage < 0xE0, !(0x54...0x63).contains(usage), let char = Self.scalar(text) else { return [.keyDown(usage: usage)] }
        let b = Self.scalar(base.lowercased()) ?? 0
        let shortcut = !down.isDisjoint(with: [0xE0, 0xE3, 0xE4, 0xE7]), altered = !down.isDisjoint(with: [0xE1, 0xE2, 0xE5, 0xE6])
        return [.keyChar(usage: usage, char: shortcut ? (altered ? 0 : b) : char, base: b)]
    }

    public mutating func release(_ usage: UInt16) -> [InputEvent] {
        guard down.remove(usage) != nil else { return [] }
        var out = [InputEvent.keyUp(usage: usage)]
        // iOS does not always say that a key was let go of while Command was down.
        if usage == 0xE3 || usage == 0xE7 {
            for u in down.sorted() where u < 0xE0 { out.append(.keyUp(usage: u)); down.remove(u) }
        }
        return out
    }

    public mutating func reset() { down = [] }

    private static func scalar(_ s: String) -> UInt32? {
        guard s.unicodeScalars.count == 1, let c = s.unicodeScalars.first, c.value >= 0x20, c.value != 0x7F, !(0xF700...0xF8FF).contains(c.value) else { return nil }
        return c.value
    }
}

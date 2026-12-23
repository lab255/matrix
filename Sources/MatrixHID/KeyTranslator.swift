import Foundation
import MatrixProtocol

/// Puts what a person typed onto the keys of a target whose keyboard layout differs from theirs.
///
/// HID carries key positions. With the same layout at both ends that is all there is to it, but a
/// German keyboard's Z sits where a US target has Y. A client that knows its own layout therefore
/// says, with each key, which character it stands for (`InputEvent.keyChar`), and this finds the
/// key, and the Shift or AltGr, that gives the same character on the target. Where both ends agree
/// the result is the position that was pressed, untouched.
///
/// Three kinds of key press are treated differently:
/// - **Text** must come out as the same character, so Shift, Alt and AltGr are changed on the
///   target for as long as the key needs it.
/// - **Shortcuts** (Ctrl or GUI held) go to the key that carries the same letter: ⌘Z is undo on
///   both, wherever Z is.
/// - Anything the target's layout has no key for goes by position, as before.
public struct KeyTranslator: Sendable {
    /// Keys down on the client, by position, and the key each holds down on the target (nil: none,
    /// for a dead key that the target has no counterpart for).
    private var keys = [UInt16: UInt16?]()
    /// Modifiers held on the client, and the ones the target currently sees.
    private var held: Modifiers = [], shown: Modifiers = []
    /// The target has been sent a dead key of its own and waits for the letter.
    private var deadSent = false

    private static let shifts: Modifiers = [.leftShift, .rightShift], alts: Modifiers = [.leftAlt, .rightAlt]
    private static let controls: Modifiers = [.leftCtrl, .rightCtrl], guis: Modifiers = [.leftGui, .rightGui]

    public init() {}

    /// Everything has been let go of on the target (a hand-over, a paste): start from nothing held.
    public mutating func reset() { self = KeyTranslator() }

    /// The events to send to the target for one from the client.
    /// - Parameter layout: the target's layout; nil if it is not known, and keys go by position.
    public mutating func translate(_ event: InputEvent, layout: KeyboardLayout?) -> [InputEvent] {
        switch event {
        case .keyDown(let u):
            if let m = Self.modifier(u) {
                held.insert(m); shown.insert(m)
                return [event]
            }
            deadSent = false
            return press(u, as: Chord(UInt8(truncatingIfNeeded: u), held), exactly: u)
        case .keyUp(let u):
            if let m = Self.modifier(u) {
                held.remove(m)
                // Already let go of on the target, for the character before this: nothing to undo.
                guard shown.contains(m) else { return [] }
                shown.remove(m)
                return [event]
            }
            guard let down = keys.removeValue(forKey: u) else { return [event] }
            guard let target = down else { return [] }
            // A Shift or AltGr that was only there for this key goes with it. One that was taken
            // away comes back with the next key that wants it, not now: an Alt pressed and let go
            // of by itself opens a menu on some systems.
            let up: [InputEvent] = keys.values.contains(target) ? [] : [.keyUp(usage: target)]
            return up + show(shown.intersection(held))
        case .keyChar(let u, let char, let base, let dead):
            // A key repeating by itself on the client also repeats on the target.
            guard keys[u] == nil else { return [] }
            return type(u, char: Self.character(char), base: Self.character(base), dead: dead, layout: layout)
        case .mouseButtons, .wheel:
            return show(held) + [event]
        case .releaseAll:
            reset()
            return [event]
        case .mouseAbs, .mouseRel, .consumer:
            return [event]
        }
    }

    // MARK: finding the key

    private mutating func type(_ u: UInt16, char: Character?, base: Character?, dead: Bool, layout: KeyboardLayout?) -> [InputEvent] {
        let position = Chord(UInt8(truncatingIfNeeded: u), held)
        let afterDead = deadSent
        deadSent = false
        // The keypad's keys are the same everywhere, and no layout here lists them.
        guard let layout, u <= 0xFF, !(0x54...0x63).contains(u) else { return press(u, as: position, exactly: u) }

        if dead {
            guard let char else { return press(u, as: position, exactly: u) }
            if let own = layout.deadKeys[KeyboardLayout.accent(char)] {
                deadSent = true
                return press(u, as: own)
            }
            // The client sends the composed letter next; until then the target has nothing to show.
            keys[u] = .some(nil)
            return []
        }

        // Ctrl with the right Alt is how some browsers report AltGr.
        let altGr = held.contains(.rightAlt) && held.contains(.leftCtrl) && held.isDisjoint(with: Self.guis)
        let shortcut = !held.isDisjoint(with: Self.controls.union(Self.guis)) && !altGr
        if shortcut { return press(u, as: self.shortcut(position, char: char, base: base, layout: layout)) }

        // Alt with a key is a shortcut on most systems, and a character on a Mac. It is taken as
        // the character where the client's layout has no other way to it (@ on a German Mac), where
        // the target would show the same one, or where it is the right Alt, which is AltGr.
        if !held.isDisjoint(with: Self.alts), !altGr {
            guard let char, char.isASCII || layout.usesOption || held.contains(.rightAlt), layout.chords(for: char) != nil else {
                return press(u, as: self.shortcut(position, char: nil, base: base, layout: layout))
            }
        }
        guard let char, let chords = layout.chords(for: char), let last = chords.last else { return press(u, as: position, exactly: u) }
        // The accent is already on its way: only the letter is missing.
        if afterDead || chords.count == 1 { return press(u, as: keepingShift(last, char: char, layout: layout)) }
        var out = [InputEvent]()
        for c in chords.dropLast() {
            out += show(c.modifiers, for: c)
            out += [.keyDown(usage: UInt16(c.usage)), .keyUp(usage: UInt16(c.usage))]
        }
        return out + press(u, as: last)
    }

    /// The key for a shortcut: the one that carries the same letter, with the modifiers as held.
    private func shortcut(_ position: Chord, char: Character?, base: Character?, layout: KeyboardLayout) -> Chord {
        // "⌘+" is Shift with = on one keyboard and a key of its own on another.
        if let char, !char.isLetter, let c = single(char, layout), c.modifiers.isSubset(of: .leftShift) {
            return Chord(c.usage, held.subtracting(Self.shifts).union(satisfying(c.modifiers, Self.shifts, .leftShift)))
        }
        if let base, let c = single(Character(base.lowercased()), layout), c.modifiers.isEmpty { return Chord(c.usage, held) }
        return position
    }

    /// For a letter whose capital is on the same key, Shift stays as the person holds it: Caps Lock
    /// is then the target's to apply, and it is not applied twice.
    private func keepingShift(_ c: Chord, char: Character, layout: KeyboardLayout) -> Chord {
        guard char.isLetter, let small = layout.chords(for: Character(char.lowercased()))?.last,
              let capital = char.uppercased().count == 1 ? layout.chords(for: Character(char.uppercased()))?.last : nil,
              small.usage == capital.usage, small.modifiers.union(.leftShift) == capital.modifiers, !small.modifiers.contains(.leftShift) else { return c }
        return Chord(c.usage, small.modifiers.union(held.intersection(Self.shifts)))
    }

    private func single(_ c: Character, _ layout: KeyboardLayout) -> Chord? {
        layout.chords(for: c).flatMap { $0.count == 1 ? $0[0] : nil }
    }

    // MARK: pressing it

    /// Press the key of `chord` for the client's key `u`, with the chord's modifiers on show.
    /// - Parameter exactly: a usage that goes out as it is, whatever its size.
    private mutating func press(_ u: UInt16, as chord: Chord, exactly: UInt16? = nil) -> [InputEvent] {
        let usage = exactly ?? UInt16(chord.usage)
        let before = show(chord.modifiers, for: chord)
        // Two of the client's keys can stand for one of the target's: press it again, not twice.
        let again: [InputEvent] = keys.values.contains(usage) ? [.keyUp(usage: usage)] : []
        keys[u] = usage
        return before + again + [.keyDown(usage: usage)]
    }

    /// The modifiers of kind `kind` to show for a chord that wants some or none of them: the ones
    /// held if there are any, so that a right Shift stays a right Shift.
    private func satisfying(_ wanted: Modifiers, _ kind: Modifiers, _ standIn: Modifiers) -> Modifiers {
        guard !wanted.isDisjoint(with: kind) else { return [] }
        let have = held.intersection(kind)
        return have.isEmpty ? standIn : have
    }

    private mutating func show(_ wanted: Modifiers, for chord: Chord) -> [InputEvent] {
        var m = wanted
        if wanted != held {
            m = wanted.subtracting(Self.shifts).union(satisfying(wanted, Self.shifts, .leftShift))
        }
        // Option is either Alt key on a Mac; AltGr is only ever the right one.
        if wanted.contains(.leftAlt), !wanted.contains(.rightAlt), held.contains(.rightAlt), !held.contains(.leftAlt) {
            m.remove(.leftAlt); m.insert(.rightAlt)
        }
        return show(m)
    }

    /// Make the target see exactly these modifiers.
    private mutating func show(_ wanted: Modifiers) -> [InputEvent] {
        guard wanted != shown else { return [] }
        var out = [InputEvent]()
        let gone = shown.subtracting(wanted)
        // An Alt let go of with nothing pressed in between opens the menu bar on Windows and some
        // Linux desktops, and the character would land there. A tap of Ctrl in between stops that.
        if !gone.isDisjoint(with: Self.alts), shown.isDisjoint(with: Self.controls) {
            out += [.keyDown(usage: 0xE0), .keyUp(usage: 0xE0)]
        }
        for bit in 0..<8 where gone.rawValue & (1 << bit) != 0 { out.append(.keyUp(usage: 0xE0 + UInt16(bit))) }
        let new = wanted.subtracting(shown)
        for bit in 0..<8 where new.rawValue & (1 << bit) != 0 { out.append(.keyDown(usage: 0xE0 + UInt16(bit))) }
        shown = wanted
        return out
    }

    private static func modifier(_ u: UInt16) -> Modifiers? {
        (0xE0...0xE7).contains(u) ? Modifiers(rawValue: 1 << UInt8(u - 0xE0)) : nil
    }

    /// Nothing for 0 (no character) and for control characters, which are keys, not text.
    private static func character(_ scalar: UInt32) -> Character? {
        guard scalar >= 0x20, scalar != 0x7F, let s = Unicode.Scalar(scalar) else { return nil }
        return Character(s)
    }
}

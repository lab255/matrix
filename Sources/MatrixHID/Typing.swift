import Foundation

/// One key press with modifiers held: the unit a layout maps characters onto.
public struct Chord: Hashable, Sendable {
    public var modifiers: Modifiers
    public var usage: UInt8
    public init(_ usage: UInt8, _ modifiers: Modifiers = []) { self.usage = usage; self.modifiers = modifiers }
}

/// Maps characters to the key presses that produce them on a target configured with this layout.
/// HID carries key positions, not characters, so this must match the target's active layout.
public struct KeyboardLayout: Sendable {
    public struct DeadKey: Sendable {
        public var chord: Chord
        /// Base characters this dead key combines with on this layout.
        public var bases: Set<Character>
    }

    public private(set) var name: String
    /// Characters produced by a fixed sequence of chords (usually one).
    public private(set) var direct: [Character: [Chord]] = [:]
    /// Dead keys, by the Unicode combining mark they apply.
    public private(set) var dead: [Unicode.Scalar: DeadKey] = [:]
    /// Dead keys, by the accent each shows on its own ("^", "´").
    public private(set) var deadKeys: [Character: Chord] = [:]
    /// Some characters are typed with Option held, as on a Mac, where Alt is not a shortcut key.
    public private(set) var usesOption = false

    public init(name: String) {
        self.name = name
        direct["\n"] = [Chord(0x28)]; direct["\t"] = [Chord(0x2B)]; direct[" "] = [Chord(0x2C)]
    }

    /// Assign the characters of `plain` and `shifted` to consecutive key usages.
    public mutating func row(_ usages: [UInt8], _ plain: String, _ shifted: String) {
        precondition(plain.count == usages.count && shifted.count == usages.count, "row length mismatch in \(name)")
        for (u, c) in zip(usages, plain) where c != "\0" { direct[c] = [Chord(u)] }
        for (u, c) in zip(usages, shifted) where c != "\0" { direct[c] = [Chord(u, .leftShift)] }
    }

    public mutating func key(_ c: Character, _ usage: UInt8, _ mods: Modifiers = []) { sequence(c, [Chord(usage, mods)]) }

    /// A character typed by several key presses in order.
    public mutating func sequence(_ c: Character, _ chords: [Chord]) {
        direct[c] = chords
        if chords.contains(where: { $0.modifiers.contains(.leftAlt) }) { usesOption = true }
    }

    /// A dead key whose letters are all listed as sequences; on its own it types `accent` with Space.
    public mutating func addDeadKey(_ accent: Character, _ chord: Chord) {
        let name = KeyboardLayout.accent(accent)
        if deadKeys[name] == nil { deadKeys[name] = chord }
        if direct[accent] == nil { direct[accent] = [chord, Chord(0x2C)] }
    }

    /// A dead key: `mark` is the combining scalar, `spacing` the standalone character it types with Space.
    public mutating func deadKey(mark: Unicode.Scalar, spacing: Character?, _ chord: Chord, bases: String) {
        dead[mark] = DeadKey(chord: chord, bases: Set(bases))
        if let spacing { direct[spacing] = [chord, Chord(0x2C)] }
        if let accent = spacing ?? KeyboardLayout.accents[mark] { deadKeys[KeyboardLayout.accent(accent)] = chord }
    }

    /// The accents of combining marks, for dead keys whose accent has a key of its own as well.
    private static let accents: [Unicode.Scalar: Character] = ["\u{0300}": "`", "\u{0301}": "´", "\u{0302}": "^", "\u{0303}": "~", "\u{0308}": "¨"]

    /// An accent as every layout here names it: some systems show the narrow forms ˆ and ˜.
    static func accent(_ c: Character) -> Character { c == "ˆ" ? "^" : c == "˜" ? "~" : c }

    /// The chords that type `c`, or nil if this layout cannot produce it.
    public func chords(for c: Character) -> [Chord]? {
        if let d = direct[c] { return d }
        // Try base letter plus one combining mark via a dead key.
        let scalars = Array(String(c).decomposedStringWithCanonicalMapping.unicodeScalars)
        guard scalars.count == 2, let dk = dead[scalars[1]] else { return nil }
        let base = Character(scalars[0])
        guard dk.bases.contains(base), let baseChords = direct[base] else { return nil }
        return [dk.chord] + baseChords
    }

    public static func named(_ name: String) -> KeyboardLayout? { Layouts.all[name] }

    /// A built-in layout by name, one of macOS's own ("mac:German"; on the main thread only), or a
    /// layout file when the value ends in `.json`.
    public static func load(_ nameOrPath: String) throws -> KeyboardLayout {
        if nameOrPath.hasSuffix(".json") {
            let url = URL(fileURLWithPath: (nameOrPath as NSString).expandingTildeInPath)
            return try KeyboardLayout(json: try Data(contentsOf: url))
        }
        if nameOrPath.hasPrefix(MacLayout.prefix) {
            guard let l = MacLayout.named(nameOrPath) else { throw LayoutError.unknown(nameOrPath) }
            return l
        }
        guard let l = Layouts.all[nameOrPath] else { throw LayoutError.unknown(nameOrPath) }
        return l
    }

    /// Layout file format:
    /// ```json
    /// { "name": "example", "extends": "us",
    ///   "keys": { "é": [ { "usage": 52 }, { "usage": 8 } ], "€": [ { "usage": 34, "mods": ["altgr", "shift"] } ] } }
    /// ```
    /// Each character maps to the chords that type it, in order (so dead-key sequences are written out).
    /// `usage` is a USB HID keyboard usage; `mods` may contain shift, ctrl, alt, altgr and gui.
    /// `extends` starts from a built-in layout; otherwise only Enter, Tab and Space are predefined.
    public init(json: Data) throws {
        struct File: Decodable {
            struct Key: Decodable { let usage: UInt8; let mods: [String]? }
            let name: String; let extends: String?; let keys: [String: [Key]]
        }
        let file: File
        do { file = try JSONDecoder().decode(File.self, from: json) } catch { throw LayoutError.invalid("\(error)") }
        if let base = file.extends {
            guard let b = Layouts.all[base] else { throw LayoutError.unknown(base) }
            self = b
            self.name = file.name
        } else {
            self.init(name: file.name)
        }
        let names: [String: Modifiers] = ["shift": .leftShift, "ctrl": .leftCtrl, "alt": .leftAlt, "altgr": .altGr, "gui": .leftGui]
        for (text, keys) in file.keys {
            guard text.count == 1, !keys.isEmpty else { throw LayoutError.invalid("\"\(text)\" must be one character with at least one key") }
            direct[Character(text.precomposedStringWithCanonicalMapping)] = try keys.map { k in
                guard k.usage >= 0x04 else { throw LayoutError.invalid("\"\(text)\": usage \(k.usage) is not a key") }
                var mods: Modifiers = []
                for m in k.mods ?? [] {
                    guard let bit = names[m.lowercased()] else { throw LayoutError.invalid("\"\(text)\": unknown modifier \(m)") }
                    mods.insert(bit)
                }
                return Chord(k.usage, mods)
            }
        }
    }
}

public enum LayoutError: Error, Equatable, CustomStringConvertible {
    case unknown(String), invalid(String)
    public var description: String {
        switch self {
        case .unknown(let n): return "unknown keyboard layout \(n); built-in layouts are \(Layouts.all.keys.sorted().joined(separator: ", "))"
        case .invalid(let why): return "invalid layout file: \(why)"
        }
    }
}

public struct TypingPlan: Equatable, Sendable {
    /// Chords to send, in order. Each is one press followed by a full release.
    public var chords: [Chord] = []
    /// Number of characters from the input that will be typed.
    public var typed = 0
    /// Distinct characters the layout cannot produce, in first-seen order.
    public var unmappable: [Character] = []

    /// Keyboard reports (7 bytes each): press then release for every chord.
    public var reports: [Data] {
        var out = [Data](); out.reserveCapacity(chords.count * 2)
        for c in chords {
            out.append(KeyboardState.report(modifiers: c.modifiers.rawValue, key: c.usage))
            out.append(KeyboardState.report(modifiers: 0, key: 0))
        }
        return out
    }
}

public enum TypingEngine {
    /// Longest text accepted for typing, in UTF-8 bytes. At typical rates this is already many minutes of typing.
    public static let maxTextBytes = 256 * 1024
    /// At most this many distinct untypable characters are listed.
    public static let maxUnmappableReported = 64
    static let capsLock: UInt8 = 0x39

    /// Plan how to type `text`. Line endings are normalised to a single Enter.
    /// - Parameter capsLockOn: the target's Caps Lock LED state; if on, it is switched off for the
    ///   duration of the paste and restored afterwards.
    public static func plan(_ text: String, layout: KeyboardLayout, capsLockOn: Bool = false) -> TypingPlan {
        var plan = TypingPlan()
        let normalised = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .precomposedStringWithCanonicalMapping
        var seen = Set<Character>()
        for c in normalised {
            if let chords = layout.chords(for: c) {
                plan.chords.append(contentsOf: chords); plan.typed += 1
            } else if seen.insert(c).inserted, plan.unmappable.count < maxUnmappableReported {
                plan.unmappable.append(c)
            }
        }
        if capsLockOn && !plan.chords.isEmpty {
            plan.chords.insert(Chord(capsLock), at: 0)
            plan.chords.append(Chord(capsLock))
        }
        return plan
    }
}

import Carbon.HIToolbox
import Foundation
import MatrixProtocol

/// The keyboard layouts macOS knows, read from the system rather than from tables of our own: what
/// this Mac is set to (as the host of a viewer, or as the guest that shares its screen), and any
/// other by name for a target that is a Mac behind a HID bridge.
///
/// Text Input Sources belong to the main thread; everything that asks for them must be called there.
public enum MacLayout {
    /// Prefix of a layout name that means one of macOS's own: "mac:German".
    public static let prefix = "mac:"
    private static let identifierPrefix = "com.apple.keylayout."

    /// One layout's `uchr` data and what it is called.
    public struct Source {
        public let name: String
        let data: Data
        let keyboardType: UInt32

        /// What a key gives with these modifiers, in Carbon's form (`shiftKey`, `optionKey`).
        /// `dead` carries an accent waiting for its letter from one key to the next.
        func translate(_ keyCode: UInt16, _ modifiers: Int, dead: inout UInt32) -> String {
            data.withUnsafeBytes { raw -> String in
                guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return "" }
                var length = 0
                var chars = [UniChar](repeating: 0, count: 8)
                // An accent waits in the lower half. The upper one only remembers the accent just used.
                defer { if dead & 0xFFFF == 0 { dead = 0 } }
                let status = UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDown), UInt32(modifiers >> 8) & 0xFF, keyboardType, 0, &dead, chars.count, &length, &chars)
                return status == noErr ? String(decoding: chars.prefix(length), as: UTF16.self) : ""
            }
        }
    }

    private static func source(_ s: TISInputSource) -> Source? {
        guard let raw = TISGetInputSourceProperty(s, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        let name = TISGetInputSourceProperty(s, kTISPropertyLocalizedName).map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String }
        return Source(name: name ?? "this Mac's layout", data: data, keyboardType: UInt32(LMGetKbdType()))
    }

    /// The layout this Mac's keyboard has now. (For an input method, such as Pinyin, the layout under it.)
    public static func current() -> Source? {
        dispatchPrecondition(condition: .onQueue(.main))
        return TISCopyCurrentKeyboardLayoutInputSource().flatMap { source($0.takeRetainedValue()) }
    }

    /// One of macOS's layouts by its short name, as in "mac:German" or "mac:Swiss French".
    public static func named(_ name: String) -> KeyboardLayout? {
        source(named: name).map { layout($0, called: name) }
    }

    static func source(named name: String) -> Source? {
        dispatchPrecondition(condition: .onQueue(.main))
        guard name.hasPrefix(prefix) else { return nil }
        let id = identifierPrefix + name.dropFirst(prefix.count)
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource], let s = list.first else { return nil }
        return source(s)
    }

    /// Mac layouts worth offering in a menu; any other can be named in the configuration.
    public static let common = ["ABC", "British", "Canadian-CSA", "French", "German", "Italian-Pro", "Portuguese", "Spanish-ISO", "SwissFrench", "SwissGerman",
                                "Swedish-Pro", "Danish", "Norwegian", "Dvorak", "Colemak"].map { prefix + $0 }

    /// The layout as a table from characters to keys, worked out by asking what every key gives.
    public static func layout(_ s: Source, called name: String? = nil) -> KeyboardLayout {
        var out = KeyboardLayout(name: name ?? s.name)
        let combinations: [(carbon: Int, hid: Modifiers)] = [(0, []), (shiftKey, .leftShift), (optionKey, .leftAlt), (optionKey | shiftKey, [.leftAlt, .leftShift])]
        // Only keys that type something. The lowest key codes first, so that the main keys win over odd ones.
        let keys = KeyMaps.macVirtualKey.filter { (0x04...0x27).contains($0.value) || (0x2D...0x38).contains($0.value) || $0.value == 0x64 }.sorted { $0.key < $1.key }
        func visible(_ t: String) -> Character? {
            let c = t.precomposedStringWithCanonicalMapping
            guard c.count == 1, let u = c.unicodeScalars.first, u.value > 0x20, u.value != 0x7F, u.properties.generalCategory != .privateUse else { return nil }
            return c.first
        }
        var deadKeys = [(state: UInt32, chord: Chord)]()
        // Characters with fewer modifiers win: the simplest way to type each.
        for m in combinations {
            for (code, usage) in keys {
                var dead: UInt32 = 0
                let text = s.translate(code, m.carbon, dead: &dead)
                let chord = Chord(UInt8(usage), m.hid)
                if dead != 0 {
                    var state = dead
                    deadKeys.append((dead, chord))
                    if let accent = visible(s.translate(UInt16(kVK_Space), 0, dead: &state)) { out.addDeadKey(accent, chord) }
                } else if let c = visible(text), out.direct[c] == nil { out.key(c, UInt8(usage), m.hid) }
            }
        }
        for d in deadKeys {
            for m in combinations.prefix(2) {
                for (code, usage) in keys {
                    var state = d.state
                    if let c = visible(s.translate(code, m.carbon, dead: &state)), state == 0, out.direct[c] == nil {
                        out.sequence(c, [d.chord, Chord(UInt8(usage), m.hid)])
                    }
                }
            }
        }
        return out
    }

    /// Call `changed` now and whenever the layout is switched. Needs the main run loop.
    public static func watch(_ changed: @escaping (Source) -> Void) {
        let tell = { if let s = current() { changed(s) } }
        _ = DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { _ in tell() }
        if Thread.isMainThread { tell() } else { DispatchQueue.main.async(execute: tell) }
    }
}

/// What this Mac's own keyboard types: turns a key press into the event that says which character it stands for.
public struct HostKeyboard {
    private var source: MacLayout.Source?
    private var dead: UInt32 = 0
    public var name: String? { source?.name }

    public init(_ source: MacLayout.Source?) { self.source = source }

    /// The event for a key going down. `keyDown` for keys that type nothing (arrows, F keys).
    /// - Parameter capsLock is not asked for: it is a key of its own, which the target has too.
    public mutating func keyDown(_ keyCode: UInt16, shift: Bool, option: Bool, shortcut: Bool) -> InputEvent? {
        guard let usage = KeyMaps.macVirtualKey[keyCode] else { return nil }
        guard let source, Self.types(usage) else { dead = 0; return .keyDown(usage: usage) }
        func scalar(_ s: String) -> UInt32 {
            let all = s.precomposedStringWithCanonicalMapping.unicodeScalars
            return all.count == 1 ? all.first!.value : 0
        }
        let modifiers = (shift ? shiftKey : 0) | (option ? optionKey : 0)
        var none: UInt32 = 0
        var base = scalar(source.translate(keyCode, 0, dead: &none))
        if none != 0 { base = 0 }
        // A shortcut neither starts nor ends an accent.
        var state = shortcut ? 0 : dead
        let text = source.translate(keyCode, modifiers, dead: &state)
        if shortcut { return .keyChar(usage: usage, char: state == 0 ? scalar(text) : 0, base: base, dead: false) }
        dead = state
        if state != 0 {
            var accent = state
            return .keyChar(usage: usage, char: scalar(source.translate(UInt16(kVK_Space), 0, dead: &accent)), base: base, dead: true)
        }
        // An accent the letter does not take comes out in front of it ("´n"): the letter is this key's.
        return .keyChar(usage: usage, char: scalar(String(text.precomposedStringWithCanonicalMapping.suffix(1))), base: base, dead: false)
    }

    /// Keys that type a character whatever the layout: the letter block, not Enter, Tab or the keypad.
    public static func types(_ usage: UInt16) -> Bool {
        (0x04...0x27).contains(usage) || (0x2C...0x38).contains(usage) || usage == 0x64
    }
}

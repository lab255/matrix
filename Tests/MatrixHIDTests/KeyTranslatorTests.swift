import Foundation
import MatrixProtocol
import Testing
@testable import MatrixHID

/// A target with a given layout, receiving what the translator sends: says which characters come out.
private struct Guest {
    let layout: KeyboardLayout
    var held: Modifiers = [], keys = Set<UInt16>(), typed = "", shortcuts = [String](), dead: Chord?
    private var sides: [Chord: Character] = [:]

    init(_ layout: KeyboardLayout) {
        self.layout = layout
        for (c, chords) in layout.direct where chords.count == 1 { sides[chords[0]] = c }
    }

    mutating func receive(_ events: [InputEvent]) {
        for e in events {
            switch e {
            case .keyDown(let u) where u >= 0xE0: held.insert(Modifiers(rawValue: 1 << UInt8(u - 0xE0)))
            case .keyUp(let u) where u >= 0xE0: held.remove(Modifiers(rawValue: 1 << UInt8(u - 0xE0)))
            case .keyDown(let u):
                keys.insert(u)
                // Which side a Shift is on makes no difference to what is typed.
                var m = held
                if m.remove(.rightShift) != nil { m.insert(.leftShift) }
                if layout.usesOption, m.remove(.rightAlt) != nil { m.insert(.leftAlt) }
                let chord = Chord(UInt8(u), m)
                if !m.isDisjoint(with: [.leftCtrl, .leftGui]), !m.contains(.rightAlt) {
                    shortcuts.append(sides[Chord(UInt8(u))].map(String.init) ?? "?"); continue
                }
                if let accent = dead {
                    dead = nil
                    typed += layout.direct.first { $0.value == [accent, chord] }.map { String($0.key) }
                        ?? layout.dead.first { $0.value.chord == accent }.flatMap { d in sides[chord].map { ("\($0)" + String(d.key)).precomposedStringWithCanonicalMapping } } ?? "?"
                } else if layout.deadKeys.values.contains(chord) { dead = chord }
                else if let c = sides[chord] { typed.append(c) }
                else { typed += "?" }
            case .keyUp(let u): keys.remove(u)
            default: break
            }
        }
    }
}

/// What a client with `host` as its layout sends for typing `text`: the keys and modifiers a person presses.
private func press(_ text: String, on host: KeyboardLayout, held: [UInt16] = []) -> [InputEvent] {
    var out = held.map { InputEvent.keyDown(usage: $0) }
    for c in text {
        let chords = host.chords(for: c)!
        for (i, k) in chords.enumerated() {
            var mods = [UInt16]()
            if k.modifiers.contains(.leftShift) { mods.append(0xE1) }
            if k.modifiers.contains(.leftAlt) { mods.append(0xE2) }
            if k.modifiers.contains(.altGr) { mods.append(0xE6) }
            out += mods.map { .keyDown(usage: $0) }
            let dead = i < chords.count - 1
            let shown = dead ? host.deadKeys.first { $0.value == k }!.key : c
            let base = host.direct.first { $0.value == [Chord(k.usage)] }?.key.unicodeScalars.first?.value ?? 0
            out += [.keyChar(usage: UInt16(k.usage), char: shown.unicodeScalars.first!.value, base: base, dead: dead), .keyUp(usage: UInt16(k.usage))]
            out += mods.reversed().map { .keyUp(usage: $0) }
        }
    }
    return out + held.reversed().map { .keyUp(usage: $0) }
}

private func type(_ text: String, from host: KeyboardLayout, to guest: KeyboardLayout, held: [UInt16] = []) -> Guest {
    var g = Guest(guest), t = KeyTranslator()
    for e in press(text, on: host, held: held) { g.receive(t.translate(e, layout: guest)) }
    return g
}

@Suite struct KeyTranslatorTests {
    static let pairs = [("us", "us"), ("us", "de"), ("us", "fr"), ("us", "uk"), ("de", "us"), ("de", "fr"), ("fr", "us"), ("fr", "de"), ("uk", "de"), ("de", "de"), ("fr", "fr")]

    @Test(arguments: pairs) func textComesOutTheSame(_ pair: (String, String)) {
        let host = Layouts.all[pair.0]!, guest = Layouts.all[pair.1]!
        // Everything typable at both ends without dead keys on the host.
        let common = host.direct.keys.filter { $0 > " " && host.chords(for: $0)?.count == 1 && guest.chords(for: $0) != nil }.sorted()
        #expect(common.count > 60)
        for c in common {
            let g = type(String(c), from: host, to: guest)
            #expect(g.typed == String(c), "\(c) from \(pair.0) to \(pair.1)")
            #expect(g.held.isEmpty && g.keys.isEmpty, "\(c) left something held")
        }
        let text = String(common)
        #expect(type(text, from: host, to: guest).typed == text)
    }

    @Test func theSameLayoutSendsThePositionsPressed() {
        var t = KeyTranslator()
        for e in press("zy\"@ß", on: Layouts.de) {
            let sent = t.translate(e, layout: Layouts.de)
            if case .keyChar(let u, _, _, _) = e { #expect(sent == [.keyDown(usage: u)]) } else { #expect(sent == [e]) }
        }
    }

    @Test func anUnknownLayoutGoesByPosition() {
        var t = KeyTranslator()
        #expect(t.translate(.keyChar(usage: 0x1C, char: 0x7A, base: 0x7A), layout: nil) == [.keyDown(usage: 0x1C)])
        #expect(t.translate(.keyUp(usage: 0x1C), layout: nil) == [.keyUp(usage: 0x1C)])
    }

    @Test func shortcutsFollowTheLetter() {
        #expect(type("z", from: Layouts.de, to: Layouts.us, held: [0xE0]).shortcuts == ["z"])
        #expect(type("a", from: Layouts.us, to: Layouts.fr, held: [0xE3]).shortcuts == ["a"])
        #expect(type("q", from: Layouts.fr, to: Layouts.us, held: [0xE3]).shortcuts == ["q"])
        // The modifiers held are left as they are.
        var t = KeyTranslator()
        _ = t.translate(.keyDown(usage: 0xE3), layout: Layouts.us)
        #expect(t.translate(.keyChar(usage: 0x1C, char: 0x7A, base: 0x7A), layout: Layouts.us) == [.keyDown(usage: 0x1D)])
        #expect(t.translate(.keyUp(usage: 0x1C), layout: Layouts.us) == [.keyUp(usage: 0x1D)])
    }

    @Test func accentsAreTypedWithTheTargetsOwnKeys() {
        // A French ^ then e, on a German target: its own ^ and e.
        #expect(type("ê", from: Layouts.fr, to: Layouts.de).typed == "ê")
        #expect(type("é", from: Layouts.de, to: Layouts.fr).typed == "é")
        // A target with no such key: nothing half-typed is left waiting there.
        let g = type("ê", from: Layouts.fr, to: Layouts.us)
        #expect(g.dead == nil && g.keys.isEmpty)
    }

    @Test func capsLockIsNotAppliedTwice() {
        // The client reports no capital for Caps Lock; Shift is as held.
        var t = KeyTranslator()
        #expect(t.translate(.keyChar(usage: 0x1C, char: 0x7A, base: 0x7A), layout: Layouts.us) == [.keyDown(usage: 0x1D)])
        _ = t.translate(.keyUp(usage: 0x1C), layout: Layouts.us)
        _ = t.translate(.keyDown(usage: 0xE5), layout: Layouts.us)
        // A right Shift stays one.
        #expect(t.translate(.keyChar(usage: 0x1C, char: 0x5A, base: 0x7A), layout: Layouts.us) == [.keyDown(usage: 0x1D)])
    }

    @Test func anAltThatIsTakenAwayDoesNotOpenAMenu() {
        // Option+L is @ on a German Mac; a US target wants Shift+2 with no Alt.
        var t = KeyTranslator()
        _ = t.translate(.keyDown(usage: 0xE2), layout: Layouts.us)
        let sent = t.translate(.keyChar(usage: 0x0F, char: 0x40, base: 0x6C), layout: Layouts.us)
        #expect(sent == [.keyDown(usage: 0xE0), .keyUp(usage: 0xE0), .keyUp(usage: 0xE2), .keyDown(usage: 0xE1), .keyDown(usage: 0x1F)])
        #expect(t.translate(.keyUp(usage: 0x0F), layout: Layouts.us) == [.keyUp(usage: 0x1F), .keyUp(usage: 0xE1)])
        // The target already let go of it.
        #expect(t.translate(.keyUp(usage: 0xE2), layout: Layouts.us).isEmpty)
    }

    @Test func altWithALetterStaysAShortcut() {
        // Option+F gives ƒ on a US Mac; a PC wants Alt+F.
        var t = KeyTranslator()
        _ = t.translate(.keyDown(usage: 0xE2), layout: Layouts.us)
        #expect(t.translate(.keyChar(usage: 0x09, char: 0x192, base: 0x66), layout: Layouts.us) == [.keyDown(usage: 0x09)])
    }

    @Test func keysWithoutACharacterAndTheKeypadGoByPosition() {
        var t = KeyTranslator()
        #expect(t.translate(.keyDown(usage: 0x50), layout: Layouts.fr) == [.keyDown(usage: 0x50)])
        #expect(t.translate(.keyChar(usage: 0x59, char: 0x31, base: 0x31), layout: Layouts.fr) == [.keyDown(usage: 0x59)])
    }

    @Test func aMacSaysWhichCharacterEachKeyStandsFor() async throws {
        try await MainActor.run {
            var german = HostKeyboard(try #require(MacLayout.source(named: "mac:German")))
            func key(_ code: UInt16, shift: Bool = false, option: Bool = false, shortcut: Bool = false) -> InputEvent? {
                german.keyDown(code, shift: shift, option: option, shortcut: shortcut)
            }
            #expect(key(0x10) == .keyChar(usage: 0x1C, char: 0x7A, base: 0x7A))                          // where a US keyboard has Y
            #expect(key(0x25, option: true) == .keyChar(usage: 0x0F, char: 0x40, base: 0x6C))            // Option+L is @
            // An accent, the letter it goes on, and the next letter, which it has nothing to do with.
            #expect(key(0x18) == .keyChar(usage: 0x2E, char: 0xB4, base: 0, dead: true))
            #expect(key(0x0E) == .keyChar(usage: 0x08, char: 0xE9, base: 0x65))
            #expect(key(0x0E) == .keyChar(usage: 0x08, char: 0x65, base: 0x65))
            // A letter that takes no accent.
            _ = key(0x18)
            #expect(key(0x2D) == .keyChar(usage: 0x11, char: 0x6E, base: 0x6E))
            #expect(key(0x7B) == .keyDown(usage: 0x50))                                                   // an arrow
        }
    }

    @Test func macLayoutsAreReadFromTheSystem() async throws {
        try await MainActor.run {
            let german = try KeyboardLayout.load("mac:German")
            #expect(german.chords(for: "z") == [Chord(0x1C)])
            #expect(german.chords(for: "@") == [Chord(0x0F, .leftAlt)])
            #expect(german.chords(for: "ê")?.count == 2)
            #expect(german.usesOption)
            let french = try KeyboardLayout.load("mac:French")
            #expect(french.chords(for: "a") == [Chord(0x14)])
            #expect(throws: LayoutError.self) { try KeyboardLayout.load("mac:Klingon") }
            // From a German Mac to a German PC: @ is Option+L there and AltGr+Q here.
            let text = "Zypern @ {[]}\\|~ äöüß?"
            #expect(type(text, from: german, to: Layouts.de).typed == text)
            #expect(type(text.replacingOccurrences(of: "äöüß", with: ""), from: german, to: Layouts.us).typed == "Zypern @ {[]}\\|~ ?")
            #expect(type("Zypern @ {[]}", from: Layouts.us, to: german).typed == "Zypern @ {[]}")
        }
    }

    @Test func offeredMacLayoutsExist() async {
        let missing = await MainActor.run { MacLayout.common.filter { MacLayout.named($0) == nil } }
        #expect(missing.isEmpty)
    }

    @Test func theHostSaysWhatItsKeysType() async throws {
        await MainActor.run {
            var k = HostKeyboard(MacLayout.current())
            // Whatever this Mac is set to: arrows are positions, and letters come with a character.
            #expect(k.keyDown(0x7B, shift: false, option: false, shortcut: false) == .keyDown(usage: 0x50))
            guard case .keyChar(let usage, let char, let base, let dead)? = k.keyDown(0x00, shift: true, option: false, shortcut: false) else { Issue.record("no character"); return }
            #expect(usage == 0x04 && !dead && char != 0 && base != 0 && char != base)
        }
    }
}

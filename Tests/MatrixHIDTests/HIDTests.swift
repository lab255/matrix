import Testing
import Foundation
import MatrixProtocol
@testable import MatrixHID

@Suite struct LocalInputTests {
    /// A pointer position is relative to the display being shown; macOS wants it in the coordinates
    /// of the whole desktop, where the main display starts at the origin and the others lie around it.
    @Test func pointerPositionsMapToTheDisplaysPlaceOnTheDesktop() {
        let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
        #expect(MacEventInjector.point(x: 0, y: 0, in: main) == CGPoint(x: 0, y: 0))
        #expect(MacEventInjector.point(x: 32767, y: 32767, in: main) == CGPoint(x: 1511, y: 981))
        // A second display to the left of and above the main one has negative coordinates.
        let second = CGRect(x: -2560, y: -458, width: 2560, height: 1440)
        #expect(MacEventInjector.point(x: 0, y: 0, in: second) == CGPoint(x: -2560, y: -458))
        #expect(MacEventInjector.point(x: 32767, y: 32767, in: second) == CGPoint(x: -1, y: 981))
        let middle = MacEventInjector.point(x: 16384, y: 16384, in: second)
        #expect(abs(middle.x - -1280) < 1 && abs(middle.y - 262) < 1)
        // Never past the far edge, whatever a client sends.
        #expect(MacEventInjector.point(x: 65535, y: 65535, in: second) == CGPoint(x: -1, y: 981))
    }

    @Test func aLinkForSeveralDisplaysPointsAtTheOneSelected() {
        var asked = [Int]()
        let link = LocalInputLink(displays: [{ asked.append(0); return 11 }, { asked.append(1); return 22 }])
        #expect(asked == [0])                                // the first display until told otherwise
        link.selectDisplay(1); link.selectDisplay(7); link.selectDisplay(0)
        #expect(asked == [0, 1, 0])                          // asked afresh each time; a display that does not exist is ignored
    }
}

@Suite struct COBSTests {
    @Test func knownVectors() {
        // Examples from the COBS paper / Wikipedia.
        #expect(COBS.encode(Data([0x00])).hex == "0101")
        #expect(COBS.encode(Data([0x00, 0x00])).hex == "010101")
        #expect(COBS.encode(Data([0x11, 0x22, 0x00, 0x33])).hex == "0311220233")
        #expect(COBS.encode(Data([0x11, 0x00, 0x00, 0x00])).hex == "0211010101")
        #expect(COBS.encode(Data()).hex == "01")
    }
    @Test func roundTripsAndNeverEmitsZero() {
        var rng = SystemRandomNumberGenerator()
        for len in [0, 1, 2, 63, 253, 254, 255, 256, 600] {
            for zeroBias in [false, true] {
                let d = Data((0..<len).map { _ in zeroBias && Bool.random(using: &rng) ? 0 : UInt8.random(in: 0...255, using: &rng) })
                let e = COBS.encode(d)
                #expect(!e.contains(0))
                #expect(COBS.decode(e) == d)
            }
        }
        #expect(COBS.decode(COBS.encode(Data(repeating: 7, count: 254))) == Data(repeating: 7, count: 254))
    }
    @Test func rejectsMalformed() {
        #expect(COBS.decode(Data([0x05, 0x11])) == nil)        // length runs past the end
        #expect(COBS.decode(Data([0x02, 0x00])) == nil)        // embedded zero
    }
    @Test func crcCheckValue() { #expect(crc8(Data("123456789".utf8)) == 0xF4) }
}

@Suite struct UARTTests {
    @Test func frameWireFormat() {
        let f = UARTFrame(type: .keyboard, seq: 5, payload: KeyboardState.report(modifiers: 0x02, key: 0x04))
        let w = f.wire()
        #expect(w.last == 0 && !w.dropLast().contains(0))
        #expect(UARTFrame.parse(w.dropLast()) == f)
        #expect(UARTFrame(type: .heartbeat, seq: 0).wire().hex == "0205024100")
    }
    @Test func streamDecoderResynchronises() {
        let a = UARTFrame(type: .heartbeat, seq: 1), b = UARTFrame(type: .ack, seq: 1, payload: Data([8]))
        var corrupt = b.wire(); corrupt[2] ^= 0x40
        var stream = Data([0x33, 0x44])                 // garbage before the first delimiter
        stream.append(0); stream.append(a.wire()); stream.append(corrupt); stream.append(b.wire())
        stream.append(Data(repeating: 0x55, count: 300)); stream.append(0); stream.append(a.wire())
        var d = UARTStreamDecoder()
        var got = [UARTFrame]()
        for byte in stream { got += d.feed(Data([byte])) }     // one byte at a time
        #expect(got == [a, b, a])
        #expect(d.dropped == 3)
    }
}

@Suite struct ReportTests {
    @Test func keyboardStateBuildsBootReports() {
        var k = KeyboardState()
        let r1 = [k.press(0xE1), k.press(0x04), k.press(0x04)]
        #expect(r1 == [true, true, false])
        #expect(k.report.hex == "02040000000000")
        let r2 = [k.press(0x05), k.release(0x04)]
        #expect(r2 == [true, true])
        #expect(k.report.hex == "02050000000000")
        let r3 = [k.release(0xE1), k.release(0xE1)]
        #expect(r3 == [true, false])
        k.releaseAll(); #expect(k.report.hex == "00000000000000")
    }
    @Test func rolloverWhenMoreThanSixKeys() {
        var k = KeyboardState()
        for u in 4...10 { k.press(UInt16(u)) }
        #expect(k.report.hex == "00010101010101")
        k.release(4)
        #expect(k.report.hex == "0005060708090a")
    }
    @Test func ignoresInvalidUsages() {
        var k = KeyboardState()
        let r = [k.press(0), k.press(0x1234), k.release(0x3)]
        #expect(r == [false, false, false])
    }
    @Test func mouseReports() {
        #expect(MouseReport.absolute(buttons: 1, x: 0x1234, y: 40000, wheel: -1).hex == "013412ff7fff00")
        let r = MouseReport.relative(buttons: 0, dx: 300, dy: -5, wheel: 2)
        #expect(r.map(\.hex) == ["007ffb0200", "007f000000", "002e000000"])
        #expect(MouseReport.relative(buttons: 4, dx: 0, dy: 0).map(\.hex) == ["0400000000"])
    }
    @Test func wheelAccumulates() {
        var w = WheelAccumulator()
        let steps = [w.add(dy: 50, dx: 0).wheel, w.add(dy: 80, dx: 0).wheel, w.add(dy: -250, dx: 0).wheel]
        #expect(steps == [0, 1, -2])      // 130 -> 1 detent with 10 left over; then -240 -> -2
    }
}

@Suite struct TypingTests {
    @Test func usBasics() {
        let p = TypingEngine.plan("Hi!\n", layout: Layouts.us)
        #expect(p.chords == [Chord(0x0B, .leftShift), Chord(0x0C), Chord(0x1E, .leftShift), Chord(0x28)])
        #expect(p.typed == 4 && p.unmappable.isEmpty)
        #expect(p.reports.count == 8)
        #expect(p.reports[0].hex == "020b0000000000" && p.reports[1].hex == "00000000000000")
    }
    @Test func everyPrintableASCIICharacterMapsOnEveryLayout() {
        for layout in Layouts.all.values {
            for v in 0x20...0x7E {
                let c = Character(Unicode.Scalar(v)!)
                #expect(layout.chords(for: c) != nil, "\(layout.name) cannot type \(c)")
            }
        }
    }
    @Test func layoutsDoNotMapTwoCharactersToTheSameSingleChord() {
        for layout in Layouts.all.values {
            var seen = [Chord: Character]()
            for (c, chords) in layout.direct where chords.count == 1 {
                if let other = seen[chords[0]] { Issue.record("\(layout.name): \(c) and \(other) share a chord") }
                seen[chords[0]] = c
            }
        }
    }
    @Test func lineEndingsNormalise() {
        #expect(TypingEngine.plan("a\r\nb\rc", layout: Layouts.us).chords.map(\.usage) == [0x04, 0x28, 0x05, 0x28, 0x06])
    }
    @Test func germanSwapsYZAndUsesAltGr() {
        let de = Layouts.de
        #expect(de.chords(for: "z") == [Chord(0x1C)])
        #expect(de.chords(for: "y") == [Chord(0x1D)])
        #expect(de.chords(for: "@") == [Chord(0x14, .altGr)])
        #expect(de.chords(for: "/") == [Chord(0x24, .leftShift)])
        #expect(de.chords(for: "ü") == [Chord(0x2F)])
    }
    @Test func germanDeadKeys() {
        let de = Layouts.de
        #expect(de.chords(for: "é") == [Chord(0x2E), Chord(0x08)])
        #expect(de.chords(for: "À") == [Chord(0x2E, .leftShift), Chord(0x04, .leftShift)])
        #expect(de.chords(for: "ô") == [Chord(0x35), Chord(0x12)])
        #expect(de.chords(for: "^") == [Chord(0x35), Chord(0x2C)])     // dead key then Space
        #expect(de.chords(for: "`") == [Chord(0x2E, .leftShift), Chord(0x2C)])
        #expect(de.chords(for: "ẑ") == nil)                             // the circumflex key does not combine with z
        // Decomposed input (e + combining acute) is normalised first.
        #expect(TypingEngine.plan("e\u{0301}", layout: de).chords == [Chord(0x2E), Chord(0x08)])
    }
    @Test func ukDifferences() {
        let uk = Layouts.uk
        #expect(uk.chords(for: "\"") == [Chord(0x1F, .leftShift)])
        #expect(uk.chords(for: "@") == [Chord(0x34, .leftShift)])
        #expect(uk.chords(for: "#") == [Chord(0x32)])
        #expect(uk.chords(for: "\\") == [Chord(0x64)])
        #expect(uk.chords(for: "£") == [Chord(0x20, .leftShift)])
        #expect(uk.chords(for: "É") == nil)                          // differs between Windows and Linux: not guessed
        #expect(Layouts.ukWindows.chords(for: "É") == [Chord(0x08, [.altGr, .leftShift])])
        #expect(Layouts.ukWindows.chords(for: "#") == uk.chords(for: "#"))
    }
    @Test func reportsUnmappableOnceAndSkipsThem() {
        let p = TypingEngine.plan("a😀b😀é漢", layout: Layouts.us)
        #expect(p.chords.map(\.usage) == [0x04, 0x05])
        #expect(p.typed == 2)
        #expect(p.unmappable == ["😀", "é", "漢"])
    }
    @Test func capsLockIsSwitchedOffAndRestored() {
        let p = TypingEngine.plan("a", layout: Layouts.us, capsLockOn: true)
        #expect(p.chords.map(\.usage) == [0x39, 0x04, 0x39])
        #expect(TypingEngine.plan("😀", layout: Layouts.us, capsLockOn: true).chords.isEmpty)
    }
    @Test func frenchAzerty() {
        let fr = Layouts.fr
        #expect(fr.chords(for: "a") == [Chord(0x14)])                       // A sits on the Q key
        #expect(fr.chords(for: "m") == [Chord(0x33)])
        #expect(fr.chords(for: "1") == [Chord(0x1E, .leftShift)])           // digits need Shift
        #expect(fr.chords(for: "é") == [Chord(0x1F)])                       // direct key beats a dead-key sequence
        #expect(fr.chords(for: ".") == [Chord(0x36, .leftShift)])
        #expect(fr.chords(for: "@") == [Chord(0x27, .altGr)])
        #expect(fr.chords(for: "ê") == [Chord(0x2F), Chord(0x08)])
        #expect(fr.chords(for: "ï") == [Chord(0x2F, .leftShift), Chord(0x0C)])
        #expect(fr.chords(for: "ñ") == [Chord(0x1F, .altGr), Chord(0x11)])
        #expect(fr.chords(for: "~") == [Chord(0x1F, .altGr), Chord(0x2C)])  // dead on Windows: needs Space
        #expect(Layouts.frLinux.chords(for: "~") == [Chord(0x1F, .altGr)])  // direct on Linux
        #expect(Layouts.frLinux.chords(for: "ñ") == nil)
        let p = TypingEngine.plan("Ça va ? Très bien !", layout: fr)
        #expect(p.unmappable == ["Ç"])                                       // no capital C-cedilla on this layout
        #expect(p.typed == 18)
    }
    @Test func layoutFiles() throws {
        let json = Data(#"{"name":"mine","extends":"us","keys":{"é":[{"usage":52},{"usage":8}],"€":[{"usage":34,"mods":["AltGr","shift"]}]}}"#.utf8)
        let l = try KeyboardLayout(json: json)
        #expect(l.name == "mine")
        #expect(l.chords(for: "é") == [Chord(0x34), Chord(0x08)])
        #expect(l.chords(for: "€") == [Chord(0x22, [.altGr, .leftShift])])
        #expect(l.chords(for: "A") == [Chord(0x04, .leftShift)])            // inherited from "us"
        let bare = try KeyboardLayout(json: Data(#"{"name":"bare","keys":{"x":[{"usage":27}]}}"#.utf8))
        #expect(bare.chords(for: "x") == [Chord(27)] && bare.chords(for: "a") == nil && bare.chords(for: "\n") == [Chord(0x28)])
        #expect(throws: LayoutError.self) { try KeyboardLayout(json: Data(#"{"name":"x","keys":{"ab":[{"usage":4}]}}"#.utf8)) }
        #expect(throws: LayoutError.self) { try KeyboardLayout(json: Data(#"{"name":"x","keys":{"a":[{"usage":4,"mods":["hyper"]}]}}"#.utf8)) }
        #expect(throws: LayoutError.self) { try KeyboardLayout(json: Data(#"{"name":"x","extends":"nope","keys":{}}"#.utf8)) }
        #expect(throws: LayoutError.unknown("klingon")) { try KeyboardLayout.load("klingon") }
        #expect(try KeyboardLayout.load("de").name == "de")
    }
}

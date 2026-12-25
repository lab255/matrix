import Testing
import Foundation
import CoreGraphics
import MatrixProtocol
import MatrixCrypto
import MatrixClient
@testable import MatrixRemote

@Suite struct ViewportTests {
    private func fitted() -> Viewport { var v = Viewport(); v.view = CGSize(width: 400, height: 800); v.content = CGSize(width: 1600, height: 800); return v }

    @Test func aPictureIsFittedAndCentred() {
        let v = fitted()
        #expect(v.picture == CGRect(x: 0, y: 300, width: 400, height: 200))
        #expect(v.position(at: CGPoint(x: 200, y: 400)) == CGPoint(x: 0.5, y: 0.5))
        #expect(v.position(at: CGPoint(x: 200, y: 100)) == nil)            // the black above it
        #expect(Viewport().position(at: .zero) == nil)                     // nothing to show yet
    }

    @Test func zoomingKeepsWhatIsUnderTheFingers() throws {
        var v = fitted()
        let at = CGPoint(x: 100, y: 400), before = try #require(v.position(at: at))
        v.zoom(by: 5, around: at)
        let after = try #require(v.position(at: at))
        #expect(abs(after.x - before.x) < 0.001 && abs(after.y - before.y) < 0.001)
        v.zoom(by: 1000, around: at); #expect(v.zoom == 8)
        v.zoom(by: 0.0001, around: at); #expect(v.picture == fitted().picture)
        v.zoom(by: .nan, around: at); #expect(v.zoom == 1)
    }

    @Test func thereIsNeverAGapBesideAZoomedPicture() {
        var v = fitted(); v.zoom(by: 8, around: CGPoint(x: 200, y: 400))
        v.pan(by: CGSize(width: 99999, height: 99999)); #expect(abs(v.picture.minX) < 0.001 && abs(v.picture.minY) < 0.001)
        v.pan(by: CGSize(width: -99999, height: -99999)); #expect(abs(v.picture.maxX - 400) < 0.001 && abs(v.picture.maxY - 800) < 0.001)
        v.view = CGSize(width: 400, height: 400)                            // the keyboard came up
        #expect(v.picture.minY <= 0.001 && v.picture.maxY >= 399.999)
    }

    @Test func theViewFollowsThePointer() {
        var v = fitted(); v.zoom(by: 8, around: CGPoint(x: 200, y: 400))
        v.reveal(CGPoint(x: 0.9, y: 0.5))
        let r = v.picture, x = r.minX + 0.9 * r.width
        #expect(x > 0 && x < 400)
        let was = v; v.reveal(CGPoint(x: 0.9, y: 0.5)); #expect(v == was)   // in view already: stays put
    }
}

@Suite struct PointerTests {
    @Test func positionsStayOnTheScreen() {
        var p = RemotePointer()
        #expect(p.move(to: CGPoint(x: 2, y: -1)) == .mouseAbs(x: 32767, y: 0))
        #expect(p.move(by: CGSize(width: 0, height: 5), picture: .zero) == .mouseAbs(x: 32767, y: 0))
    }
    @Test func aClickKeepsOtherButtonsHeld() {
        var p = RemotePointer()
        #expect(p.hold(RemotePointer.left) == .mouseButtons(mask: 1) && p.hold(RemotePointer.left) == nil)
        #expect(p.click(RemotePointer.right) == [.mouseButtons(mask: 3), .mouseButtons(mask: 1)])
    }
    @Test func scrollingFollowsTheFingersAndLosesNothing() {
        var s = ScrollAccumulator()
        #expect(s.add(CGSize(width: 0, height: 10)) == .wheel(dy: 30, dx: 0))      // fingers down: what is above comes in
        #expect(s.add(CGSize(width: -10, height: 0)) == .wheel(dy: 0, dx: 30))
        #expect(s.add(CGSize(width: 0, height: 0.2)) == nil)
        #expect(s.add(CGSize(width: 0, height: 0.2)) == .wheel(dy: 1, dx: 0))
    }
}

@Suite struct TypingTests {
    @Test func charactersBecomeKeys() throws {
        #expect(Typing.press("a", characters: true) == [.keyChar(usage: 4, char: 97, base: 97), .keyUp(usage: 4)])
        #expect(Typing.press("A", characters: false) == [.keyDown(usage: 0xE1), .keyDown(usage: 4), .keyUp(usage: 4), .keyUp(usage: 0xE1)])
        #expect(Typing.press("c", holding: [.command], characters: true) == [.keyDown(usage: 0xE3), .keyChar(usage: 6, char: 99, base: 99), .keyUp(usage: 6), .keyUp(usage: 0xE3)])
        #expect(Typing.press("\n", characters: true) == [.keyDown(usage: 0x28), .keyUp(usage: 0x28)])
        #expect(Typing.press("é", characters: true) == nil)
        for c in (0x20...0x7E).map({ Character(Unicode.Scalar($0)!) }) { #expect(Typing.press(c, characters: true) != nil, "\(c)") }
        #expect(Typing.keys(for: "über", characters: true) == nil && Typing.keys(for: String(repeating: "a", count: 33), characters: true) == nil)
        #expect(Typing.plain("\u{201C}it\u{2019}s\u{201D}") == "\"it's\"")
    }
    @Test func modifierButtonsHoldForOneKeyOrStay() {
        var m = StickyModifiers()
        m.tap(.command); m.tap(.shift); m.tap(.shift)
        #expect(m.held == [.shift, .command]); m.used(); #expect(m.held == [.shift])
        m.tap(.shift); #expect(m.held.isEmpty)
    }
    @Test func anAttachedKeyboardSaysWhatItsKeysMean() {
        var k = HardwareKeyboard()
        #expect(k.press(0x1C, text: "z", base: "z", characters: true) == [.keyChar(usage: 0x1C, char: 122, base: 122)])
        #expect(k.press(0x1C, text: "z", base: "z", characters: true).isEmpty)                     // a repeat: the target repeats by itself
        #expect(k.press(0x52, text: "UIKeyInputUpArrow", base: "UIKeyInputUpArrow", characters: true) == [.keyDown(usage: 0x52)])
        #expect(k.release(0x99).isEmpty)
    }
    @Test func lettingGoOfCommandLetsGoOfItsKeys() {
        var k = HardwareKeyboard()
        _ = k.press(0xE3, text: "", base: "", characters: true)
        #expect(k.press(0x06, text: "c", base: "c", characters: true) == [.keyChar(usage: 6, char: 99, base: 99)])
        #expect(k.release(0xE3) == [.keyUp(usage: 0xE3), .keyUp(usage: 6)] && k.release(6).isEmpty)
    }
}

@Suite struct AttemptTests {
    private let me = RemoteDevice(name: "Phone", kind: "iphone", identity: .generate())
    private let key = String(repeating: "ab", count: 48)

    @Test func addressesAreRead() {
        func a(_ s: String) -> String? { Attempts.address(s).map { "\($0.host) \($0.port)" } }
        #expect(a("mini.local") == "mini.local 7341" && a("10.0.0.2:99") == "10.0.0.2 99")
        #expect(a("[fd00::1]:80") == "fd00::1 80" && a("fd00::1") == "fd00::1 7341" && a("[fd00::1]") == "fd00::1 7341")
        for bad in ["", "a b", "x:0", "x:99999", ":80", "[zz]:1", "http/x", "a:b:c", "me@host"] { #expect(a(bad) == nil, "\(bad)") }
    }
    @Test func onlyKnownKeysAreTrustedWithoutACode() throws {
        let link = try #require(Attempts.typed(" matrix://10.0.0.2:7341?pk=\(key)&token=t ", as: me).first)
        #expect(link.trustsServerKey && link.pairToken == "t" && link.pinnedServerKey?.hex == key)
        #expect(Attempts.typed("https://10.0.0.2", as: me).isEmpty && Attempts.typed("matrix://10.0.0.2:7341", as: me).isEmpty)
        for o in Attempts.typed("10.0.0.2", as: me) { #expect(!o.trustsServerKey && o.pairRequest && o.pinnedServerKey == nil) }
        let near = NearbyMac(id: key, name: "Mini", host: "mini.local", port: 7, tls: true)
        #expect(Attempts.nearby(near, as: me).allSatisfy { !$0.trustsServerKey && $0.pinnedServerKey?.hex == key })
        let saved = SavedMac(id: key, name: "Mini", hosts: ["a", "b"], port: 7341, tls: false, lastUsed: Date())
        #expect(Attempts.saved(saved, nearby: near, as: me).map(\.host) == ["mini.local", "a", "b"])
        #expect(Attempts.saved(saved, nearby: nil, as: me).allSatisfy { $0.trustsServerKey && $0.pinnedServerKey?.hex == key })
    }
    @MainActor @Test func savedMacsAreKeptPrivately() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("remote-\(UUID().uuidString)"); defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("macs.json"), s = SavedMacs(file: file)
        s.remember(SavedMac(id: "1", name: "A", hosts: ["a"], port: 1, tls: true, lastUsed: Date(timeIntervalSince1970: 1)))
        s.remember(SavedMac(id: "1", name: "A", hosts: ["b"], port: 1, tls: true, lastUsed: Date(timeIntervalSince1970: 2)))
        #expect(SavedMacs(file: file).macs.map(\.hosts) == [["b", "a"]])
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        s.forget("1"); #expect(SavedMacs(file: file).macs.isEmpty)
    }
}

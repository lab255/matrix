import XCTest

/// Drives the app the way a person does, against a real server with a simulated keyboard and
/// pointer (`scripts/ios test` starts it), and checks what reached them.
final class SessionUITests: XCTestCase {
    private let app = XCUIApplication()
    override func setUp() { continueAfterFailure = false; XCUIDevice.shared.orientation = .portrait }

    private func keep(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }
    /// A file the server keeps for us. The simulator can read the Mac's files.
    private func host(_ file: String) throws -> String {
        guard let dir = ProcessInfo.processInfo.environment["MATRIX_HOST"] else { throw XCTSkip("no server to use: run scripts/ios test") }
        return (try? String(contentsOfFile: dir + "/" + file, encoding: .utf8)) ?? ""
    }
    private func wait(_ what: String, _ seconds: Double = 10, _ done: () throws -> Bool) rethrows {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if try done() { return }; usleep(100_000) }
        XCTFail("never: \(what)")
    }

    func testHome() {
        app.launch()
        XCTAssert(app.navigationBars["Matrix"].waitForExistence(timeout: 20))
        let field = app.textFields["address"]; XCTAssert(field.waitForExistence(timeout: 5))
        field.tap(); field.typeText("not an address\n")
        XCTAssert(app.alerts["Cannot connect"].waitForExistence(timeout: 5))
    }

    func testPairAndControl() throws {
        let address = try host("address"), pad = UIDevice.current.userInterfaceIdiom == .pad
        // The pointer's reports: buttons, then where it is, in the order they came.
        struct Mouse: Equatable { var buttons: Int, x: Int, y: Int }
        func mouse() throws -> [Mouse] {
            try host("seen").split(separator: "\n").filter { $0.hasPrefix("mouseAbs ") }.compactMap { l in
                let h = Array(l.dropFirst(9)); func b(_ i: Int) -> Int { Int(String(h[i * 2..<i * 2 + 2]), radix: 16) ?? 0 }
                return h.count < 10 ? nil : Mouse(buttons: b(0), x: b(1) | b(2) << 8, y: b(3) | b(4) << 8)
            }
        }
        func typed() throws -> String { String(try host("seen").prefix { $0 != "\n" }.dropFirst(6)) }

        app.launch()
        let field = app.textFields["address"]; XCTAssert(field.waitForExistence(timeout: 20))
        field.tap(); field.typeText(address + "\n")
        let code = app.textFields["code"]; XCTAssert(code.waitForExistence(timeout: 20))
        try wait("a code") { try host("code").count >= 6 }
        keep("code")
        code.typeText(String(try host("code").filter(\.isNumber)))
        XCTAssert(app.buttons["Take Control"].waitForExistence(timeout: 20))
        XCTAssert(app.staticTexts["Waiting for picture…"].waitForNonExistence(timeout: 20)); keep("watching")

        // The first touch asks for control and does nothing else.
        let screen = app.descendants(matching: .any)["screen"].firstMatch
        screen.tap()
        XCTAssert(app.buttons["Release Control"].waitForExistence(timeout: 10))
        XCTAssertFalse(try mouse().contains { $0.buttons != 0 })

        if pad {
            screen.coordinate(withNormalizedOffset: .init(dx: 0.25, dy: 0.5)).tap()     // points where it touches
            try wait("a click a quarter across") { try mouse().contains { $0.buttons == 1 && abs($0.x - 8192) < 500 && abs($0.y - 16384) < 700 } }
        } else {
            screen.coordinate(withNormalizedOffset: .init(dx: 0.3, dy: 0.5)).press(forDuration: 0.02, thenDragTo: screen.coordinate(withNormalizedOffset: .init(dx: 0.6, dy: 0.5)))
            try wait("the pointer moving right") { try mouse().last.map { $0.x > 18000 && $0.buttons == 0 } ?? false }
            screen.tap()
            try wait("a click where the pointer is") { try mouse().contains { $0.buttons == 1 && $0.x > 18000 } }
        }
        try wait("the button let go") { try mouse().last?.buttons == 0 }
        screen.twoFingerTap(); try wait("a right click") { try mouse().contains { $0.buttons == 2 } }
        let before = try mouse().count
        // To the left: the pointer is on the right by now, and would soon meet the edge.
        screen.coordinate(withNormalizedOffset: .init(dx: 0.7, dy: 0.5)).press(forDuration: 0.8, thenDragTo: screen.coordinate(withNormalizedOffset: .init(dx: 0.3, dy: 0.5)))
        try wait("a drag") { Set(try mouse().dropFirst(before).filter { $0.buttons == 1 }.map(\.x)).count > 2 }
        try wait("the drag ending") { try mouse().last?.buttons == 0 }

        app.buttons["Keyboard"].tap()
        let command = app.buttons["mod-Command"]; XCTAssert(command.waitForExistence(timeout: 10))
        app.typeText("Hello"); try wait("the text") { try typed() == "Hello" }
        command.tap(); XCTAssertEqual(command.value as? String, "For the next key"); keep("keyboard")
        app.typeText("c"); XCTAssertEqual(command.value as? String, "Off")
        try wait("command C") { try host("seen").contains("keyboard 0806") }
        app.buttons["Escape"].tap(); try wait("escape") { try host("seen").contains("keyboard 0029") }
        app.buttons["Keyboard"].tap()

        screen.pinch(withScale: 3, velocity: 2); keep("zoomed")
        app.buttons["More"].tap(); XCTAssert(app.buttons["Whole Screen"].waitForExistence(timeout: 5)); keep("menu")
        app.buttons["Whole Screen"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft; sleep(1)
        app.buttons["Hide Controls"].tap(); XCTAssert(app.buttons["Show Controls"].waitForExistence(timeout: 5)); sleep(1); keep("landscape")
        app.buttons["Show Controls"].tap(); XCUIDevice.shared.orientation = .portrait

        // Away and back: control is given up, and the picture returns without a code.
        XCUIDevice.shared.press(.home); sleep(2); app.activate()
        XCTAssert(app.buttons["Take Control"].waitForExistence(timeout: 20))
        XCTAssert(app.staticTexts["Waiting for picture…"].waitForNonExistence(timeout: 20))
        app.buttons["Disconnect"].tap()
        XCTAssert(app.staticTexts["Your Macs"].waitForExistence(timeout: 10)); keep("home")
    }
}

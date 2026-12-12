import Testing
import Foundation
import ImageIO
import MatrixProtocol
import MatrixHID
import MatrixServerCore
import MatrixMedia
@testable import MatrixAgent

private func json(_ s: String?) -> [String: Any] {
    guard let s, let d = s.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
    return o
}
private func request(_ id: Int, _ method: String, _ params: [String: Any] = [:]) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params]), as: UTF8.self)
}

@Suite struct MCPProtocolTests {
    let server = MCPServer(name: "t", version: "0", instructions: "hi", tools: [
        MCPTool(name: "echo", title: "Echo", description: "echo", properties: ["x": ["type": "string"]], required: ["x"]) { a in .text(a.string("x") ?? "") },
        MCPTool(name: "fail", title: "Fail", description: "fails") { _ in throw ToolError("it went wrong") },
    ])

    @Test func negotiatesTheVersion() {
        let r = json(server.handle(line: request(1, "initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "c", "version": "1"]])))
        let result = r["result"] as? [String: Any]
        #expect(r["id"] as? Int == 1)
        #expect(result?["protocolVersion"] as? String == "2025-06-18")
        #expect(result?["instructions"] as? String == "hi")
        #expect((result?["capabilities"] as? [String: Any])?["tools"] != nil)
        let other = json(server.handle(line: request(2, "initialize", ["protocolVersion": "1999-01-01"])))
        #expect((other["result"] as? [String: Any])?["protocolVersion"] as? String == MCPServer.protocolVersions[0])
    }
    @Test func notificationsGetNoReply() {
        #expect(server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
    }
    @Test func listsAndCallsTools() {
        let list = json(server.handle(line: request(3, "tools/list")))
        let tools = (list["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        #expect(tools?.map { $0["name"] as? String } == ["echo", "fail"])
        #expect(((tools?[0]["inputSchema"] as? [String: Any])?["required"] as? [String]) == ["x"])
        let call = json(server.handle(line: request(4, "tools/call", ["name": "echo", "arguments": ["x": "hello"]])))
        let content = ((call["result"] as? [String: Any])?["content"] as? [[String: Any]])
        #expect(content?.first?["text"] as? String == "hello")
        #expect((call["result"] as? [String: Any])?["isError"] as? Bool == false)
    }
    @Test func aToolThatFailsSaysSoInItsResult() {
        let r = json(server.handle(line: request(5, "tools/call", ["name": "fail"])))
        let result = r["result"] as? [String: Any]
        #expect(result?["isError"] as? Bool == true)
        #expect(((result?["content"] as? [[String: Any]])?.first?["text"] as? String) == "it went wrong")
    }
    @Test func protocolErrors() {
        #expect((json(server.handle(line: "not json"))["error"] as? [String: Any])?["code"] as? Int == -32700)
        #expect((json(server.handle(line: request(6, "nope")))["error"] as? [String: Any])?["code"] as? Int == -32601)
        #expect((json(server.handle(line: request(7, "tools/call", ["name": "missing"])))["error"] as? [String: Any])?["code"] as? Int == -32602)
        #expect(json(server.handle(line: request(8, "ping")))["result"] != nil)
    }
}

@Suite struct KeyChordTests {
    @Test func modifiersComeFirst() throws {
        #expect(try KeyChord.parse("c+ctrl") == [0xE0, 0x06])
        #expect(try KeyChord.parse("Cmd+Shift+T") == [0xE3, 0xE1, 0x17])
        #expect(try KeyChord.parse("ctrl+alt+delete") == [0xE0, 0xE2, 0x4C])
    }
    @Test func namedKeys() throws {
        #expect(try KeyChord.parse("Return") == [0x28])
        #expect(try KeyChord.parse("F5") == [0x3E])
        #expect(try KeyChord.parse("f13") == [0x68])
        #expect(try KeyChord.parse("0") == [0x27])
        #expect(try KeyChord.parse("ctrl++") == [0xE0, 0xE1, 0x2E])
    }
    @Test func sequences() throws {
        #expect(try KeyChord.sequence("ctrl+a backspace") == [[0xE0, 0x04], [0x2A]])
    }
    @Test func unknownKeysAreRefusedWithAHint() {
        #expect(throws: ToolError.self) { try KeyChord.parse("ctrl+banana") }
        #expect(throws: ToolError.self) { try KeyChord.parse("") }
    }
}

@Suite struct ScreenshotSizeTests {
    @Test func matchesHowClaudeResizes() {
        // Figures from Anthropic's vision documentation.
        #expect(ScreenshotSize.fit(width: 1920, height: 1080) == (1456, 819))
        #expect(ScreenshotSize.fit(width: 1075, height: 1520) == (924, 1307))
        #expect(ScreenshotSize.fit(width: 1024, height: 768) == (1024, 768))
    }
    @Test func highResolutionAllowsMore() {
        let s = ScreenshotSize.fit(width: 3840, height: 2160, maxEdge: ScreenshotSize.highEdge, maxTokens: ScreenshotSize.highTokens)
        #expect(s.width <= 2576 && s.width > 1568)
        #expect(((s.width + 27) / 28) * ((s.height + 27) / 28) <= 4784)
    }
    @Test func pointerCoversTheWholeScreen() {
        let size = (width: 1456, height: 819)
        let tl = ScreenshotSize.pointer(x: 0, y: 0, in: size), br = ScreenshotSize.pointer(x: 1455, y: 818, in: size)
        #expect(tl.x < 20 && tl.y < 30)
        #expect(br.x > 32740 && br.y > 32740)
        let mid = ScreenshotSize.pointer(x: 727.5, y: 409, in: size)
        #expect(abs(Int(mid.x) - 16384) < 30)
        // Outside the picture is the edge, not a wrap-around.
        #expect(ScreenshotSize.pointer(x: -50, y: 99999, in: size).y == br.y)
    }
}

/// The tools against a real server: a test pattern, and a simulated HID bridge that records what it is sent.
@Suite(.serialized) struct AgentEndToEndTests {
    final class Rig {
        let server: MatrixServer, port: UInt16, dirs: [URL]
        let agent: MatrixAgent, mcp: MCPServer
        var nextId = 100
        init() throws {
            let sdir = FileManager.default.temporaryDirectory.appendingPathComponent("matrix-agent-srv-\(UUID().uuidString)")
            let adir = FileManager.default.temporaryDirectory.appendingPathComponent("matrix-agent-\(UUID().uuidString)")
            dirs = [sdir, adir]
            let t = TargetConfig(id: "t1", name: "Test box", source: SourceConfig(kind: "test", width: 1280, height: 720, fps: 30), serial: "sim")
            server = MatrixServer(config: ServerConfig(port: 0, bitrate: 3_000_000, typingInterval: 0.001, targets: [t]), store: try ServerStore(directory: sdir),
                                  sourceFactory: { t in TestPatternSource(width: t.source.width ?? 1280, height: t.source.height ?? 720, fps: 30, variants: 1) },
                                  hidFactory: { _ in SimulatedBridge() })
            port = try server.start()
            agent = MatrixAgent(store: try AgentStore(directory: adir), clientName: "test agent")
            agent.videoIdle = 1.5
            mcp = agent.makeServer(version: "test")
        }
        var link: String { "matrix://127.0.0.1:\(port)?pk=\(server.store.identity.keyID.hex)&token=\(server.createPairingToken())" }
        func call(_ tool: String, _ args: [String: Any] = [:]) -> (text: String, images: [Data], isError: Bool) {
            nextId += 1
            let r = json(mcp.handle(line: request(nextId, "tools/call", ["name": tool, "arguments": args])))["result"] as? [String: Any] ?? [:]
            let content = r["content"] as? [[String: Any]] ?? []
            return (content.compactMap { $0["text"] as? String }.joined(separator: "\n"),
                    content.compactMap { ($0["data"] as? String).flatMap { Data(base64Encoded: $0) } }, r["isError"] as? Bool ?? true)
        }
        func delivered() -> [SimulatedBridge.Report] { server.simulatedBridge(target: "t1")?.delivered ?? [] }
        deinit { agent.shutdown(); server.stop(); dirs.forEach { try? FileManager.default.removeItem(at: $0) } }
    }

    private func size(_ image: Data) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithData(image as CFData, nil), let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        return (p[kCGImagePropertyPixelWidth] as? Int ?? 0, p[kCGImagePropertyPixelHeight] as? Int ?? 0)
    }

    @Test func nothingWorksBeforePairing() throws {
        let rig = try Rig()
        let r = rig.call("screenshot")
        #expect(r.isError)
        #expect(r.text.contains("pair"))
    }

    @Test func pairsSeesAndDrives() throws {
        let rig = try Rig()
        let paired = rig.call("pair_machine", ["link": rig.link])
        #expect(!paired.isError, "\(paired.text)")
        #expect(paired.text.contains("target t1"))
        #expect(rig.agent.store.machines.count == 1)

        // A screenshot at the size Claude reads it at, with the coordinate space said.
        let shot = rig.call("screenshot", ["format": "png"])
        #expect(!shot.isError, "\(shot.text)")
        #expect(shot.images.count == 1)
        if let img = shot.images.first { #expect(size(img).map { $0 == (1280, 720) } == true) }      // already small enough
        #expect(shot.text.contains("1280×720"))
        let full = rig.call("screenshot", ["resolution": "standard", "format": "jpeg"])
        #expect(full.images.first.map { $0.starts(with: [0xFF, 0xD8]) } == true)

        // A click lands where it was asked, in the screenshot's pixels.
        let before = rig.delivered().count
        let click = rig.call("click", ["x": 640, "y": 360])
        #expect(!click.isError, "\(click.text)")
        let deadline = Date() + 3
        var reports: [SimulatedBridge.Report] = []
        while Date() < deadline {
            reports = Array(rig.delivered().dropFirst(before)).filter { $0.type == .mouseAbs }
            if reports.contains(where: { $0.payload[0] == 1 }) && reports.last?.payload[0] == 0 { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        #expect(reports.contains { $0.payload[0] == 1 })                // button down
        #expect(reports.last?.payload[0] == 0)                          // and up
        if let r = reports.first {
            let x = Int(r.payload[1]) | Int(r.payload[2]) << 8, y = Int(r.payload[3]) | Int(r.payload[4]) << 8
            #expect(abs(x - 16384) < 40 && abs(y - 16384) < 60, "\(x),\(y)")
        }

        // Typing goes through the server's layout tables.
        let typed = rig.call("type_text", ["text": "hi!"])
        #expect(!typed.isError, "\(typed.text)")
        #expect(typed.text.contains("Typed 3 characters"))

        let keys = rig.call("press_keys", ["keys": "ctrl+c enter"])
        #expect(!keys.isError, "\(keys.text)")
        #expect(rig.call("press_keys", ["keys": "ctrl+banana"]).isError)

        // An action can bring back the picture after it.
        let withShot = rig.call("move_pointer", ["x": 10, "y": 10, "screenshot": true])
        #expect(withShot.images.count == 1)
    }

    @Test func videoIsGivenUpWhenNotUsed() throws {
        let rig = try Rig()
        #expect(!rig.call("pair_machine", ["link": rig.link]).isError)
        #expect(!rig.call("screenshot").isError)
        let watching = { rig.server.status().viewers.contains { !$0.viewing.isEmpty } }
        #expect(watching())
        let deadline = Date() + 5
        while Date() < deadline && watching() { Thread.sleep(forTimeInterval: 0.1) }
        #expect(!watching(), "the agent still subscribes after it stopped looking")
        // And comes back when wanted.
        #expect(rig.call("screenshot").images.count == 1)
    }

    @Test func doesNotTakeControlFromSomeoneElse() throws {
        let rig = try Rig()
        #expect(!rig.call("pair_machine", ["link": rig.link]).isError)
        // A person takes control in another client.
        let person = MatrixClientForTests.connect(port: rig.port, key: rig.server.store.identity.keyID, token: rig.server.createPairingToken())
        defer { person.close() }
        Thread.sleep(forTimeInterval: 0.5)
        person.send(.controlRequest(ControlRequest(tid: 1, force: true)))
        Thread.sleep(forTimeInterval: 0.5)
        let refused = rig.call("press_keys", ["keys": "a"])
        #expect(refused.isError)
        #expect(refused.text.contains("take_control"))
        let taken = rig.call("press_keys", ["keys": "a", "take_control": true])
        #expect(!taken.isError, "\(taken.text)")
    }

    @Test func pairingLinksThatAreWrongAreRefused() throws {
        let rig = try Rig()
        #expect(rig.call("pair_machine", ["link": "https://example.com"]).isError)
        let bad = rig.call("pair_machine", ["link": "matrix://127.0.0.1:\(rig.port)?pk=\(rig.server.store.identity.keyID.hex)&token=nottoken"])
        #expect(bad.isError)
        #expect(rig.agent.store.machines.isEmpty)
    }
}

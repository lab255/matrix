import Testing
import Foundation
import MatrixProtocol
import MatrixHID
import MatrixMedia
@testable import MatrixServerCore
@testable import MatrixAgent

/// The screen of an imaginary target: one app has the keyboard, and one is on the right half.
private final class FakeScreen: AppDetector, @unchecked Sendable {
    private let lock = NSLock()
    private var _front = ScreenApp(id: "com.example.notes", name: "Notes"), _right = ScreenApp(id: "com.apple.Terminal", name: "Terminal")
    var front: ScreenApp { get { lock.lock(); defer { lock.unlock() }; return _front } set { lock.lock(); _front = newValue; lock.unlock() } }
    func focused() -> ScreenApp? { front }
    func under(_ p: (x: UInt16, y: UInt16, display: Int)?) -> ScreenApp? { (p?.x ?? 0) > 16384 ? _right : front }
}

/// The person at the server, answering as told.
private final class Person: @unchecked Sendable {
    private let lock = NSLock()
    private var _asked = [AppApprovalRequest](), pending: ((AppApprovalAnswer) -> Void)?
    private var _closed = 0
    var answer: AppApprovalAnswer?
    var asked: [AppApprovalRequest] { lock.lock(); defer { lock.unlock() }; return _asked }
    var closed: Int { lock.lock(); defer { lock.unlock() }; return _closed }
    func ask(_ r: AppApprovalRequest, _ answered: @escaping (AppApprovalAnswer) -> Void) -> (() -> Void) {
        lock.lock(); _asked.append(r); pending = answered; lock.unlock()
        if let answer { answered(answer) }
        return { self.lock.lock(); self._closed += 1; self.lock.unlock() }
    }
    func reply(_ a: AppApprovalAnswer) { lock.lock(); let p = pending; lock.unlock(); p?(a) }
}

@Suite(.serialized) struct AppRulesAgentTests {
    private final class Rig {
        let server: MatrixServer, agent: MatrixAgent, mcp: MCPServer, screen = FakeScreen(), person = Person(), dirs: [URL]
        init(policy: AppPolicy, layout: String? = nil) throws {
            let sdir = FileManager.default.temporaryDirectory.appendingPathComponent("matrix-rules-srv-\(UUID().uuidString)")
            let adir = FileManager.default.temporaryDirectory.appendingPathComponent("matrix-rules-\(UUID().uuidString)")
            dirs = [sdir, adir]
            let t = TargetConfig(id: "t1", name: "Test box", source: SourceConfig(kind: "test", width: 1280, height: 720, fps: 30), serial: "sim", layout: layout)
            let store = try ServerStore(directory: sdir)
            try policy.save(in: sdir)
            server = MatrixServer(config: ServerConfig(port: 0, bitrate: 3_000_000, typingInterval: 0.02, targets: [t]), store: store,
                                  sourceFactory: { _ in TestPatternSource(width: 1280, height: 720, fps: 30, variants: 1) }, hidFactory: { _ in SimulatedBridge() })
            let screen = screen, person = person
            server.appDetector = { _ in screen }
            server.approveApp = { person.ask($0, $1) }
            let port = try server.start()
            agent = MatrixAgent(store: try AgentStore(directory: adir), clientName: "test agent")
            mcp = agent.makeServer(version: "test")
            let link = "matrix://127.0.0.1:\(port)?pk=\(server.store.identity.keyID.hex)&token=\(server.createPairingToken())"
            let paired = call("pair_machine", ["link": link])
            #expect(!paired.isError, "\(paired.text)")
            try agent.machine(nil).approvalWait = 1
        }
        func call(_ tool: String, _ args: [String: Any] = [:]) -> (text: String, isError: Bool) {
            let line = String(decoding: try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": args]]), as: UTF8.self)
            let o = mcp.handle(line: line).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            let r = o?["result"] as? [String: Any] ?? [:]
            return ((r["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n"), r["isError"] as? Bool ?? true)
        }
        var reports: [SimulatedBridge.Report] { server.simulatedBridge(target: "t1")!.deliveredSnapshot() }
        var keysPressed: Int { reports.filter { $0.type == .keyboard && $0.payload[1] != 0 }.count }
        var clicks: Int { reports.filter { $0.type == .mouseAbs && $0.payload[0] != 0 }.count }
        deinit { agent.shutdown(); server.stop(); dirs.forEach { try? FileManager.default.removeItem(at: $0) } }
    }

    @Test func ablockedAppGetsNothing() throws {
        let rig = try Rig(policy: AppPolicy(rules: [.init(app: "Notes", agents: .block)]))
        for (tool, args) in [("press_keys", ["keys": "a"]), ("type_text", ["text": "hello"]), ("click", ["x": 100, "y": 100]), ("scroll", ["x": 100, "y": 100, "direction": "down"])] as [(String, [String: Any])] {
            let r = rig.call(tool, args)
            #expect(r.isError && r.text.contains("Notes"), "\(tool): \(r.text)")
        }
        #expect(rig.keysPressed == 0 && rig.clicks == 0)
        #expect(rig.person.asked.isEmpty)
        // Looking is not restricted, and what is there is said.
        #expect(!rig.call("screenshot").isError)
        Thread.sleep(forTimeInterval: 0.8)
        #expect(rig.call("list_machines").text.contains("showing Notes (this agent may not use it)"))
        // The other window on the same screen is another app.
        #expect(!rig.call("click", ["x": 1000, "y": 100]).isError)
        #expect(rig.clicks > 0)
    }

    @Test func theServerEnforcesTheRulesWhateverTheClientAsks() throws {
        let rig = try Rig(policy: AppPolicy(rules: [.init(app: "com.example.*", agents: .block)]))
        let m = try rig.agent.machine(nil), t = try m.target(nil)
        try m.ensureControl(t, take: false)
        let mark = m.mark
        // Straight to the keyboard and pointer, without asking first.
        m.send([.keyDown(usage: 0x04), .keyUp(usage: 0x04), .mouseAbs(x: 100, y: 100), .mouseButtons(mask: 1), .mouseButtons(mask: 0), .wheel(dy: 120, dx: 0),
                .keyChar(usage: 0x05, char: 0x62, base: 0x62), .keyUp(usage: 0x05), .consumer(usage: 0xE9, down: true)], to: t)
        #expect(throws: ToolError.self) { try m.confirm(t, since: mark) }
        #expect(throws: ToolError.self) { try m.type("hello", on: t) }
        #expect(rig.keysPressed == 0 && rig.clicks == 0)
        #expect(!rig.reports.contains { $0.type == .consumer })
    }

    @Test func approvalIsAskedForOnceAndRemembered() throws {
        let rig = try Rig(policy: AppPolicy(rules: [.init(app: "com.example.*", agents: .ask)]))
        // Nobody answers: nothing happens, and the agent is told to come back.
        let waiting = rig.call("press_keys", ["keys": "a"])
        #expect(waiting.isError && waiting.text.contains("approval"), "\(waiting.text)")
        #expect(rig.keysPressed == 0)
        #expect(rig.person.asked == [AppApprovalRequest(client: "test agent", app: ScreenApp(id: "com.example.notes", name: "Notes"), target: "Test box", minutes: 30)])
        // While the question is up, an agent may not click anywhere: it could press Allow itself.
        #expect(rig.call("click", ["x": 1000, "y": 100]).isError)
        #expect(rig.clicks == 0)
        rig.person.reply(.allow)
        Thread.sleep(forTimeInterval: 0.2)
        let after = rig.call("press_keys", ["keys": "a"])
        #expect(!after.isError, "\(after.text)")
        #expect(rig.keysPressed == 1)
        #expect(rig.person.asked.count == 1 && rig.person.closed == 1)
        // A yes for one app is not one for another.
        rig.screen.front = ScreenApp(id: "com.example.notes2", name: "Other")
        rig.person.answer = .deny
        #expect(rig.call("press_keys", ["keys": "a"]).isError)
        #expect(rig.server.status().appEvents?.map(\.outcome) == ["blocked", "denied", "asked", "approved", "asked"].suffix(rig.server.status().appEvents!.count))
    }

    @Test func aNoIsFinalForAWhile() throws {
        let rig = try Rig(policy: AppPolicy(agents: .ask))
        rig.person.answer = .deny
        let r = rig.call("type_text", ["text": "hello"])
        #expect(r.isError && r.text.contains("did not approve"), "\(r.text)")
        #expect(rig.call("type_text", ["text": "hello"]).isError)
        #expect(rig.person.asked.count == 1)                 // not asked again at once
        #expect(rig.keysPressed == 0)
    }

    @Test func alwaysWritesARule() throws {
        let rig = try Rig(policy: AppPolicy(agents: .ask))
        rig.person.answer = .always
        #expect(!rig.call("press_keys", ["keys": "a"]).isError)
        let saved = AppPolicy.load(from: rig.dirs[0]).policy
        #expect(saved.rules == [.init(app: "com.example.notes", name: "Notes", agents: .allow)])
        #expect(saved.agents == .ask)
    }

    @Test func rulesChangedWhileRunningHoldAtOnce() throws {
        let rig = try Rig(policy: AppPolicy())
        #expect(!rig.call("press_keys", ["keys": "a"]).isError)
        try AppPolicy(rules: [.init(app: "Notes", agents: .block)]).save(in: rig.dirs[0])
        rig.server.reloadClients()
        #expect(rig.call("press_keys", ["keys": "a"]).isError)
        // A file that makes no sense must not open everything up.
        try Data("{".utf8).write(to: AppPolicy.url(in: rig.dirs[0]))
        rig.server.reloadClients()
        rig.person.answer = .deny
        #expect(rig.call("press_keys", ["keys": "a"]).isError)
        #expect(rig.server.status().appRulesProblem != nil)
    }

    @Test func typingStopsWhenABlockedAppComesToTheFront() throws {
        let rig = try Rig(policy: AppPolicy(rules: [.init(app: "Terminal", agents: .block)]))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { rig.screen.front = ScreenApp(id: "com.apple.Terminal", name: "Terminal") }
        let r = rig.call("type_text", ["text": String(repeating: "x", count: 200)])
        #expect(r.isError && r.text.contains("Terminal"), "\(r.text)")
        #expect(rig.keysPressed > 0 && rig.keysPressed < 190)
    }

    @Test func anAgentIsRememberedAsOne() throws {
        let rig = try Rig(policy: AppPolicy())
        #expect(rig.server.store.allClients.map(\.kind) == ["agent"])
        // Pairing the same key again under another kind does not change it.
        let key = try #require(Data(hex: rig.server.store.allClients[0].key))
        try rig.server.store.pair(key: key, name: "test agent", tenant: ServerConfig.defaultTenant, kind: "native")
        #expect(rig.server.store.allClients.map(\.kind) == ["agent"])
    }

    @Test func shortcutsAreFoundOnTheTargetsLayout() throws {
        let rig = try Rig(policy: AppPolicy(), layout: "fr")
        #expect(!rig.call("press_keys", ["keys": "ctrl+a"]).isError)
        // A is where a US keyboard has Q.
        #expect(rig.reports.contains { $0.type == .keyboard && $0.payload[0] == 0x01 && $0.payload[1] == 0x14 })
    }
}

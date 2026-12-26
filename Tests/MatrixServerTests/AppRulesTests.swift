import Testing
import Foundation
import MatrixProtocol
import MatrixHID
@testable import MatrixServerCore

@Suite struct AppPolicyTests {
    let terminal = ScreenApp(id: "com.apple.Terminal", name: "Terminal")

    @Test func rulesMatchByIdentifierNameOrPrefix() {
        #expect(AppPolicy.Rule(app: "com.apple.terminal").matches(terminal))
        #expect(AppPolicy.Rule(app: "terminal").matches(terminal))
        #expect(AppPolicy.Rule(app: "com.apple.*").matches(terminal))
        #expect(!AppPolicy.Rule(app: "com.apple").matches(terminal))
        #expect(!AppPolicy.Rule(app: "com.apple.*").matches(ScreenApp(id: nil, name: "com.apple.fake")))
    }

    @Test func theStrictestRuleHolds() {
        var p = AppPolicy(agents: .ask, rules: [.init(app: "Terminal", agents: .allow), .init(app: "com.apple.*", agents: .block)])
        #expect(p.decision(for: terminal, .agents) == .block)
        p.rules.removeLast()
        #expect(p.decision(for: terminal, .agents) == .allow)          // a rule beats the general answer
        #expect(p.decision(for: ScreenApp(id: "x", name: "X"), .agents) == .ask)
        #expect(p.decision(for: terminal, .people) == .allow)          // it says nothing about people
        p.unknownAgents = .block
        #expect(p.decision(for: nil, .agents) == .block && p.decision(for: nil, .people) == .allow)
    }

    @Test func agentsNeverUseMatrixItselfOrItsQuestions() {
        let open = AppPolicy(rules: [.init(app: "dev.matrix", agents: .allow), .init(app: "online.able.*", agents: .allow)])
        for id in ["dev.matrix", "online.able.matrix.mac", "Online.Able.Matrix", "com.apple.UserNotificationCenter"] {
            #expect(open.decision(for: ScreenApp(id: id, name: "x"), .agents) == .block)
            #expect(open.decision(for: ScreenApp(id: id, name: "x"), .people) == .allow)
        }
    }

    @Test func theStandardRulesAreForAgentsOnly() {
        #expect(!AppPolicy.standard.restricts(.people) && AppPolicy.standard.restricts(.agents))
        #expect(AppPolicy.standard.decision(for: terminal, .agents) == .ask)
        #expect(AppPolicy.standard.decision(for: ScreenApp(id: "com.1password.1password", name: "1Password"), .agents) == .block)
        #expect(AppPolicy.standard.decision(for: ScreenApp(id: "com.apple.Safari", name: "Safari"), .agents) == .allow)
    }

    @Test func theFileIsReadLenientlyButNeverLoosely() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("matrix-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(AppPolicy.load(from: dir).policy == .standard)
        try Data(#"{"rules":[{"app":"Mail","people":"ask"}]}"#.utf8).write(to: AppPolicy.url(in: dir))
        let p = AppPolicy.load(from: dir)
        #expect(p.problem == nil && p.policy.rules == [.init(app: "Mail", people: .ask)] && p.policy.approvalMinutes == 30)
        for bad in [#"{"agents":"alow"}"#, #"{"approvalMinutes":0}"#, "[]", ""] {
            try Data(bad.utf8).write(to: AppPolicy.url(in: dir))
            let r = AppPolicy.load(from: dir)
            #expect(r.problem != nil && r.policy == .unreadable, "\(bad)")
        }
        try AppPolicy.standard.save(in: dir)
        #expect(AppPolicy.load(from: dir).policy == .standard)
    }
}

@Suite(.serialized) struct LayoutTests {
    private func target(_ layout: String?, serial: String = "sim") -> TargetConfig {
        TargetConfig(id: "a", name: "A", source: SourceConfig(kind: "test", width: 320, height: 180, fps: 30), serial: serial, layout: layout)
    }
    /// The first key of each report with one, with its modifiers.
    private func keys(_ h: Harness) -> [[UInt8]] {
        (h.server.simulatedBridge(target: "a")?.deliveredSnapshot() ?? []).filter { $0.type == .keyboard && $0.payload[1] != 0 }.map { [$0.payload[0], $0.payload[1]] }
    }

    @Test func aLayoutNobodyGaveIsOnlyAssumed() throws {
        let json = #"{"id":"a","source":{"kind":"test"}}"#
        let t = try JSONDecoder().decode(TargetConfig.self, from: Data(json.utf8))
        #expect(t.layout == "us" && !t.layoutKnown)
        #expect(try JSONDecoder().decode(TargetConfig.self, from: JSONEncoder().encode(t)) == t)
    }

    @Test func charactersReachTheRightKeyOnceTheLayoutIsKnown() async throws {
        let h = try Harness(targets: [target(nil)])
        defer { h.tearDown() }
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        let w = try #require(seen.first(welcome))
        #expect(w.supports(InputEvent.keyCharFeature) && w.supports(LayoutChoice.feature))
        #expect(w.targets[0].layoutSource == "assumed")
        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        let z = InputEvent.keyChar(usage: 0x1D, char: 0x7A, base: 0x7A)      // Z on a US keyboard
        c.send(z, tid: 1); c.send(.keyUp(usage: 0x1D), tid: 1)
        #expect(await waitUntil { keys(h) == [[0, 0x1D]] })                 // not known: by position
        c.send(.layoutSet(LayoutChoice(tid: 1, layout: "de")))
        #expect(await waitUntil { seen.last(targetInfo)?.layout == "de" && seen.last(targetInfo)?.layoutSource == "chosen" })
        c.send(z, tid: 1); c.send(.keyUp(usage: 0x1D), tid: 1)
        #expect(await waitUntil { keys(h) == [[0, 0x1D], [0, 0x1C]] })      // where a German keyboard has Z
        #expect(h.server.store.chosenLayouts() == ["a": "de"])
        // Only the layouts on offer: nothing that names a file.
        c.send(.layoutSet(LayoutChoice(tid: 1, layout: "/etc/passwd.json")))
        #expect(await waitUntil { errorCodes(seen) == ["layout"] })
        c.send(.layoutSet(LayoutChoice(tid: 1, layout: nil)))
        #expect(await waitUntil { seen.last(targetInfo)?.layoutSource == "assumed" })
    }

    @Test func theServersOwnMacSaysWhatItsLayoutIs() async throws {
        let changed = Box<((KeyboardLayout) -> Void)?>(nil)
        // What the installer writes is "us", whatever the Mac is set to.
        let h = try Harness(targets: [target("us", serial: "local")], prepare: { $0.watchLayout = { changed.value = $0; $0(Layouts.fr) } })
        defer { h.tearDown() }
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome)?.targets[0].layoutSource == "detected" })
        #expect(seen.first(welcome)?.targets[0].layout == "fr")
        changed.value?(Layouts.de)
        #expect(await waitUntil { seen.last(targetInfo)?.layout == "de" })
        c.send(.layoutSet(LayoutChoice(tid: 1, layout: "us")))
        #expect(await waitUntil { errorCodes(seen) == ["layout"] })
    }
}

final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

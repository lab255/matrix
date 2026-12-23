import Foundation
import Network
import CoreVideo
import MatrixProtocol
import MatrixCrypto
import MatrixTransport
import MatrixClient

/// The MCP tools: pair with Matrix servers, then look at their targets' screens and use their
/// keyboards and pointers. Connections are made when first needed and kept; video only flows while
/// it is being used (see `RemoteMachine`).
public final class MatrixAgent {
    public let store: AgentStore
    /// What servers see this agent as (their logs and Sharing window), with the kind "agent".
    public let clientName: String
    public static let defaultPort: UInt16 = 7341
    /// Replaceable for tests: how long discovery listens for servers on the network.
    public var browseSeconds = 2.0
    /// Seconds without use after which a machine's video stream, and its keyboard and pointer, are let go.
    public var videoIdle: TimeInterval = 20
    public var controlIdle: TimeInterval = 120

    private func make(_ o: MatrixClient.Options) -> RemoteMachine {
        let m = RemoteMachine(options: o)
        m.videoIdle = videoIdle; m.controlIdle = controlIdle
        return m
    }

    private var connections = [String: RemoteMachine]()           // by server key (hex)
    private var pairing: (machine: RemoteMachine, host: String, port: UInt16, tls: Bool, path: String)?

    public init(store: AgentStore, clientName: String) {
        self.store = store; self.clientName = clientName
    }

    public func shutdown() {
        connections.values.forEach { $0.close() }; connections.removeAll()
        pairing?.machine.close(); pairing = nil
    }

    // MARK: machines

    /// A paired machine by name, key prefix or address; the only one when nil.
    func record(_ which: String?) throws -> MachineRecord {
        let all = store.machines
        guard !all.isEmpty else { throw ToolError("no machines are paired yet: use discover_machines and pair_machine first") }
        guard let w = which?.trimmingCharacters(in: .whitespaces), !w.isEmpty else {
            if all.count == 1 { return all[0] }
            throw ToolError("several machines are paired; say which: \(all.map(\.name).joined(separator: ", "))")
        }
        let matches = all.filter { $0.name.caseInsensitiveCompare(w) == .orderedSame }
            + all.filter { $0.serverKey.hasPrefix(w.lowercased()) && w.count >= 6 }
            + all.filter { $0.host.caseInsensitiveCompare(w) == .orderedSame }
        guard let first = matches.first else { throw ToolError("no paired machine called \"\(w)\"; paired: \(all.map(\.name).joined(separator: ", "))") }
        if Set(matches.map(\.serverKey)).count > 1 { throw ToolError("\"\(w)\" names more than one machine; use its key: \(matches.map { "\($0.name) \($0.serverKey.prefix(12))" })") }
        return first
    }

    /// The connection to a paired machine, made (or made again) if need be.
    func machine(_ which: String?) throws -> RemoteMachine {
        let r = try record(which)
        if let m = connections[r.serverKey], m.phase == .ready { return m }
        connections[r.serverKey]?.close()
        var o = MatrixClient.Options(route: r.options.route, name: clientName, kind: "agent", identity: store.identity, pinnedServerKey: r.options.key)
        o.trustsServerKey = true
        let m = make(o)
        connections[r.serverKey] = m
        m.connect()
        switch m.waitUntilSettled(10) {
        case .ready: return m
        case .closed(let why):
            connections[r.serverKey] = nil
            if why.contains("unauthorized") || m.lastError?.code == "unauthorized" {
                throw ToolError("\(r.name) no longer accepts this agent (it was unpaired there). Pair again with pair_machine.")
            }
            throw ToolError("cannot reach \(r.name) at \(r.host):\(r.port): \(m.lastError?.message ?? why)")
        case .awaitingCode:
            m.close(); connections[r.serverKey] = nil
            throw ToolError("\(r.name) asked for a pairing code again; pair with pair_machine")
        case .connecting:
            m.close(); connections[r.serverKey] = nil
            throw ToolError("\(r.name) at \(r.host):\(r.port) did not answer within 10 seconds")
        }
    }

    // MARK: pairing

    /// Pair through a link from the server (`matrix://host:port?pk=…&token=…`).
    func pair(link: String) throws -> String {
        guard var o = MatrixClient.Options(link: link, name: clientName, kind: "agent", identity: store.identity) else {
            throw ToolError("that is not a Matrix pairing link (matrix://host:port?pk=…&token=…)")
        }
        o.trustsServerKey = true
        let m = make(o)
        m.connect()
        switch m.waitUntilSettled(15) {
        case .ready: return try paired(m, host: o.host, port: o.port, tls: o.tls, path: o.path)
        case .closed(let why): throw ToolError("pairing failed: \(m.lastError?.message ?? why)")
        default: m.close(); throw ToolError("the server did not answer the pairing link in time")
        }
    }

    /// Start pairing by code with a server at an address: it shows a code on its screen.
    func pair(host: String, port: UInt16, tls: Bool?, key: Data?) throws -> String {
        pairing?.machine.close(); pairing = nil
        var lastFailure = ""
        // Without TLS said either way, try it first: servers that browsers can use have it on.
        for useTLS in tls.map({ [$0] }) ?? [true, false] {
            var o = MatrixClient.Options(host: host, port: port, name: clientName, kind: "agent", identity: store.identity, pinnedServerKey: key, tls: useTLS)
            o.pairRequest = true
            let m = make(o)
            m.connect()
            switch m.waitUntilSettled(15) {
            case .awaitingCode(let server):
                pairing = (m, host, port, useTLS, "/")
                return "\(server) is now showing a six-digit pairing code on its screen. Ask the user to read it out, then call submit_pairing_code with it. (The code proves this agent reached the right machine; never guess it.)"
            case .ready:
                return try paired(m, host: host, port: port, tls: useTLS, path: "/")
            case .closed(let why):
                lastFailure = m.lastError?.message ?? why
                // A handshake that never started may just be the wrong scheme.
                if m.serverKey != nil || m.lastError != nil { throw ToolError("pairing with \(host) failed: \(lastFailure)") }
            case .connecting:
                m.close(); lastFailure = "no answer within 15 seconds"
            }
        }
        throw ToolError("cannot reach a Matrix server at \(host):\(port): \(lastFailure)")
    }

    private func paired(_ m: RemoteMachine, host: String, port: UInt16, tls: Bool, path: String) throws -> String {
        guard let key = m.serverKey else { m.close(); throw ToolError("the server did not identify itself") }
        let r = MachineRecord(name: m.name, host: host, port: port, tls: tls, path: path, serverKey: key.hex, pairedAt: Date())
        try store.remember(r)
        connections[r.serverKey]?.close()
        connections[r.serverKey] = m
        return "Paired with \(r.name). " + describe(m)
    }

    // MARK: discovery

    struct Found { var name: String, host: String, port: UInt16, key: Data, tls: Bool }

    func discover() -> [Found] {
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_matrix._tcp", domain: nil), using: .tcp)
        let q = DispatchQueue(label: "matrix.agent.browse")
        var found = [Found]()
        b.browseResultsChangedHandler = { results, _ in
            found = results.compactMap { r in
                guard case .service(let name, _, _, _) = r.endpoint, case .bonjour(let txt) = r.metadata,
                      let pk = txt["pk"].flatMap({ Data(hex: $0) }), pk.count == DeviceIdentity.keyIDLength,
                      let port = txt["port"].flatMap({ UInt16($0) }), let host = txt["host"] else { return nil }
                return Found(name: name, host: host, port: port, key: pk, tls: txt["tls"] == "1")
            }
        }
        b.start(queue: q)
        Thread.sleep(forTimeInterval: browseSeconds)
        b.cancel()
        return q.sync { found }
    }

    // MARK: describing

    func describe(_ m: RemoteMachine) -> String {
        let targets = m.knownTargets
        guard !targets.isEmpty else { return "It offers no targets." }
        let lines = targets.map { t -> String in
            let shows = (t.displays ?? []).map { d in "\(d.id) \"\(d.name)\"" + (d.video.map { " \($0.width)×\($0.height)" } ?? " (no signal)") }
            var bits = ["target \(t.id) \"\(t.name)\""]
            bits.append(shows.isEmpty ? (t.video.map { "\($0.width)×\($0.height)" } ?? "no signal") : "displays: " + shows.joined(separator: ", "))
            bits.append(t.viewOnly == true ? "view only" : !t.hid ? "no keyboard/pointer" : t.hidReady ? "keyboard/pointer ready" : "keyboard/pointer not answering")
            if m.isControlling(t.tid) { bits.append("this agent is in control") } else if let c = t.controller { bits.append("controlled by \(c)") }
            if t.wake == true { bits.append("can be woken") }
            bits.append("keyboard layout \(t.layout)\(t.layoutSource == "assumed" ? " (assumed)" : "")")
            if let a = t.app { bits.append("showing \(a.name)" + (a.rule == "block" ? " (this agent may not use it)" : a.rule == "ask" ? " (needs a person's approval)" : "")) }
            return "- " + bits.joined(separator: "; ")
        }
        return "Targets:\n" + lines.joined(separator: "\n")
    }
}

// MARK: - the tools

extension MatrixAgent {
    static let instructions = """
    These tools drive real computers through Matrix, a hardware KVM: you see a target's screen and use its \
    keyboard and pointer as a person at it would. Nothing is installed on the target.

    Start with list_machines. If nothing is paired, use discover_machines, then pair_machine (with a pairing \
    link from the user, or an address; for an address the machine shows a code that the user must read out \
    to you for submit_pairing_code). Then take a screenshot before acting, and again after acting to check \
    the result (or pass screenshot: true to an action). x and y are pixels of the latest screenshot of that \
    target and display. Type text with type_text, and use press_keys for shortcuts and special keys.

    The owner of a machine can block apps for agents, or have a person approve each. An action there then \
    fails and says so: wait for the approval, or ask the user; do not look for a way round it.

    These are other people's machines: do only what the user asked for, ask before anything destructive or \
    irreversible, and do not take control from someone else using the machine (take_control) without the \
    user's say-so.
    """

    public func makeServer(version: String) -> MCPServer {
        MCPServer(name: "matrix", version: version, instructions: MatrixAgent.instructions, tools: tools())
    }

    private static let where_: [String: Any] = [
        "machine": ["type": "string", "description": "Paired machine: its name, or the start of its key. Optional when only one is paired."],
        "target": ["type": "string", "description": "Target id or name on that machine. Optional: the first target."],
        "display": ["type": "string", "description": "Display id or name of the target. Optional: the first display."],
    ]
    private static let after: [String: Any] = [
        "screenshot": ["type": "boolean", "description": "Return a screenshot once the screen has settled after the action. Default false."],
        "take_control": ["type": "boolean", "description": "Take the keyboard and pointer even if another person is using them. Only with the user's permission. Default false."],
    ]
    private static let shotOptions: [String: Any] = [
        "format": ["type": "string", "enum": ["jpeg", "png"], "description": "Image format. Default jpeg (smaller); png is exact."],
        "resolution": ["type": "string", "enum": ["standard", "high", "full"],
                       "description": "standard (default): at most 1568 px and 1568 visual tokens, which every Claude model reads as is; high: at most 2576 px / 4784 tokens, for models that read high-resolution images; full: the screen's own size."],
    ]

    func tools() -> [MCPTool] {
        let readOnly: [String: Any] = ["readOnlyHint": true, "openWorldHint": true]
        let acts: [String: Any] = ["readOnlyHint": false, "destructiveHint": true, "openWorldHint": true]
        return [
            MCPTool(name: "list_machines", title: "List paired machines",
                    description: "List the Matrix servers this agent has paired with, and for those it can reach, their targets (computers), displays and whether their keyboard and pointer are ready.",
                    annotations: readOnly) { [unowned self] _ in .text(self.listMachines()) },
            MCPTool(name: "discover_machines", title: "Find Matrix servers nearby",
                    description: "Look for Matrix servers advertising themselves on the local network (about two seconds). Gives the address to pass to pair_machine.",
                    annotations: readOnly) { [unowned self] _ in
                let found = self.discover()
                guard !found.isEmpty else { return .text("No Matrix servers answered on the local network. Ask the user for an address or a pairing link.") }
                return .text(found.map { f in
                    let paired = self.store.machines.contains { $0.serverKey == f.key.hex }
                    return "- \(f.name): host \(f.host), port \(f.port)\(f.tls ? ", TLS" : "")\(paired ? " (paired)" : "")"
                }.joined(separator: "\n"))
            },
            MCPTool(name: "pair_machine", title: "Pair with a Matrix server",
                    description: "Pair this agent with a Matrix server, once per server. Either pass a pairing link the user gives you (matrix://…, made in Matrix under Sharing > Devices or printed by the server), which pairs at once; or pass host (and port), and the server shows a six-digit code on its screen for the user to read out to you, to pass to submit_pairing_code.",
                    properties: [
                        "link": ["type": "string", "description": "A pairing link: matrix://host:port?pk=…&token=…"],
                        "host": ["type": "string", "description": "Host name or address of the server (from discover_machines or the user)."],
                        "port": ["type": "integer", "description": "Port. Default 7341."],
                        "tls": ["type": "boolean", "description": "Whether the server uses TLS. Default: try with, then without."],
                    ], annotations: ["readOnlyHint": false, "destructiveHint": false, "openWorldHint": true]) { [unowned self] a in
                if let link = a.string("link") { return .text(try self.pair(link: link)) }
                guard let host = a.string("host") else { throw ToolError("give either link or host") }
                let port = a.int("port").flatMap { UInt16(exactly: $0) } ?? MatrixAgent.defaultPort
                // The server's key is learnt in the handshake and proved by the code on its screen.
                return .text(try self.pair(host: host, port: port, tls: a.bool("tls"), key: nil))
            },
            MCPTool(name: "submit_pairing_code", title: "Finish pairing with a code",
                    description: "Finish a pairing started with pair_machine by address: pass the six-digit code shown on the server's screen, exactly as the user read it. Each code can be tried once.",
                    properties: ["code": ["type": "string", "description": "The six digits shown on the server's screen."]], required: ["code"],
                    annotations: ["readOnlyHint": false, "destructiveHint": false, "openWorldHint": true]) { [unowned self] a in
                guard let code = a.string("code") else { throw ToolError("give the code") }
                return .text(try self.finishPairing(code: code))
            },
            MCPTool(name: "screenshot", title: "Screenshot",
                    description: "See a target's screen as it stands once it has stopped changing. Coordinates for the pointer tools are pixels of this image.",
                    properties: MatrixAgent.where_.merging(MatrixAgent.shotOptions) { a, _ in a }, annotations: readOnly) { [unowned self] a in
                let (m, t, d) = try self.locate(a)
                return try self.screenshot(m, t, d, a)
            },
            MCPTool(name: "click", title: "Click",
                    description: "Move the pointer to x, y (pixels of the latest screenshot) and click.",
                    properties: MatrixAgent.where_.merging(MatrixAgent.after) { a, _ in a }.merging([
                        "x": ["type": "number"], "y": ["type": "number"],
                        "button": ["type": "string", "enum": ["left", "right", "middle"], "description": "Default left."],
                        "clicks": ["type": "integer", "minimum": 1, "maximum": 3, "description": "2 for a double click, 3 for a triple. Default 1."],
                        "modifiers": ["type": "string", "description": "Keys held during the click, such as \"shift\" or \"cmd+alt\"."],
                    ]) { a, _ in a }, required: ["x", "y"], annotations: acts) { [unowned self] a in
                try self.pointerAction(a) { m, t, space in
                    let p = ScreenshotSize.pointer(x: try a.required("x"), y: try a.required("y"), in: space)
                    try m.authorize(t, at: p)
                    let mask: UInt8 = ["right": 2, "middle": 4][a.string("button") ?? "left"] ?? 1
                    let held = try a.string("modifiers").map(KeyChord.parse) ?? []
                    var events: [InputEvent] = [.mouseAbs(x: p.x, y: p.y)] + held.map { .keyDown(usage: $0) }
                    for _ in 0..<min(max(a.int("clicks") ?? 1, 1), 3) { events += [.mouseButtons(mask: mask), .mouseButtons(mask: 0)] }
                    events += held.reversed().map { .keyUp(usage: $0) }
                    m.send(events, to: t, gap: 0.04)
                }
            },
            MCPTool(name: "move_pointer", title: "Move the pointer",
                    description: "Move the pointer to x, y (pixels of the latest screenshot) without clicking, for example to hover.",
                    properties: MatrixAgent.where_.merging(MatrixAgent.after) { a, _ in a }.merging(["x": ["type": "number"], "y": ["type": "number"]]) { a, _ in a },
                    required: ["x", "y"], annotations: acts) { [unowned self] a in
                try self.pointerAction(a) { m, t, space in
                    let p = ScreenshotSize.pointer(x: try a.required("x"), y: try a.required("y"), in: space)
                    m.send([.mouseAbs(x: p.x, y: p.y)], to: t)
                }
            },
            MCPTool(name: "drag", title: "Drag",
                    description: "Press a mouse button at from_x, from_y, move to to_x, to_y and let go (pixels of the latest screenshot).",
                    properties: MatrixAgent.where_.merging(MatrixAgent.after) { a, _ in a }.merging([
                        "from_x": ["type": "number"], "from_y": ["type": "number"], "to_x": ["type": "number"], "to_y": ["type": "number"],
                        "button": ["type": "string", "enum": ["left", "right", "middle"], "description": "Default left."],
                    ]) { a, _ in a }, required: ["from_x", "from_y", "to_x", "to_y"], annotations: acts) { [unowned self] a in
                try self.pointerAction(a) { m, t, space in
                    let fx = try a.required("from_x"), fy = try a.required("from_y"), tx = try a.required("to_x"), ty = try a.required("to_y")
                    let mask: UInt8 = ["right": 2, "middle": 4][a.string("button") ?? "left"] ?? 1
                    let start = ScreenshotSize.pointer(x: fx, y: fy, in: space)
                    try m.authorize(t, at: start)
                    var events: [InputEvent] = [.mouseAbs(x: start.x, y: start.y), .mouseButtons(mask: mask)]
                    // In steps, so that the target sees a drag rather than a jump.
                    for i in 1...12 {
                        let f = Double(i) / 12
                        let p = ScreenshotSize.pointer(x: fx + (tx - fx) * f, y: fy + (ty - fy) * f, in: space)
                        events.append(.mouseAbs(x: p.x, y: p.y))
                    }
                    events.append(.mouseButtons(mask: 0))
                    m.send(events, to: t, gap: 0.025)
                }
            },
            MCPTool(name: "scroll", title: "Scroll",
                    description: "Scroll at x, y (pixels of the latest screenshot).",
                    properties: MatrixAgent.where_.merging(MatrixAgent.after) { a, _ in a }.merging([
                        "x": ["type": "number"], "y": ["type": "number"],
                        "direction": ["type": "string", "enum": ["up", "down", "left", "right"]],
                        "amount": ["type": "integer", "minimum": 1, "maximum": 50, "description": "Wheel notches. Default 3."],
                    ]) { a, _ in a }, required: ["x", "y", "direction"], annotations: acts) { [unowned self] a in
                try self.pointerAction(a) { m, t, space in
                    let p = ScreenshotSize.pointer(x: try a.required("x"), y: try a.required("y"), in: space)
                    let n = min(max(a.int("amount") ?? 3, 1), 50)
                    try m.authorize(t, at: p)
                    let (dy, dx): (Int16, Int16)
                    switch a.string("direction") {
                    case "up": (dy, dx) = (120, 0)
                    case "down": (dy, dx) = (-120, 0)
                    case "left": (dy, dx) = (0, -120)
                    case "right": (dy, dx) = (0, 120)
                    default: throw ToolError("direction is up, down, left or right")
                    }
                    m.send([.mouseAbs(x: p.x, y: p.y)] + Array(repeating: InputEvent.wheel(dy: dy, dx: dx), count: n), to: t, gap: 0.03)
                }
            },
            MCPTool(name: "type_text", title: "Type text",
                    description: "Type text on the target's keyboard, as a person would (the server types it in the target's keyboard layout). Newlines press Return. Characters the layout cannot produce are skipped and reported.",
                    properties: MatrixAgent.where_.merging(MatrixAgent.after) { a, _ in a }.merging(["text": ["type": "string"]]) { a, _ in a },
                    required: ["text"], annotations: acts) { [unowned self] a in
                guard let text = a["text"] as? String, !text.isEmpty else { throw ToolError("give the text to type") }
                let (m, t, d) = try self.locate(a)
                try m.ensureControl(t, take: a.bool("take_control") ?? false)
                try m.authorize(t)
                let mark = m.mark
                let r = try m.type(text, on: t)
                if r.cancelled { try m.confirm(t, since: mark) }
                var said = "Typed \(r.typed) character\(r.typed == 1 ? "" : "s") on \(t.name)."
                if r.cancelled { said += " Typing was stopped part-way (someone pressed a key or took control)." }
                if !r.unmappable.isEmpty { said += " Skipped, as the \(t.layout) layout cannot type them: \(r.unmappable.joined(separator: " "))." }
                return try self.maybeShot(said, m, t, d, a)
            },
            MCPTool(name: "press_keys", title: "Press keys",
                    description: "Press key combinations one after another, such as \"enter\", \"ctrl+c\", \"cmd+space\", \"alt+f4\", \"ctrl+alt+delete\" or \"ctrl+a backspace\". Keys within a combination are joined with + and held together; combinations are separated by spaces. Names: ctrl, alt/option, shift, cmd/win/super, enter, tab, escape, backspace, delete, up, down, left, right, home, end, pageup, pagedown, f1–f24, letters, digits and punctuation.",
                    properties: MatrixAgent.where_.merging(MatrixAgent.after) { a, _ in a }.merging([
                        "keys": ["type": "string", "description": "One or more combinations, separated by spaces."],
                        "repeat": ["type": "integer", "minimum": 1, "maximum": 100, "description": "Press the whole sequence this many times. Default 1."],
                    ]) { a, _ in a }, required: ["keys"], annotations: acts) { [unowned self] a in
                guard let keys = a.string("keys") else { throw ToolError("give the keys to press") }
                let chords = try KeyChord.sequence(keys)
                let (m, t, d) = try self.locate(a)
                try m.ensureControl(t, take: a.bool("take_control") ?? false)
                var events = [InputEvent]()
                for _ in 0..<min(max(a.int("repeat") ?? 1, 1), 100) {
                    for c in chords { events += m.events(for: c) }
                }
                try m.authorize(t)
                let mark = m.mark
                m.send(events, to: t, gap: 0.02)
                try m.confirm(t, since: mark)
                return try self.maybeShot("Pressed \(keys) on \(t.name).", m, t, d, a)
            },
            MCPTool(name: "wake_machine", title: "Wake a target",
                    description: "Wake a target whose screen is dark or that is asleep: a Wake-on-LAN packet, or for the server's own Mac, its displays woken. Take a screenshot a few seconds later.",
                    properties: MatrixAgent.where_, annotations: ["readOnlyHint": false, "destructiveHint": false, "openWorldHint": true]) { [unowned self] a in
                let m = try self.machine(a.string("machine"))
                let t = try m.target(a.string("target"))
                try m.wake(t)
                return .text("Asked \(t.name) to wake. Its picture can take several seconds to come back.")
            },
            MCPTool(name: "release_machine", title: "Let go of a machine",
                    description: "Give back the keyboard and pointer and close the connection to a machine, for when the task is done. Safe to call at any time.",
                    properties: ["machine": MatrixAgent.where_["machine"]!],
                    annotations: ["readOnlyHint": false, "destructiveHint": false, "openWorldHint": true]) { [unowned self] a in
                let r = try self.record(a.string("machine"))
                self.connections[r.serverKey]?.close(); self.connections[r.serverKey] = nil
                return .text("Let go of \(r.name).")
            },
        ]
    }

    // MARK: tool helpers

    private func listMachines() -> String {
        var out = [String]()
        if let p = pairing, case .awaitingCode(let server) = p.machine.phase { out.append("Waiting for the pairing code shown on \(server)'s screen (submit_pairing_code).") }
        if store.machines.isEmpty {
            out.append("No machines are paired yet. Use discover_machines, then pair_machine.")
            return out.joined(separator: "\n")
        }
        for r in store.machines {
            out.append("\(r.name) (\(r.host):\(r.port), key \(r.serverKey.prefix(12)))")
            do { out.append(describe(try machine(r.serverKey))) } catch { out.append("  not reachable now: \(error)") }
        }
        return out.joined(separator: "\n")
    }

    private func finishPairing(code: String) throws -> String {
        guard let p = pairing else { throw ToolError("no pairing is waiting for a code: start one with pair_machine") }
        guard case .awaitingCode = p.machine.phase else {
            pairing = nil
            throw ToolError("that pairing is over (\(p.machine.lastError?.message ?? "the connection closed")); start again with pair_machine")
        }
        try p.machine.submitCode(code)
        switch p.machine.waitUntilIn(30) {
        case .ready:
            pairing = nil
            return try paired(p.machine, host: p.host, port: p.port, tls: p.tls, path: p.path)
        case .closed(let why):
            pairing = nil
            let e = p.machine.lastError
            switch e?.code {
            case "bad_code"?: throw ToolError("that was not the code. Start again with pair_machine for a new one, and ask the user to read the new code carefully.")
            case "code_mismatch"?, "unverified_server"?:
                throw ToolError("SECURITY: the machine that answered could not prove it is the one showing the code. Something on the network may be intercepting the connection. Stop and tell the user; do not retry on this network.")
            default: throw ToolError("pairing failed: \(e?.message ?? why)")
            }
        default:
            throw ToolError("the server did not answer within 30 seconds")
        }
    }

    func locate(_ a: [String: Any]) throws -> (RemoteMachine, TargetInfo, String?) {
        let m = try machine(a.string("machine"))
        let t = try m.target(a.string("target"))
        return (m, t, try m.display(a.string("display"), of: t))
    }

    private func pointerAction(_ a: [String: Any], _ act: (RemoteMachine, TargetInfo, (width: Int, height: Int)) throws -> Void) throws -> MCPToolResult {
        let (m, t, d) = try locate(a)
        try m.ensureControl(t, take: a.bool("take_control") ?? false)
        try m.preparePointer(t, display: d)
        let mark = m.mark
        try act(m, t, try m.coordinateSpace(t, display: d))
        try m.confirm(t, since: mark)
        return try maybeShot("Done on \(t.name).", m, t, d, a)
    }

    private func maybeShot(_ said: String, _ m: RemoteMachine, _ t: TargetInfo, _ d: String?, _ a: [String: Any]) throws -> MCPToolResult {
        guard a.bool("screenshot") == true else { return .text(said) }
        var r = try screenshot(m, t, d, a)
        r.content.insert(["type": "text", "text": said], at: 0)
        return r
    }

    func screenshot(_ m: RemoteMachine, _ t: TargetInfo, _ d: String?, _ a: [String: Any]) throws -> MCPToolResult {
        let (pb, s) = try m.capture(t, display: d)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let size: (width: Int, height: Int)
        switch a.string("resolution") ?? "standard" {
        case "full": size = (w, h)
        case "high": size = ScreenshotSize.fit(width: w, height: h, maxEdge: ScreenshotSize.highEdge, maxTokens: ScreenshotSize.highTokens)
        default: size = ScreenshotSize.fit(width: w, height: h)
        }
        let format = ImageEncoding.Format(rawValue: a.string("format") ?? "jpeg") ?? .jpeg
        let data = try ImageEncoding.encode(pb, width: size.width, height: size.height, format: format)
        m.noteShot(t, display: d, size: size)
        let display = (t.displays ?? []).first { $0.id == (d ?? s.display) }.map { " display \($0.id) \"\($0.name)\"" } ?? ""
        let note = "\(t.name)\(display): \(size.width)×\(size.height) pixels (the screen is \(w)×\(h)); x and y for the pointer tools are pixels of this image."
        return MCPToolResult(content: [["type": "text", "text": note], MCPToolResult.image(data, mimeType: format == .png ? "image/png" : "image/jpeg")])
    }
}

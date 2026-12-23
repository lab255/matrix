import Foundation
import CoreVideo
import MatrixProtocol
import MatrixCrypto
import MatrixTransport
import MatrixMedia
import MatrixClient

/// A Matrix server this agent has paired with: enough to reach it again and to know it is the same one.
public struct MachineRecord: Codable, Equatable {
    /// The server's own name ("Build server").
    public var name: String
    public var host: String
    public var port: UInt16
    public var tls: Bool
    /// "/" for a direct connection; a relay's path otherwise.
    public var path: String
    /// The server's static key (hex), pinned at pairing: nothing else is accepted under this name.
    public var serverKey: String
    public var pairedAt: Date

    var options: (route: Route, key: Data?) { (Route(host: host, port: port, tls: tls, path: path), Data(hex: serverKey)) }
}

/// The agent's own key and the servers it has paired with, kept in one directory (mode 0700).
/// The key is what the servers know this agent by: whoever has the file can drive every machine
/// that was paired with it.
public final class AgentStore {
    public let directory: URL
    public let identity: DeviceIdentity
    public private(set) var machines: [MachineRecord]
    private var file: URL { directory.appendingPathComponent("machines.json") }

    public init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        identity = try ClientIdentity.load(path: directory.appendingPathComponent("agent.key").path)
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        machines = (try? Data(contentsOf: directory.appendingPathComponent("machines.json"))).flatMap { try? dec.decode([MachineRecord].self, from: $0) } ?? []
    }

    /// Keep a machine (replacing any earlier record of the same server).
    public func remember(_ m: MachineRecord) throws {
        machines.removeAll { $0.serverKey == m.serverKey }
        machines.append(m)
        try save()
    }

    public func forget(serverKey: String) throws {
        machines.removeAll { $0.serverKey == serverKey }
        try save()
    }

    private func save() throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFile.write(try enc.encode(machines), to: file)
    }
}

/// One connection to a Matrix server, driven from tool calls.
///
/// Tool calls block (on the MCP server's thread) until what they asked for has happened or a time
/// limit passes; the connection's callbacks run on the client's queue. Everything shared between the
/// two is guarded by `lock`, and every change is announced on it, so a waiting call wakes at once.
///
/// Video is only asked for while it is being used: a screenshot or pointer action subscribes, and
/// the stream is given up again after `videoIdle` seconds without one, so that the server is not
/// capturing and encoding, nor this process decoding, while the agent is thinking or doing
/// something else. Control of the keyboard and pointer is let go after `controlIdle` seconds.
public final class RemoteMachine {
    public enum Phase: Equatable { case connecting, awaitingCode(server: String), ready, closed(String) }

    public let client: MatrixClient
    public private(set) var options: MatrixClient.Options
    public var videoIdle: TimeInterval = 20
    public var controlIdle: TimeInterval = 120
    /// How long the picture must stand still before a screenshot is taken, and how long at most to wait for that.
    public var quietFor: TimeInterval = 0.35
    public var settleLimit: TimeInterval = 2
    /// How long an action waits for a person to approve it before giving up. MCP clients commonly
    /// give a tool a minute.
    public var approvalWait: TimeInterval = 45

    private let lock = NSCondition()
    // Guarded by `lock`.
    private var _phase = Phase.connecting
    private var targets = [TargetInfo]()
    private var serverName = ""
    private var controlling = Set<Int>()
    private var holders = [Int: String]()
    private var errors = [ErrorInfo]()
    private var pasteResults = [PasteResult]()
    private var accessStates = [AccessState]()
    private var pongs = 0, pings = 0
    private var subscription: (tid: Int, display: String?)?
    private var stream: StreamInfo?
    private var image: CVPixelBuffer?
    private var imageAt: UInt64 = 0
    private var lastInputAt: UInt64 = 0
    private var useGeneration = 0
    /// Captures in progress: the stream is not given up under one.
    private var capturing = 0
    /// The size the last screenshot of each target and display was sent at: the space x and y are in.
    private var shotSizes = [String: (width: Int, height: Int)]()
    // Client queue only.
    private var decoder: VideoDecoder?

    public init(options: MatrixClient.Options) {
        self.options = options
        client = MatrixClient(options: options)
        client.onWelcome = { [weak self] w in self?.update { $0.welcomed(w) } }
        client.onControl = { [weak self] m in self?.control(m) }
        client.onVideo = { [weak self] f in self?.video(f) }
        client.onClose = { [weak self] reason in self?.update { $0._phase = .closed(reason); $0.subscription = nil; $0.stream = nil; $0.controlling = [] } }
    }

    public func connect() { client.connect() }
    public func close() {
        lock.lock(); let held = controlling; lock.unlock()
        for tid in held { client.send(.releaseAll, tid: tid); client.send(.controlRelease(TargetRef(tid: tid))) }
        client.close()
    }

    public var phase: Phase { lock.lock(); defer { lock.unlock() }; return _phase }
    public var name: String { lock.lock(); defer { lock.unlock() }; return serverName }
    public var knownTargets: [TargetInfo] { lock.lock(); defer { lock.unlock() }; return targets }
    public var serverKey: Data? { client.serverKey ?? options.pinnedServerKey }
    public func isControlling(_ tid: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return controlling.contains(tid) }

    // MARK: waiting

    private func update(_ change: (RemoteMachine) -> Void) {
        lock.lock(); change(self); lock.broadcast(); lock.unlock()
    }

    /// Wait until `done` is true (read under the lock) or `timeout` passes; returns whether it became true.
    @discardableResult
    func wait(_ timeout: TimeInterval, until done: () -> Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while !done() { if !lock.wait(until: deadline) { return done() } }
        return true
    }

    /// Wait for the server to let this agent in, or to ask for a pairing code.
    public func waitUntilSettled(_ timeout: TimeInterval) -> Phase {
        wait(timeout) { _phase != .connecting }
        return phase
    }

    /// After a pairing code was submitted: wait for the server to let this agent in, or to hang up.
    public func waitUntilIn(_ timeout: TimeInterval) -> Phase {
        wait(timeout) { if case .awaitingCode = _phase { return false }; return _phase != .connecting }
        return phase
    }

    /// Errors the server has sent since `mark` (see `errorMark`).
    private var errorMark: Int { lock.lock(); defer { lock.unlock() }; return errors.count }
    private func errors(since mark: Int) -> [ErrorInfo] { lock.lock(); defer { lock.unlock() }; return Array(errors.dropFirst(mark)) }

    // MARK: callbacks (client queue)

    private func welcomed(_ w: Welcome) {
        serverName = w.server; targets = w.targets; _phase = .ready
        takesRate = w.supports(ViewRate.feature)
        takesCharacters = w.supports(InputEvent.keyCharFeature)
        checksAccess = w.supports(AccessCheck.feature)
        for t in w.targets { if let h = t.controller { holders[t.tid] = h } }
    }

    private func control(_ m: ControlMessage) {
        switch m {
        case .pairPrompt(let p): update { $0._phase = .awaitingCode(server: p.server) }
        case .target(let t):
            update { me in
                if let i = me.targets.firstIndex(where: { $0.tid == t.tid }) { me.targets[i] = t } else { me.targets.append(t) }
            }
        case .control(let c):
            update { me in
                if c.you { me.controlling.insert(c.tid) } else { me.controlling.remove(c.tid) }
                me.holders[c.tid] = c.you ? nil : c.holder
            }
        case .stream(let s):
            decoder = VideoDecoder(codec: s.codec)
            decoder?.onFrame = { [weak self] pb, _ in self?.update { $0.image = pb; $0.imageAt = hostMicros() } }
            update { $0.stream = s }
        case .streamEnd(let r):
            update { me in if me.stream?.tid == r.tid { me.stream = nil } }
        case .pasteResult(let r): update { $0.pasteResults.append(r) }
        case .accessState(let a): update { $0.accessStates.append(a) }
        case .pong: update { $0.pongs += 1 }
        case .error(let e): update { $0.errors.append(e) }
        default: break
        }
    }

    private func video(_ f: VideoFrame) {
        lock.lock(); let current = stream; lock.unlock()
        guard let current, Int(f.stream) == current.stream, let decoder else { return }
        do { try decoder.decode(annexB: f.payload, ptsMicros: f.ptsMicros) }
        catch { client.send(.keyframe(TargetRef(tid: current.tid))) }    // start again from a clean picture
    }

    // MARK: targets

    /// A target by id or name (or the first, for nil).
    public func target(_ which: String?) throws -> TargetInfo {
        let all = knownTargets
        guard !all.isEmpty else { throw ToolError("\(name) offers no targets to this agent") }
        guard let which, !which.isEmpty else { return all[0] }
        if let t = all.first(where: { $0.id == which }) ?? all.first(where: { $0.name.caseInsensitiveCompare(which) == .orderedSame }) { return t }
        throw ToolError("\(name) has no target \"\(which)\"; it has: \(all.map { "\($0.id) (\($0.name))" }.joined(separator: ", "))")
    }

    /// A display of a target by id or name, or nil for its first.
    public func display(_ which: String?, of t: TargetInfo) throws -> String? {
        guard let which, !which.isEmpty else { return nil }
        let all = t.displays ?? []
        if let d = all.first(where: { $0.id == which }) ?? all.first(where: { $0.name.caseInsensitiveCompare(which) == .orderedSame }) { return d.id }
        throw ToolError("\(t.name) has no display \"\(which)\"; it has: \(all.map { "\($0.id) (\($0.name))" }.joined(separator: ", "))")
    }

    private func key(_ tid: Int, _ display: String?) -> String { "\(tid)/\(display ?? "")" }

    // MARK: video

    /// Frames a second an agent asks for (see `ViewRate`), where the server takes the request.
    static let agentFrameRate: Double = 15
    /// The server said in its welcome that it takes `view.rate`.
    private var takesRate = false

    /// Make sure the picture of `display` (nil: the first) of `t` is arriving, and wait for a first frame of it.
    private func ensureVideo(_ t: TargetInfo, display: String?) throws {
        lock.lock()
        let have = subscription.map { $0.tid == t.tid && $0.display == display } ?? false
        if !have {
            subscription = (t.tid, display); stream = nil; image = nil
        }
        lock.unlock()
        let mark = errorMark
        if !have {
            client.send(.subscribe(Subscribe(tid: t.tid, codecs: [.hevc422, .hevc, .h264], display: display)))
            // An agent only takes stills: a few frames a second keep them fresh and spare the
            // server encoding (and this process decoding) a full-rate stream nobody watches.
            if takesRate { client.send(.viewRate(ViewRate(tid: t.tid, maxFps: Self.agentFrameRate))) }
        }
        touch()
        let ok = wait(10) {
            image != nil && stream?.tid == t.tid && (display == nil || stream?.display == display)
                || errors.count > mark || { if case .closed = _phase { return true }; return false }()
        }
        if case .closed(let why) = phase { throw ToolError("the connection to \(name) closed: \(why)") }
        if let e = errors(since: mark).last(where: { ["no_signal", "no_display", "no_codec", "unauthorized"].contains($0.code) }) {
            lock.lock(); subscription = nil; lock.unlock()
            let hint = e.code == "no_signal" && t.wake == true ? " The screen may be asleep or the machine off: try wake_machine, then a screenshot again." : ""
            throw ToolError("no picture from \(t.name): \(e.message).\(hint)")
        }
        guard ok else { throw ToolError("no picture from \(t.name) within 10 seconds") }
    }

    /// Something was just used: the stream and control are kept for a while longer.
    private func touch() {
        lock.lock(); useGeneration += 1; let gen = useGeneration; lock.unlock()
        client.queue.asyncAfter(deadline: .now() + videoIdle) { [weak self] in self?.idle(gen, video: true) }
        client.queue.asyncAfter(deadline: .now() + controlIdle) { [weak self] in self?.idle(gen, video: false) }
    }

    private func idle(_ gen: Int, video: Bool) {
        lock.lock()
        guard gen == useGeneration, capturing == 0 else { lock.unlock(); return }
        if video, let s = subscription {
            subscription = nil; stream = nil; image = nil; decoder = nil
            lock.unlock()
            client.send(.unsubscribe(TargetRef(tid: s.tid)))
            return
        }
        let held = video ? [] : controlling
        lock.unlock()
        for tid in held { client.send(.releaseAll, tid: tid); client.send(.controlRelease(TargetRef(tid: tid))) }
    }

    /// The picture as it stands once the last input has had its effect and the screen has stopped
    /// changing (or `settleLimit` has passed), with the size it was captured at.
    public func capture(_ t: TargetInfo, display: String?) throws -> (CVPixelBuffer, StreamInfo) {
        lock.lock(); capturing += 1; lock.unlock()
        defer { lock.lock(); capturing -= 1; lock.unlock(); touch() }
        try ensureVideo(t, display: display)
        // Give the input a moment to reach the target and show, then wait for the picture to stand still.
        lock.lock(); let since = lastInputAt; lock.unlock()
        let wantAfter = since + 150_000
        let now = hostMicros()
        if now < wantAfter { Thread.sleep(forTimeInterval: Double(wantAfter - now) / 1e6) }
        let deadline = Date().addingTimeInterval(settleLimit)
        lock.lock(); defer { lock.unlock() }
        while true {
            let quietUntil = imageAt + UInt64(quietFor * 1e6)
            let now = hostMicros()
            if now >= quietUntil || Date() >= deadline { break }
            _ = lock.wait(until: min(deadline, Date().addingTimeInterval(Double(quietUntil - now) / 1e6)))
        }
        guard let image, let stream else { throw ToolError("the picture of \(t.name) went away while waiting for it") }
        return (image, stream)
    }

    /// Remember the size a screenshot was sent at; pointer positions are read in that space.
    public func noteShot(_ t: TargetInfo, display: String?, size: (width: Int, height: Int)) {
        lock.lock(); shotSizes[key(t.tid, display)] = size; lock.unlock()
    }

    /// The space x and y are in for a target and display: the last screenshot's size, or the size a
    /// screenshot would be sent at by default.
    public func coordinateSpace(_ t: TargetInfo, display: String?) throws -> (width: Int, height: Int) {
        lock.lock(); let known = shotSizes[key(t.tid, display)]; lock.unlock()
        if let known { return known }
        let d = display.flatMap { id in t.displays?.first { $0.id == id } } ?? t.displays?.first
        guard let v = d?.video ?? t.video else { throw ToolError("\(t.name) has no picture, so a position on it means nothing: take a screenshot first") }
        return ScreenshotSize.fit(width: v.width, height: v.height)
    }

    // MARK: control and input

    /// Take the keyboard and pointer of `t`. Someone else's control is only taken over when `take` is set.
    public func ensureControl(_ t: TargetInfo, take: Bool) throws {
        let current = try target(t.id)
        guard current.viewOnly != true else { throw ToolError("this agent may only watch \(current.name), not control it") }
        guard current.hid else { throw ToolError("\(current.name) has no keyboard and pointer connected to Matrix") }
        guard current.hidReady else { throw ToolError("\(current.name)'s keyboard and pointer are not answering (bridge unplugged, target off, or permission missing)") }
        touch()
        lock.lock()
        let mine = controlling.contains(t.tid), holder = holders[t.tid]
        lock.unlock()
        if mine { return }
        if let holder, !take {
            throw ToolError("someone else (\(holder)) is controlling \(current.name). Ask the user before taking over; pass take_control: true to do so.")
        }
        let mark = errorMark
        client.send(.controlRequest(ControlRequest(tid: t.tid, force: take)))
        let got = wait(5) { controlling.contains(t.tid) || errors.count > mark || holders[t.tid] != holder }
        if got && isControlling(t.tid) { return }
        if let e = errors(since: mark).last { throw ToolError("\(current.name) refused control: \(e.message)") }
        lock.lock(); let now = holders[t.tid]; lock.unlock()
        throw ToolError(now.map { "\($0) is controlling \(current.name). Ask the user before taking over; pass take_control: true to do so." }
                        ?? "\(current.name) did not hand over control")
    }

    /// The server takes characters with keys, and finds them on the target's own layout.
    private var takesCharacters = false
    /// The server has app rules and answers `access.check`.
    private var checksAccess = false

    /// Ask whether this agent may type (or click at `point`) in the app that is there now. Where a
    /// person has to approve it they are asked, and this waits for their answer for a while.
    /// Nothing has been done on the target when it throws.
    public func authorize(_ t: TargetInfo, at point: (x: UInt16, y: UInt16)? = nil) throws {
        lock.lock(); let known = checksAccess, before = accessStates.count; lock.unlock()
        guard known else { return }                         // an older server: it has no rules
        let mark = errorMark
        client.send(.accessCheck(AccessCheck(tid: t.tid, x: point.map { Int($0.x) }, y: point.map { Int($0.y) })))
        touch()
        _ = wait(5) { accessStates.count > before || errors.count > mark }
        lock.lock(); let first = accessStates.count > before; lock.unlock()
        if !first { throw ToolError("\(t.name) did not say whether this may be used\(errors(since: mark).last.map { ": \($0.message)" } ?? "")") }
        _ = wait(approvalWait) { accessStates.last?.decision != "ask" || { if case .closed = _phase { return true }; return false }() }
        lock.lock(); let state = accessStates.last!; accessStates.removeAll(); lock.unlock()
        // The person may have taken a while: the stream and control are still wanted.
        touch()
        let app = state.app ?? "this machine"
        switch state.decision {
        case "allow": return
        case "ask": throw ToolError("Nothing was done: using \(app) on \(t.name) needs approval, and nobody at \(name) has answered yet. Tell the user to look at \(name)'s screen, and try again once they have.")
        default: throw ToolError("Nothing was done: \(state.reason ?? "\(app) may not be used"). Do not look for another way to do this in \(app); ask the user.")
        }
    }

    /// Wait until the server has read everything sent so far, and throw if its app rules dropped any of it.
    public func confirm(_ t: TargetInfo, since mark: Int) throws {
        lock.lock(); let known = checksAccess; pings += 1; let id = pings, before = pongs; lock.unlock()
        guard known else { return }
        client.send(.ping(Ping(id: id, ts: Double(hostMicros()))))
        _ = wait(2) { pongs > before }
        if let e = errors(since: mark).last(where: { $0.code.hasPrefix("app_") }) {
            throw ToolError("Only part of this was done on \(t.name): \(e.message). Take a screenshot to see how far it got.")
        }
    }
    public var mark: Int { errorMark }

    /// The events for one key combination: modifiers down, keys, and all up again. Keys that stand
    /// for a character say which, so that "ctrl+z" is Z on any layout the target has.
    func events(for chord: [UInt16]) -> [InputEvent] {
        lock.lock(); let characters = takesCharacters; lock.unlock()
        let shift = chord.contains { $0 == 0xE1 || $0 == 0xE5 }, alt = chord.contains { $0 == 0xE2 || $0 == 0xE6 }
        let down = chord.map { u -> InputEvent in
            guard characters, let c = KeyChord.characters[u] else { return .keyDown(usage: u) }
            return .keyChar(usage: u, char: alt ? 0 : shift ? c.shifted : c.plain, base: c.plain)
        }
        return down + chord.reversed().map { .keyUp(usage: $0) }
    }

    /// Send input events in order, `gap` seconds apart.
    public func send(_ events: [InputEvent], to t: TargetInfo, gap: TimeInterval = 0.012) {
        for (i, e) in events.enumerated() {
            if i > 0 && gap > 0 { Thread.sleep(forTimeInterval: gap) }
            client.send(e, tid: t.tid)
        }
        lock.lock(); lastInputAt = hostMicros(); lock.unlock()
        touch()
    }

    /// Before pointer input: the pointer lands on the display being watched, so watch the one meant.
    public func preparePointer(_ t: TargetInfo, display: String?) throws {
        lock.lock(); let watching = subscription.map { $0.tid == t.tid && $0.display == display } ?? false; lock.unlock()
        if !watching { try ensureVideo(t, display: display) }
    }

    /// Type text with the target's keyboard layout (the server plans the keystrokes); returns what it said.
    public func type(_ text: String, on t: TargetInfo) throws -> PasteResult {
        lock.lock(); let before = pasteResults.count; lock.unlock()
        let mark = errorMark
        client.send(.paste(Paste(tid: t.tid, text: text, dryRun: false)))
        touch()
        // The server answers once it has typed the lot; allow for a slow pace.
        let ok = wait(10 + Double(text.count) * 0.05) { pasteResults.count > before || errors.count > mark }
        lock.lock(); lastInputAt = hostMicros(); let result = pasteResults.count > before ? pasteResults[before] : nil; lock.unlock()
        if let result { return result }
        if let e = errors(since: mark).last { throw ToolError("\(t.name) did not type the text: \(e.message)") }
        guard ok else { throw ToolError("typing on \(t.name) did not finish in time; it may still be going") }
        throw ToolError("typing on \(t.name) did not finish")
    }

    /// Wake the target (Wake-on-LAN, or the server Mac's own displays).
    public func wake(_ t: TargetInfo) throws {
        guard t.wake == true else { throw ToolError("\(t.name) cannot be woken through Matrix (the server does not know how to reach it)") }
        let mark = errorMark
        client.send(.power(PowerAction(tid: t.tid, action: "wake")))
        Thread.sleep(forTimeInterval: 0.3)
        if let e = errors(since: mark).last { throw ToolError("\(t.name) could not be woken: \(e.message)") }
    }

    /// Submit the code shown on the server's screen.
    public func submitCode(_ code: String) throws {
        switch client.submitPairingCode(code) {
        case .sent: break
        case .notACode: throw ToolError("\"\(code)\" is not a pairing code: it has six digits")
        case .alreadyTried: throw ToolError("that code was already tried; start pairing again for a new one")
        }
    }

    public var lastError: ErrorInfo? { lock.lock(); defer { lock.unlock() }; return errors.last }
}

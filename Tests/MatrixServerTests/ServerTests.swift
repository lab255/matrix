import Testing
import Foundation
import Network
import MatrixProtocol
import MatrixCrypto
import MatrixTransport
import MatrixMedia
import MatrixHID
@testable import MatrixServerCore
import MatrixClient
import CoreVideo
import AVFoundation

/// Thread-safe record of what a test client saw.
final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var _control = [ControlMessage](), _frames = [VideoFrame](), _closed: String?, _audio = [AudioPacket]()
    func add(_ p: AudioPacket) { lock.lock(); _audio.append(p); lock.unlock() }
    var audio: [AudioPacket] { lock.lock(); defer { lock.unlock() }; return _audio }
    func add(_ m: ControlMessage) { lock.lock(); _control.append(m); lock.unlock() }
    func add(_ f: VideoFrame) { lock.lock(); _frames.append(f); lock.unlock() }
    func close(_ r: String) { lock.lock(); _closed = r; lock.unlock() }
    var control: [ControlMessage] { lock.lock(); defer { lock.unlock() }; return _control }
    var frames: [VideoFrame] { lock.lock(); defer { lock.unlock() }; return _frames }
    var closed: String? { lock.lock(); defer { lock.unlock() }; return _closed }
    func first<T>(_ pick: (ControlMessage) -> T?) -> T? { control.compactMap(pick).first }
    func last<T>(_ pick: (ControlMessage) -> T?) -> T? { control.compactMap(pick).last }
}

func waitUntil(_ timeout: Double = 5, _ cond: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end { if cond() { return true }; try? await Task.sleep(nanoseconds: 5_000_000) }
    return cond()
}

/// A test pattern that can be paused, to imitate a pulled HDMI cable.
final class PausableSource: FrameSource {
    let inner: TestPatternSource
    private let lock = NSLock(); private var _paused = false
    var paused: Bool { get { lock.lock(); defer { lock.unlock() }; return _paused } set { lock.lock(); _paused = newValue; lock.unlock() } }
    init(_ inner: TestPatternSource) { self.inner = inner }
    var width: Int { inner.width }; var height: Int { inner.height }; var fps: Double { inner.fps }
    /// While frozen, the same picture is delivered over and over, like an idle screen.
    private var _frozen = false, still: CVPixelBuffer?
    var frozen: Bool { get { lock.lock(); defer { lock.unlock() }; return _frozen } set { lock.lock(); _frozen = newValue; lock.unlock() } }
    /// Set by the harness: starts fail while this returns true (a capture card still waiting for permission).
    var refusesToStart: () -> Bool = { false }
    func start(_ handler: @escaping (CVPixelBuffer, UInt64) -> Void) throws {
        if refusesToStart() { throw MediaError.source("camera access has not been granted to this app") }
        try inner.start { [weak self] pb, pts in
            guard let self, !self.paused else { return }
            if self.still == nil { self.still = pb }
            handler(self.frozen ? self.still! : pb, pts)
        }
    }
    func stop() { inner.stop() }
}

final class SourceList: @unchecked Sendable {
    private let lock = NSLock(); private var items = [MutableTone]()
    func add(_ t: MutableTone) { lock.lock(); items.append(t); lock.unlock() }
    var all: [MutableTone] { lock.lock(); defer { lock.unlock() }; return items }
}

/// A tone that can be silenced, to imitate a capture card's audio device going away.
final class MutableTone: AudioSource {
    let inner = ToneSource(frequency: 600)
    private let lock = NSLock(); private var _dead = false
    var dead: Bool { get { lock.lock(); defer { lock.unlock() }; return _dead } set { lock.lock(); _dead = newValue; lock.unlock() } }
    func start(_ handler: @escaping (AVAudioPCMBuffer, UInt64) -> Void) throws {
        try inner.start { [weak self] b, pts in if self?.dead == false { handler(b, pts) } }
    }
    func stop() { inner.stop() }
}

/// Holds the sources the server created, so tests can reach them.
final class SourceBox: @unchecked Sendable {
    var sources = [String: PausableSource]()
    /// Size of the next source built, to imitate a target that changed resolution.
    var nextSize: (Int, Int)?
    private let lock = NSLock(); private var _blocked = false
    /// While true, no source can be started.
    var blocked: Bool { get { lock.lock(); defer { lock.unlock() }; return _blocked } set { lock.lock(); _blocked = newValue; lock.unlock() } }
}

struct Harness {
    let sources = SourceBox()
    let server: MatrixServer
    let port: UInt16
    let dir: URL

    /// - Parameters:
    ///   - source: builds the sources, in place of the pausable test patterns.
    ///   - prepare: called with the server before it starts.
    init(targets: [TargetConfig]? = nil, recording: RecordingConfig? = nil, hid: MatrixServer.HIDFactory? = nil,
         source: MatrixServer.SourceFactory? = nil, prepare: (MatrixServer) -> Void = { _ in }) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("matrix-test-\(UUID().uuidString)")
        let store = try ServerStore(directory: dir)
        let targets = targets ?? [TargetConfig(id: "t1", name: "Test", source: SourceConfig(kind: "test", width: 640, height: 360, fps: 60), serial: "sim",
                                               audio: AudioConfig(kind: "tone", frequency: 880), power: true)]
        var config = ServerConfig(port: 0, bitrate: 3_000_000, typingInterval: 0.001, targets: targets)
        config.recording = recording
        server = MatrixServer(config: config, store: store,
                              sourceFactory: source ?? { [sources] t in
                                  let size = sources.nextSize ?? (t.source.width ?? 640, t.source.height ?? 360)
                                  let s = PausableSource(TestPatternSource(width: size.0, height: size.1, fps: t.source.fps ?? 60, variants: 6))
                                  s.refusesToStart = { [sources] in sources.blocked }
                                  sources.sources[t.id] = s
                                  return s
                              },
                              hidFactory: hid ?? { t in t.serial == "sim" ? SimulatedBridge() : nil })
        // Whatever disk the tests run on, it has room to record; tests of a full one say so themselves.
        server.recordings.volumeSpace = { _ in (1 << 40, 1 << 41) }
        prepare(server)
        port = try server.start()
    }

    func client(_ name: String, identity: DeviceIdentity = .generate(), token: String?, pin: Bool = true) -> (MatrixClient, Seen) {
        let c = MatrixClient(options: .init(host: "127.0.0.1", port: port, name: name, kind: "probe", identity: identity,
                                            pinnedServerKey: pin ? server.store.identity.keyID : nil, pairToken: token))
        let seen = Seen()
        c.onControl = { seen.add($0) }; c.onVideo = { seen.add($0) }; c.onClose = { seen.close($0) }; c.onAudio = { seen.add($0) }
        c.connect()
        return (c, seen)
    }

    func tearDown() { server.stop(); try? FileManager.default.removeItem(at: dir) }
}

func welcome(_ m: ControlMessage) -> Welcome? { if case .welcome(let w) = m { return w }; return nil }
func stream(_ m: ControlMessage) -> StreamInfo? { if case .stream(let s) = m { return s }; return nil }
func controlState(_ m: ControlMessage) -> ControlState? { if case .control(let c) = m { return c }; return nil }
func pasteResult(_ m: ControlMessage) -> PasteResult? { if case .pasteResult(let r) = m { return r }; return nil }
func errorInfo(_ m: ControlMessage) -> ErrorInfo? { if case .error(let e) = m { return e }; return nil }
func clipboard(_ m: ControlMessage) -> ClipboardText? { if case .clipboard(let c) = m { return c }; return nil }

@Suite(.serialized) struct ServerTests {
    @Test func pairingIsRequiredAndTokensAreSingleUse() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let (strangerClient, stranger) = h.client("stranger", token: nil)
        #expect(await waitUntil { stranger.closed != nil })
        #expect(stranger.first(errorInfo)?.code == "unauthorized")
        #expect(stranger.first(welcome) == nil)

        let token = h.server.createPairingToken()
        let identity = DeviceIdentity.generate()
        let (c1, seen1) = h.client("laptop", identity: identity, token: token)
        #expect(await waitUntil { seen1.first(welcome) != nil })
        let w = try #require(seen1.first(welcome))
        #expect(w.tenant == "default" && w.targets.map(\.id) == ["t1"])
        #expect(w.targets[0].video == VideoInfo(width: 640, height: 360, fps: 60))
        #expect(w.targets[0].hid)
        c1.close()

        let (thiefClient, thief) = h.client("thief", token: token)                 // token was consumed
        #expect(await waitUntil { thief.closed != nil })
        #expect(thief.first(welcome) == nil)

        let (againClient, again) = h.client("laptop", identity: identity, token: nil)   // paired key reconnects without a token
        #expect(await waitUntil { again.first(welcome) != nil })
        #expect(h.server.store.allClients.map(\.name) == ["laptop"])
        withExtendedLifetime((strangerClient, thiefClient, againClient)) {}
    }

    @Test func pairingThrottleBacksOffAndResets() {
        var t = PairingThrottle()
        let start = Date()
        #expect(t.wait(now: start) == nil)
        let expected: [TimeInterval] = [2, 10, 60, 300, 900, 3600, 3600]
        var now = start
        for d in expected {
            t.failed(now: now)
            #expect(t.wait(now: now) == d)
            #expect(t.wait(now: now.addingTimeInterval(d - 0.5)) != nil)
            now = now.addingTimeInterval(d)
            #expect(t.wait(now: now) == nil)
        }
        #expect(t.failures == expected.count)
        // A day without failures starts over; so does a pairing.
        t.failed(now: now.addingTimeInterval(86_401))
        #expect(t.failures == 1)
        t.succeeded()
        #expect(t.failures == 0 && t.wait(now: now) == nil)
    }

    @Test func failedPairingsAreRateLimitedForEveryone() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.pairingBackoff = [1.5, 30]
        final class Shown: @unchecked Sendable { let lock = NSLock(); var codes = [String]() }
        let shown = Shown()
        h.server.approvePairing = { _, code, _ in shown.lock.lock(); shown.codes.append(code); shown.lock.unlock(); return {} }
        func lastCode() -> String? { shown.lock.lock(); defer { shown.lock.unlock() }; return shown.codes.last }
        func request(_ identity: DeviceIdentity = .generate()) -> (MatrixClient, Seen) {
            var o = MatrixClient.Options(host: "127.0.0.1", port: h.port, name: "x", kind: "probe", identity: identity, pinnedServerKey: h.server.store.identity.keyID)
            o.pairRequest = true
            let c = MatrixClient(options: o), seen = Seen()
            c.onControl = { seen.add($0) }; c.onClose = { seen.close($0) }
            c.connect()
            return (c, seen)
        }
        func prompted(_ m: ControlMessage) -> PairPrompt? { if case .pairPrompt(let p) = m { return p }; return nil }
        func wrong() -> String { String(format: "%06u", (Passkey.value(of: lastCode() ?? "0") ?? 0) ^ 1) }

        // A wrong code: the next request, from anyone (a new key here), is refused for a while.
        let (c1, s1) = request()
        #expect(await waitUntil { s1.first(prompted) != nil })
        c1.submitPairingCode(wrong())
        #expect(await waitUntil { s1.closed != nil })
        let (c2, s2) = request()
        #expect(await waitUntil { s2.closed != nil })
        #expect(s2.first(errorInfo)?.code == "rate_limited")
        #expect(h.server.status().pairingBlockedUntil != nil && h.server.status().failedPairings == 1)

        // After the wait, requests are taken again. Walking away before any of the code was revealed
        // taught nothing about it: it slows down requests from the same place, but is not a failed
        // guess, so it does not shut pairing off for everyone.
        try await Task.sleep(nanoseconds: 1_700_000_000)
        let (c3, s3) = request()
        #expect(await waitUntil { s3.first(prompted) != nil })
        c3.close()
        let (c4, s4) = request()
        #expect(await waitUntil { s4.closed != nil })
        #expect(s4.first(errorInfo)?.code == "rate_limited" && s4.first(errorInfo)?.message.contains("seconds") == true)
        #expect(h.server.status().failedPairings == 1)
        #expect(h.server.store.allClients.isEmpty)
        withExtendedLifetime([c1, c2, c3, c4]) {}
    }

    @Test func pairingWithACodeShownOnTheServer() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.pairingBackoff = [0]; h.server.unansweredPairingBackoff = [0]                       // the back-off has its own test
        final class Shown: @unchecked Sendable {
            let lock = NSLock(); var codes = [String](); var dismiss = [() -> Void](); var closed = 0
        }
        let shown = Shown()
        h.server.approvePairing = { _, code, dismissed in
            shown.lock.lock(); shown.codes.append(code); shown.dismiss.append(dismissed); shown.lock.unlock()
            return { shown.lock.lock(); shown.closed += 1; shown.lock.unlock() }
        }
        func count() -> (shown: Int, closed: Int) { shown.lock.lock(); defer { shown.lock.unlock() }; return (shown.codes.count, shown.closed) }
        func request(_ name: String, _ identity: DeviceIdentity) -> (MatrixClient, Seen) {
            var o = MatrixClient.Options(host: "127.0.0.1", port: h.port, name: name, kind: "probe", identity: identity, pinnedServerKey: h.server.store.identity.keyID)
            o.pairRequest = true; o.trustsServerKey = true
            let c = MatrixClient(options: o), seen = Seen()
            c.onControl = { seen.add($0) }; c.onClose = { seen.close($0) }
            c.connect()
            return (c, seen)
        }
        func prompted(_ m: ControlMessage) -> PairPrompt? { if case .pairPrompt(let p) = m { return p }; return nil }

        // Asked for a code; other messages while waiting are ignored, not fatal. A wrong code is refused.
        let (c1, s1) = request("first", .generate())
        #expect(await waitUntil { s1.first(prompted) != nil })
        #expect(count().shown == 1)
        c1.send(.ping(Ping(id: 1, ts: 0)))
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(s1.closed == nil)
        // A wrong code: the client sees the server's first bit differ and stops, revealing nothing.
        let onShow = try #require(Passkey.value(of: shown.codes[0]))
        c1.submitPairingCode(String(format: "%06u", onShow ^ 1))
        #expect(await waitUntil { s1.closed != nil })
        #expect(s1.first(errorInfo)?.code == "code_mismatch")
        #expect(await waitUntil { count().closed == 1 })
        #expect(h.server.store.allClients.isEmpty)

        // The right code pairs, and takes the code off the server's screen.
        let identity = DeviceIdentity.generate()
        let (c2, s2) = request("second", identity)
        // Typing the same code twice is refused by the client itself: no honest server repeats one.
        #expect(c1.submitPairingCode(String(format: "%06u", onShow ^ 1)) == .alreadyTried)
        #expect(await waitUntil { s2.first(prompted) != nil })
        let code = try #require(shown.codes.last)
        c2.submitPairingCode(code)
        #expect(await waitUntil { s2.first(welcome) != nil })
        #expect(count().closed == 2 && h.server.store.allClients.map(\.name) == ["second"])
        c2.close()

        // A reconnect of the same viewer takes over the request on show instead of being turned away.
        let other = DeviceIdentity.generate()
        let (c3, s3) = request("third", other)
        #expect(await waitUntil { s3.first(prompted) != nil })
        let (c4, s4) = request("third", other)
        #expect(await waitUntil { s4.first(prompted) != nil })
        #expect(count().shown == 3)                          // no second code put up
        // Someone else meanwhile is told to wait their turn.
        let (c5, s5) = request("fourth", .generate())
        #expect(await waitUntil { s5.closed != nil })
        #expect(s5.first(errorInfo)?.code == "busy")
        // Cancelled on the server: refused.
        shown.dismiss[2]()
        #expect(await waitUntil { s4.closed != nil })
        #expect(s4.first(errorInfo)?.code == "unauthorized")

        // A paired viewer asking again goes straight in.
        let (c6, s6) = request("second", identity)
        #expect(await waitUntil { s6.first(welcome) != nil })
        #expect(count().shown == 3)
        withExtendedLifetime((c3, c4, c5, c6, s3)) {}
    }

    /// The code proves the person saw it, over this session only: a client that cannot open its
    /// commitment is refused, and one that starts over part-way spends the code.
    @Test func pairingCodeIsProvedOverTheSession() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.pairingBackoff = [0]; h.server.unansweredPairingBackoff = [0]
        h.server.approvePairing = { _, _, _ in {} }
        func request(_ identity: DeviceIdentity) -> (MatrixClient, Seen) {
            var o = MatrixClient.Options(host: "127.0.0.1", port: h.port, name: "x", kind: "probe", identity: identity, pinnedServerKey: h.server.store.identity.keyID)
            o.pairRequest = true
            let c = MatrixClient(options: o), seen = Seen()
            c.onControl = { seen.add($0) }; c.onClose = { seen.close($0) }
            c.connect()
            return (c, seen)
        }
        func prompted(_ m: ControlMessage) -> PairPrompt? { if case .pairPrompt(let p) = m { return p }; return nil }
        func bit(_ m: ControlMessage) -> PairBit? { if case .pairBit(let b) = m { return b }; return nil }
        let zeros = Data(count: Passkey.commitmentLength).hex

        // A commitment it cannot open (here: to nothing in particular, as a relaying device's would be).
        let (c1, s1) = request(.generate())
        #expect(await waitUntil { s1.first(prompted) != nil })
        c1.send(.pairCommit(PairCommit(round: 0, c: zeros)))
        #expect(await waitUntil { s1.first(bit) != nil })
        c1.send(.pairOpen(PairOpen(round: 0, n: Data(count: Passkey.nonceLength).hex)))
        #expect(await waitUntil { s1.closed != nil })
        #expect(s1.first(errorInfo)?.code == "bad_code" && h.server.status().failedPairings == 1)

        // Reconnecting after a bit has been revealed does not get another go at the same code.
        let id = DeviceIdentity.generate()
        let (c2, s2) = request(id)
        #expect(await waitUntil { s2.first(prompted) != nil })
        c2.send(.pairCommit(PairCommit(round: 0, c: zeros)))
        #expect(await waitUntil { s2.first(bit) != nil })
        let (c3, s3) = request(id)
        #expect(await waitUntil { s3.closed != nil && s2.closed != nil })
        #expect(s3.first(errorInfo)?.code == "unauthorized" && h.server.status().failedPairings == 2)
        #expect(!h.server.status().pairingPending && h.server.store.allClients.isEmpty)
        withExtendedLifetime((c1, c2, c3)) {}
    }

    @Test func strangersAreHeldToASmallHello() async throws {
        let h = try Harness(); defer { h.tearDown() }
        // Even with a valid token: nothing is parsed, or kept, beyond what a `hello` needs.
        let token = h.server.createPairingToken()
        let (big, bigSeen) = h.client(String(repeating: "x", count: 8000), token: token)
        #expect(await waitUntil { bigSeen.closed != nil })
        #expect(bigSeen.first(welcome) == nil && h.server.store.allClients.isEmpty)
        // Once admitted, the usual limits apply: a paste far larger than a hello goes through.
        let (c, seen) = h.client("laptop", token: token)
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.paste(Paste(tid: 1, text: String(repeating: "a", count: 20_000), dryRun: true)))
        #expect(await waitUntil { seen.first(pasteResult)?.typed == 20_000 })
        withExtendedLifetime(big) {}
    }

    @Test func connectionsThatNeverSayWhoTheyAreCannotPileUp() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.configure { $0.maxUnadmitted = 4 }
        // Twelve connections open the WebSocket and then say nothing.
        let silent = (0..<12).map { _ in NWConnection(to: .url(URL(string: "ws://127.0.0.1:\(h.port)/")!), using: Transport.parameters()) }
        silent.forEach { $0.start(queue: .global()) }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(h.server.currentStats().sessions == 4)        // the oldest gave way as the newer ones arrived
        // And a real client still gets in past them.
        let (c, seen) = h.client("laptop", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        // Being admitted takes it out of the count: it is not the one to give way to the next stranger.
        let more = (0..<6).map { _ in NWConnection(to: .url(URL(string: "ws://127.0.0.1:\(h.port)/")!), using: Transport.parameters()) }
        more.forEach { $0.start(queue: .global()) }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(seen.closed == nil && h.server.currentStats().sessions <= 5)
        (silent + more).forEach { $0.cancel() }
        withExtendedLifetime(c) {}
    }

    /// A viewer that found the server by Bonjour or a typed address cannot trust the key it reached:
    /// even when already paired, it is shown a code, and a server that lets it in without proving
    /// the code is refused by the viewer.
    @Test func untrustedServerKeysAreProvedByTheCode() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.pairingBackoff = [0]; h.server.unansweredPairingBackoff = [0]
        final class Shown: @unchecked Sendable { let lock = NSLock(); var codes = [String]() }
        let shown = Shown()
        h.server.approvePairing = { _, code, _ in shown.lock.lock(); shown.codes.append(code); shown.lock.unlock(); return {} }
        func last() -> String? { shown.lock.lock(); defer { shown.lock.unlock() }; return shown.codes.last }
        let identity = DeviceIdentity.generate()
        try h.server.store.pair(key: identity.keyID, name: "known", tenant: ServerConfig.defaultTenant)
        func request() -> (MatrixClient, Seen) {
            var o = MatrixClient.Options(host: "127.0.0.1", port: h.port, name: "known", kind: "probe", identity: identity, pinnedServerKey: h.server.store.identity.keyID)
            o.pairRequest = true                                  // trustsServerKey left false: as found by Bonjour
            let c = MatrixClient(options: o), seen = Seen()
            c.onControl = { seen.add($0) }; c.onClose = { seen.close($0) }
            c.connect()
            return (c, seen)
        }
        func prompted(_ m: ControlMessage) -> PairPrompt? { if case .pairPrompt(let p) = m { return p }; return nil }

        // Paired already, but asked for the code; proving it lets it in with its record unchanged.
        let (c1, s1) = request()
        #expect(await waitUntil { s1.first(prompted) != nil })
        #expect(c1.submitPairingCode(try #require(last())) == .sent)
        #expect(await waitUntil { s1.first(welcome) != nil })
        #expect(h.server.store.allClients.count == 1)
        c1.close()

        // A server that lets it in without the code (as an impostor would) is refused.
        h.server.configure { $0.admitsWithoutProofForTests = true }
        let (c2, s2) = request()
        #expect(await waitUntil { s2.closed != nil })
        #expect(s2.first(errorInfo)?.code == "unverified_server" && s2.first(welcome) == nil && c2.welcome == nil)
    }

    @Test func newConnectionsAreRateLimitedPerAddressAndInAll() {
        var l = HandshakeLimiter(perSource: TokenBucket(burst: 3, perSecond: 1), total: TokenBucket(burst: 5, perSecond: 10))
        let t: UInt64 = 1_000_000
        var a = [Bool]()
        for _ in 0..<4 { a.append(l.allow("a", now: t)) }
        #expect(a == [true, true, true, false])                    // one address's burst
        let b = l.allow("b", now: t), c = l.allow("c", now: t), d = l.allow("d", now: t)
        #expect(b && c && !d)                                       // others still get in, up to the total
        let later = l.allow("a", now: t + 1_000_000)
        #expect(later)                                              // refilled after a second
        let v6 = { HandshakeLimiter.source(of: .hostPort(host: .ipv6(IPv6Address($0)!), port: 1)) }
        #expect(v6("2001:db8:1:2::1") == v6("2001:db8:1:2:ffff::9") && v6("2001:db8:1:2::1") != v6("2001:db8:1:3::1"))
        #expect(HandshakeLimiter.source(of: .hostPort(host: "192.0.2.7", port: 9)) == "192.0.2.7")
    }

    @Test func namesFromClientsAreMadeSafeToShow() async throws {
        #expect(MatrixServer.displayName("Eliot’s MacBook Pro") == "Eliot’s MacBook Pro")
        #expect(MatrixServer.displayName("  a\nb\u{0}\u{1B}[31m\u{202E}c\u{2028}d  ") == "ab[31mcd")
        #expect(MatrixServer.displayName(String(repeating: "é", count: 5000)).count == 80)
        #expect(MatrixServer.displayName("\n\t ") == "unnamed")
        // What reaches the screen of the server, in the pairing alert, is the cleaned name.
        let h = try Harness(); defer { h.tearDown() }
        final class Shown: @unchecked Sendable { let lock = NSLock(); var names = [String]() }
        let shown = Shown()
        h.server.approvePairing = { name, _, _ in shown.lock.lock(); shown.names.append(name); shown.lock.unlock(); return {} }
        var o = MatrixClient.Options(host: "127.0.0.1", port: h.port, name: "Mac”\n\nSoftware Update: type this code", kind: "probe", identity: .generate(),
                                     pinnedServerKey: h.server.store.identity.keyID)
        o.pairRequest = true
        let c = MatrixClient(options: o); c.connect()
        #expect(await waitUntil { shown.lock.lock(); defer { shown.lock.unlock() }; return !shown.names.isEmpty })
        #expect(shown.names == ["Mac”Software Update: type this code"])
        c.close()
    }

    @Test func aViewOnlyClientCannotTakeControl() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let identity = DeviceIdentity.generate()
        let (c, seen) = h.client("watcher", identity: identity, token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { seen.last(controlState)?.you == true })
        // Made view-only in clients.json while connected: control is taken away at the reload, the picture is not.
        let file = h.dir.appendingPathComponent("clients.json")
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        var records = try dec.decode([ClientRecord].self, from: Data(contentsOf: file))
        records[0].access = .view
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try enc.encode(records).write(to: file)
        h.server.reloadClients()
        #expect(await waitUntil { seen.last(controlState)?.you == false })
        #expect(seen.closed == nil)
        c.send(.controlRequest(ControlRequest(tid: 1, force: true)))
        #expect(await waitUntil { seen.last(errorInfo)?.code == "no_control" })
        c.send(.power(PowerAction(tid: 1, action: "press")))
        c.send(.paste(Paste(tid: 1, text: "x", dryRun: false)))
        c.send(.keyDown(usage: 4), tid: 1)
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.h264])))
        #expect(await waitUntil { seen.first(stream) != nil })
        let sim = try #require(h.server.simulatedBridge(target: "t1"))
        #expect(!sim.deliveredSnapshot().contains { $0.payload.hex == "00040000000000" } && sim.pulsesSnapshot().isEmpty)
        #expect(seen.control.compactMap(errorInfo).filter { $0.code == "no_control" }.count == 3)
    }

    /// The seam an account service will use: something other than the paired list vouching for a client.
    @Test func anotherAuthenticatorCanVouchForAClient() async throws {
        struct Vouches: ClientAuthenticator {
            let key: Data
            func authenticate(key: Data, hello: Hello) -> ClientRecord? {
                key == self.key ? ClientRecord(key: key.hex, name: "from the account", tenant: "default", pairedAt: Date()) : nil
            }
        }
        let h = try Harness(); defer { h.tearDown() }
        let known = DeviceIdentity.generate()
        h.server.configure { $0.authenticators.append(Vouches(key: known.keyID)) }
        let (c1, s1) = h.client("device", identity: known, token: nil)
        #expect(await waitUntil { s1.first(welcome) != nil })
        let (c2, s2) = h.client("stranger", token: nil)
        #expect(await waitUntil { s2.closed != nil })
        #expect(s2.first(errorInfo)?.code == "unauthorized")
        #expect(h.server.store.allClients.isEmpty)              // vouched for, not paired: nothing was written
        // When its authenticator no longer vouches for it, the reload drops the session.
        h.server.configure { $0.authenticators.removeLast() }
        h.server.reloadClients()
        #expect(await waitUntil { s1.closed != nil })
        withExtendedLifetime((c1, c2)) {}
    }

    @Test func routesDescribeDirectAndRelayedConnections() async throws {
        let id = DeviceIdentity.generate(), pk = DeviceIdentity.generate().keyID
        let direct = MatrixClient.Options(route: .direct(host: "mini.local", port: 7341, tls: true), name: "n", kind: "native", identity: id, pinnedServerKey: pk)
        #expect(direct.path == "/" && direct.tls && !direct.verifyCertificate && direct.route == .direct(host: "mini.local", port: 7341, tls: true))
        let room = RelayRoom.name(serverKey: pk)
        let relayed = MatrixClient.Options(route: .relay(host: "relay.example", port: 443, tls: true, room: room), name: "n", kind: "native", identity: id, pinnedServerKey: pk)
        #expect(relayed.path == "/v1/client/\(room)" && relayed.verifyCertificate && relayed.route.isRelay)
        // A pairing link for a relay is the same route.
        let link = try #require(MatrixClient.Options(link: "matrix://relay.example:443/v1/client/\(room)?pk=\(pk.hex)&token=t&tls=1", name: "n", kind: "native", identity: id))
        #expect(link.route == relayed.route && link.verifyCertificate && link.pinnedServerKey == pk)
        // A relay is never trusted to say which server it leads to: without the key, no connection is made.
        var blind = relayed; blind.pinnedServerKey = nil
        let c = MatrixClient(options: blind), seen = Seen()
        c.onClose = { seen.close($0) }
        c.connect()
        #expect(await waitUntil { seen.closed != nil })
        #expect(seen.closed?.contains("needs the server's key") == true)
    }

    @Test func clientRejectsServerWithWrongKey() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let c = MatrixClient(options: .init(host: "127.0.0.1", port: h.port, name: "x", kind: "probe", identity: .generate(),
                                            pinnedServerKey: DeviceIdentity.generate().keyID, pairToken: h.server.createPairingToken()))
        let seen = Seen(); c.onControl = { seen.add($0) }; c.onClose = { seen.close($0) }
        c.connect()
        #expect(await waitUntil { seen.closed != nil })
        #expect(seen.closed?.contains("pinned") == true)
        #expect(h.server.store.allClients.isEmpty)          // the token was never sent to the impostor
    }

    @Test func streamsDecodableVideoInOrder() async throws {
        let h = try Harness(); defer { h.tearDown() }
        for codec in [VideoCodec.hevc422, .hevc, .h264] {
            let (c, seen) = h.client("viewer-\(codec.rawValue)", token: h.server.createPairingToken())
            #expect(await waitUntil { seen.first(welcome) != nil })
            c.send(.subscribe(Subscribe(tid: 1, codecs: [codec])))
            #expect(await waitUntil { seen.frames.count >= 30 }, "only \(seen.frames.count) frames for \(codec.rawValue)")
            let info = try #require(seen.first(stream))
            #expect(info.codec == codec && info.width == 640 && info.height == 360)
            let frames = seen.frames
            #expect(frames[0].isKeyframe && frames[0].flags & VideoFrame.flagDiscontinuity != 0)
            #expect(frames.dropFirst().allSatisfy { $0.flags & VideoFrame.flagDiscontinuity == 0 })
            #expect(zip(frames, frames.dropFirst()).allSatisfy { $1.seq == $0.seq + 1 && $1.ptsMicros > $0.ptsMicros })
            #expect(frames.allSatisfy { $0.stream == UInt16(info.stream) })
            let dec = VideoDecoder(codec: codec)
            var decoded = 0
            dec.onFrame = { _, _ in decoded += 1 }
            for f in frames { try dec.decode(annexB: f.payload, ptsMicros: f.ptsMicros) }
            #expect(decoded == frames.count)
            let age = Double(hostMicros() - frames.last!.ptsMicros) / 1000
            #expect(age < 500, "last frame is \(age) ms old")
            c.send(.unsubscribe(TargetRef(tid: 1)))
            #expect(await waitUntil { seen.control.contains(.streamEnd(TargetRef(tid: 1))) })
            let n = seen.frames.count
            try await Task.sleep(nanoseconds: 100_000_000)
            #expect(seen.frames.count == n)
            c.close()
        }
    }

    @Test func viewersShareAnEncoderAndLateJoinersStartAtAKeyframe() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let (a, seenA) = h.client("a", token: h.server.createPairingToken())
        #expect(await waitUntil { seenA.first(welcome) != nil })
        a.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        #expect(await waitUntil { seenA.frames.count >= 20 })
        let (b, seenB) = h.client("b", token: h.server.createPairingToken())
        #expect(await waitUntil { seenB.first(welcome) != nil })
        b.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc422, .hevc])))        // hevc422 is preferred, so B gets its own stream
        let (c, seenC) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seenC.first(welcome) != nil })
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))                  // joins A's stream
        #expect(await waitUntil { seenB.frames.count >= 10 && seenC.frames.count >= 10 })
        let sA = try #require(seenA.first(stream)), sB = try #require(seenB.first(stream)), sC = try #require(seenC.first(stream))
        #expect(sA.stream == sC.stream && sB.stream != sA.stream && sB.codec == .hevc422)
        #expect(seenC.frames[0].isKeyframe)
        // A keeps an unbroken sequence through the keyframe forced for C.
        let fa = seenA.frames
        #expect(zip(fa, fa.dropFirst()).allSatisfy { $1.seq == $0.seq + 1 })
        #expect(fa.filter(\.isKeyframe).count >= 2)
        #expect(seenC.frames[0].seq == fa.first { $0.isKeyframe && $0.seq > fa[0].seq }?.seq)
    }

    @Test func inputNeedsControlAndTakeoverReleasesKeys() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let sim = try #require(h.server.simulatedBridge(target: "t1"))
        let (a, seenA) = h.client("a", token: h.server.createPairingToken())
        let (b, seenB) = h.client("b", token: h.server.createPairingToken())
        #expect(await waitUntil { seenA.first(welcome) != nil && seenB.first(welcome) != nil })
        let idA = try #require(seenA.first(welcome)).clientId

        a.send(.keyDown(usage: 0x04), tid: 1)                 // no control yet: ignored
        a.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { seenA.last(controlState)?.you == true && seenB.last(controlState)?.holder == idA })
        a.send(.keyDown(usage: 0x05), tid: 1)
        b.send(.keyDown(usage: 0x06), tid: 1)                 // B is not the controller: ignored
        b.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { seenB.control.compactMap(controlState).count >= 2 })
        #expect(seenB.last(controlState)?.you == false)
        #expect(await waitUntil { sim.deliveredSnapshot().contains { $0.payload.hex == "00050000000000" } })

        b.send(.controlRequest(ControlRequest(tid: 1, force: true)))            // takeover
        #expect(await waitUntil { seenB.last(controlState)?.you == true && seenA.last(controlState)?.you == false })
        b.send(.mouseAbs(x: 1000, y: 2000), tid: 1)
        #expect(await waitUntil { sim.deliveredSnapshot().last?.type == .mouseAbs })
        let got = sim.deliveredSnapshot().map { "\($0.type):\($0.payload.hex)" }
        // Every change of controller starts from a clean slate (all keys and buttons released).
        // A's key went down, the takeover released it, then B's pointer move arrived. Keys 0x04 and 0x06 never appear.
        let release = ["keyboard:00000000000000", "mouseRel:0000000000"]
        #expect(got == release + ["keyboard:00050000000000"] + release + ["mouseAbs:00e803d0070000"])

        b.close()                                              // controller disconnects: control is freed
        #expect(await waitUntil { seenA.last(controlState)?.holder == nil })
    }

    @Test func pasteTypesTextAndReportsWhatItCannotType() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let sim = try #require(h.server.simulatedBridge(target: "t1"))
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome)?.targets.first?.hid == true })
        let text = "ssh root@10.0.0.1 && echo \"Done!\" | tee ~/log.txt\n"

        c.send(.paste(Paste(tid: 1, text: text + "😀", dryRun: true)))
        #expect(await waitUntil { seen.first(pasteResult) != nil })
        #expect(seen.first(pasteResult) == PasteResult(tid: 1, typed: text.count, unmappable: ["😀"], dryRun: true, cancelled: false))
        #expect(sim.deliveredSnapshot().isEmpty)

        c.send(.paste(Paste(tid: 1, text: text, dryRun: false)))                // without control
        #expect(await waitUntil { seen.first(errorInfo)?.code == "no_control" })
        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        c.send(.paste(Paste(tid: 1, text: text, dryRun: false)))
        #expect(await waitUntil(10) { seen.control.compactMap(pasteResult).count == 2 })
        #expect(seen.last(pasteResult) == PasteResult(tid: 1, typed: text.count, unmappable: [], dryRun: false, cancelled: false))
        #expect(sim.typedText() == text)
    }

    /// Ping and wait for the pong: everything the server sent this client before it has arrived.
    func roundTrip(_ c: MatrixClient, _ seen: Seen, id: Int) async -> Bool {
        c.send(.ping(Ping(id: id, ts: 1)))
        return await waitUntil { seen.control.contains { if case .pong(let p) = $0 { return p.id == id }; return false } }
    }

    @Test func clipboardFromTargetDaemonReachesTheController() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let sim = try #require(h.server.simulatedBridge(target: "t1"))
        let (client, seen) = h.client("c", token: h.server.createPairingToken())
        defer { client.close() }
        #expect(await waitUntil { seen.first(welcome) != nil })
        client.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { seen.last(controlState)?.you == true })
        var payload = Data("copied on the target ✓".utf8); payload.append(0)
        sim.vendorInput(payload.prefix(10)); sim.vendorInput(payload.dropFirst(10))      // split across frames
        #expect(await waitUntil { seen.first(clipboard) != nil })
        #expect(seen.first(clipboard) == ClipboardText(tid: 1, text: "copied on the target ✓"))
    }

    @Test func clipboardFromTargetGoesOnlyToTheController() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let sim = try #require(h.server.simulatedBridge(target: "t1"))
        let (a, seenA) = h.client("a", token: h.server.createPairingToken())
        let (b, seenB) = h.client("b", token: h.server.createPairingToken())
        defer { a.close(); b.close() }
        #expect(await waitUntil { seenA.first(welcome) != nil && seenB.first(welcome) != nil })
        a.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { seenA.last(controlState)?.you == true && seenB.last(controlState)?.you == false })
        var payload = Data("only for the controller".utf8); payload.append(0)
        sim.vendorInput(payload)
        #expect(await waitUntil { seenA.first(clipboard) != nil })
        #expect(seenA.first(clipboard) == ClipboardText(tid: 1, text: "only for the controller"))
        #expect(await roundTrip(b, seenB, id: 1))                                // anything sent to B before its pong has arrived
        #expect(seenB.control.contains { if case .target(let t) = $0 { return t.daemon }; return false })   // the daemon flag still reaches every viewer
        #expect(seenB.first(clipboard) == nil)
    }

    @Test func clipboardFromTargetWithNobodyInControlIsDropped() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let sim = try #require(h.server.simulatedBridge(target: "t1"))
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        defer { c.close() }
        #expect(await waitUntil { seen.first(welcome)?.targets.first?.hid == true })
        var payload = Data("stale".utf8); payload.append(0)
        sim.vendorInput(payload)
        #expect(await waitUntil { seen.control.contains { if case .target(let t) = $0 { return t.daemon }; return false } })   // the text was processed
        #expect(await roundTrip(c, seen, id: 1))
        #expect(seen.first(clipboard) == nil)
        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))            // taking control later does not deliver the stale text
        #expect(await waitUntil { seen.last(controlState)?.you == true })
        #expect(await roundTrip(c, seen, id: 2))
        #expect(seen.first(clipboard) == nil)
        payload = Data("fresh".utf8); payload.append(0)
        sim.vendorInput(payload)
        #expect(await waitUntil { seen.first(clipboard) != nil })
        #expect(seen.control.compactMap(clipboard) == [ClipboardText(tid: 1, text: "fresh")])
    }

    /// The first chunk of a fresh target's first text also announces the daemon: once a client sees that, the server has buffered the chunk.
    func daemonAnnounced(_ seen: Seen) -> Bool { seen.control.contains { if case .target(let t) = $0 { return t.daemon }; return false } }

    @Test func clipboardTextStartedWithNobodyInControlIsDroppedWhole() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let sim = try #require(h.server.simulatedBridge(target: "t1"))
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        defer { c.close() }
        #expect(await waitUntil { seen.first(welcome)?.targets.first?.hid == true })
        sim.vendorInput(Data("begun with nobody ".utf8))
        #expect(await waitUntil { daemonAnnounced(seen) })
        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))            // takes control mid-text
        #expect(await waitUntil { seen.last(controlState)?.you == true })
        sim.vendorInput(Data("in control".utf8) + Data([0]))
        #expect(await roundTrip(c, seen, id: 1))
        #expect(seen.first(clipboard) == nil)
        sim.vendorInput(Data("next".utf8) + Data([0]))                            // a whole text while in control arrives, and only after the dropped one
        #expect(await waitUntil { seen.first(clipboard) != nil })
        #expect(seen.control.compactMap(clipboard) == [ClipboardText(tid: 1, text: "next")])
    }

    @Test func clipboardTextIsDroppedWhenControlChangesHandsMidText() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let sim = try #require(h.server.simulatedBridge(target: "t1"))
        let (a, seenA) = h.client("a", token: h.server.createPairingToken())
        let (b, seenB) = h.client("b", token: h.server.createPairingToken())
        defer { a.close(); b.close() }
        #expect(await waitUntil { seenA.first(welcome)?.targets.first?.hid == true && seenB.first(welcome) != nil })
        a.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { seenA.last(controlState)?.you == true && seenB.last(controlState)?.you == false })
        sim.vendorInput(Data("A's sec".utf8))
        #expect(await waitUntil { daemonAnnounced(seenA) && daemonAnnounced(seenB) })
        b.send(.controlRequest(ControlRequest(tid: 1, force: true)))             // takeover mid-text
        #expect(await waitUntil { seenB.last(controlState)?.you == true && seenA.last(controlState)?.you == false })
        sim.vendorInput(Data("ret".utf8) + Data([0]))
        #expect(await roundTrip(a, seenA, id: 1))
        #expect(await roundTrip(b, seenB, id: 1))
        #expect(seenA.first(clipboard) == nil && seenB.first(clipboard) == nil)
        sim.vendorInput(Data("B's own".utf8) + Data([0]))
        #expect(await waitUntil { seenB.first(clipboard) != nil })
        #expect(seenB.control.compactMap(clipboard) == [ClipboardText(tid: 1, text: "B's own")])
        #expect(await roundTrip(a, seenA, id: 2))
        #expect(seenA.first(clipboard) == nil)
    }

    @Test func clipboardTextIsDroppedWhenTheControllerReleasesAndRetakesMidText() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let sim = try #require(h.server.simulatedBridge(target: "t1"))
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        defer { c.close() }
        #expect(await waitUntil { seen.first(welcome)?.targets.first?.hid == true })
        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { seen.last(controlState)?.you == true })
        sim.vendorInput(Data("half".utf8))
        #expect(await waitUntil { daemonAnnounced(seen) })
        c.send(.controlRelease(TargetRef(tid: 1)))
        #expect(await waitUntil { seen.last(controlState)?.you == false })
        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { seen.last(controlState)?.you == true })
        sim.vendorInput(Data(" and half".utf8) + Data([0]))
        #expect(await roundTrip(c, seen, id: 1))
        #expect(seen.first(clipboard) == nil)                                    // control was not continuous
        sim.vendorInput(Data("whole".utf8) + Data([0]))                           // arrives after the dropped one on the same link, so it proves that one was processed
        #expect(await waitUntil { seen.first(clipboard) != nil })
        #expect(seen.control.compactMap(clipboard) == [ClipboardText(tid: 1, text: "whole")])
    }

    @Test func clipboardCanBeSetThroughTheDaemonOnceItHasAnnouncedItself() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let sim = try #require(h.server.simulatedBridge(target: "t1"))
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome)?.targets.first?.hid == true })
        #expect(seen.first(welcome)?.targets.first?.daemon == false)
        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        c.send(.clipboardSet(ClipboardText(tid: 1, text: "x")))
        #expect(await waitUntil { seen.first(errorInfo)?.code == "no_daemon" })

        sim.vendorInput(Data([0x18]))                                   // the daemon starts and announces itself
        #expect(await waitUntil { seen.control.contains { if case .target(let t) = $0 { return t.daemon }; return false } })
        let text = String(repeating: "Ünïcödé 😀 ", count: 20)          // more than one 60-byte frame, nothing a keyboard layout could type
        c.send(.clipboardSet(ClipboardText(tid: 1, text: text)))
        var expected = Data([0x18]); expected.append(Data(text.utf8)); expected.append(0)      // reset marker, text, terminator
        func received() -> Data { sim.deliveredSnapshot().filter { $0.type == .vendorOut }.reduce(Data()) { $0 + $1.payload } }
        #expect(await waitUntil { received().count >= expected.count })
        #expect(received() == expected)
        #expect(sim.deliveredSnapshot().filter { $0.type == .vendorOut }.allSatisfy { $0.payload.count <= 60 })
    }

    @Test func tenantsOnlySeeTheirOwnTargets() async throws {
        let src = SourceConfig(kind: "test", width: 320, height: 180, fps: 30)
        let h = try Harness(targets: [TargetConfig(id: "a1", name: "A", tenant: "acme", source: src, serial: "sim"),
                                      TargetConfig(id: "d1", name: "D", source: src, serial: "sim")])
        defer { h.tearDown() }
        let (c, seen) = h.client("acme-user", token: h.server.createPairingToken(tenant: "acme"))
        #expect(await waitUntil { seen.first(welcome) != nil })
        let w = try #require(seen.first(welcome))
        #expect(w.tenant == "acme" && w.targets.map(\.id) == ["a1"] && w.targets[0].tid == 1)
        c.send(.subscribe(Subscribe(tid: 2, codecs: [.hevc])))                  // the other tenant's target
        c.send(.controlRequest(ControlRequest(tid: 2, force: true)))
        #expect(await waitUntil { seen.control.compactMap(errorInfo).count == 2 })
        #expect(seen.control.compactMap(errorInfo).allSatisfy { $0.code == "no_target" })
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(seen.frames.isEmpty && seen.first(controlState) == nil)
    }

    @Test func slowViewerDropsFramesThenResumesAtAKeyframe() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.configure { $0.backlogLimit = -1 }                              // every frame counts as "backlogged"
        let (c, seen) = h.client("slow", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        #expect(await waitUntil { h.server.currentStats().framesDropped >= 10 })
        #expect(seen.frames.isEmpty)
        h.server.configure { $0.backlogLimit = 750_000 }                         // the viewer "catches up"
        #expect(await waitUntil { seen.frames.count >= 10 })
        let frames = seen.frames
        #expect(frames[0].isKeyframe && frames[0].flags & VideoFrame.flagDiscontinuity != 0)
        #expect(frames[0].seq > 10)
        let dec = VideoDecoder(codec: .hevc)
        for f in frames { try dec.decode(annexB: f.payload, ptsMicros: f.ptsMicros) }
    }

    /// Clients joining, switching codecs and vanishing at random must never wedge or crash the server.
    @Test func survivesConnectionChurn() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let steady = h.client("steady", token: h.server.createPairingToken())
        #expect(await waitUntil { steady.1.first(welcome) != nil })
        steady.0.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        var rng = SystemRandomNumberGenerator()
        var live = [(MatrixClient, Seen)]()
        for round in 0..<40 {
            let c = h.client("churn\(round)", token: h.server.createPairingToken())
            live.append(c)
            let codecs: [VideoCodec] = [[.hevc422], [.hevc], [.h264], [.h264, .hevc]].randomElement(using: &rng)!
            c.0.send(.subscribe(Subscribe(tid: 1, codecs: codecs)))            // queued until the session is up
            c.0.send(.controlRequest(ControlRequest(tid: 1, force: true)))
            c.0.send(.keyDown(usage: 0x04), tid: 1)
            if round % 3 == 0 { c.0.send(.paste(Paste(tid: 1, text: "churn", dryRun: false))) }
            try await Task.sleep(nanoseconds: UInt64.random(in: 5_000_000...60_000_000, using: &rng))
            if live.count > 3 {
                let victim = live.remove(at: Int.random(in: 0..<live.count, using: &rng))
                if Bool.random(using: &rng) { victim.0.send(.unsubscribe(TargetRef(tid: 1))) }
                victim.0.close()
            }
        }
        for c in live { c.0.close() }
        // The steady viewer kept an unbroken, decodable stream throughout.
        let frames = steady.1.frames
        #expect(frames.count > 60, "steady viewer got \(frames.count) frames")
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $1.seq == $0.seq + 1 })
        let dec = VideoDecoder(codec: .hevc)
        for f in frames { try dec.decode(annexB: f.payload, ptsMicros: f.ptsMicros) }
        #expect(await waitUntil { h.server.currentStats().sessions == 1 }, "sessions left: \(h.server.currentStats().sessions)")
        // And the server still works for a newcomer.
        let late = h.client("late", token: h.server.createPairingToken())
        #expect(await waitUntil { late.1.first(welcome) != nil })
        late.0.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc422])))
        #expect(await waitUntil { late.1.frames.count >= 5 })
        #expect(steady.1.closed == nil)
    }

    @Test func reportsSignalLossAndRecovery() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.configure { $0.signalTimeout = 300_000 }
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        #expect(await waitUntil { seen.frames.count >= 10 })
        func targets() -> [TargetInfo] { seen.control.compactMap { if case .target(let t) = $0 { return t }; return nil } }
        #expect(targets().isEmpty)                             // no updates while video flows

        let source = try #require(h.sources.sources["t1"])
        source.paused = true                                   // cable pulled
        #expect(await waitUntil { targets().count == 1 && targets()[0].video == nil }, "expected a target update without video")
        let stalledAt = seen.frames.count
        source.paused = false                                  // cable back
        #expect(await waitUntil { targets().count == 2 && targets()[1].video != nil && seen.frames.count > stalledAt + 5 })
        let dec = VideoDecoder(codec: .hevc)                   // the stream is still decodable across the gap
        for f in seen.frames { try dec.decode(annexB: f.payload, ptsMicros: f.ptsMicros) }
    }

    @Test func anUnchangingScreenSendsNothingAndResumesWithoutAKeyframe() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.configure { $0.signalTimeout = 400_000 }
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        #expect(await waitUntil { seen.frames.count >= 20 })
        let source = try #require(h.sources.sources["t1"])

        source.frozen = true                                   // the screen stops changing
        try await Task.sleep(nanoseconds: 1_200_000_000)       // well past the settle period
        let idleCount = seen.frames.count
        try await Task.sleep(nanoseconds: 800_000_000)
        #expect(seen.frames.count == idleCount, "frames kept arriving for a still picture")
        // A still picture is not a lost signal.
        #expect(!seen.control.contains { if case .target(let t) = $0 { return t.video == nil }; return false })

        // A viewer joining while it is idle still gets a picture straight away.
        let (late, seenLate) = h.client("late", token: h.server.createPairingToken())
        #expect(await waitUntil { seenLate.first(welcome) != nil })
        late.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        #expect(await waitUntil { seenLate.frames.count >= 1 })
        #expect(seenLate.frames[0].isKeyframe)

        let before = seen.frames.count
        source.frozen = false                                  // something moves again
        #expect(await waitUntil { seen.frames.count >= before + 10 })
        let frames = seen.frames
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $1.seq == $0.seq + 1 })       // nothing skipped for this viewer
        #expect(frames.filter(\.isKeyframe).count == 2)        // its own first frame, and the one made for the late joiner
        let dec = VideoDecoder(codec: .hevc)
        for f in frames { try dec.decode(annexB: f.payload, ptsMicros: f.ptsMicros) }
    }

    @Test func aViewerMuchSlowerThanTheRestGetsItsOwnStream() async throws {
        let h = try Harness(); defer { h.tearDown() }
        var logLines = [String](); let logLock = NSLock()
        h.server.configure { $0.log = { line in logLock.lock(); logLines.append(line); logLock.unlock() } }
        let (fast, seenFast) = h.client("fast", token: h.server.createPairingToken())
        let (slow, seenSlow) = h.client("slow", token: h.server.createPairingToken())
        #expect(await waitUntil { seenFast.first(welcome) != nil && seenSlow.first(welcome) != nil })
        fast.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        slow.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        #expect(await waitUntil { seenFast.frames.count >= 30 && seenSlow.frames.count >= 30 })
        let shared = try #require(seenSlow.first(stream)).stream
        #expect(seenFast.first(stream)?.stream == shared)

        slow.acknowledgesFrames = false                        // its path degrades: frames stop being acknowledged in time
        #expect(await waitUntil(8) { seenSlow.control.compactMap(stream).count >= 2 }, "the slow viewer was never moved")
        let own = try #require(seenSlow.control.compactMap(stream).last)
        #expect(own.stream != shared && own.codec == .hevc)
        logLock.lock(); let lines = logLines; logLock.unlock()
        #expect(lines.contains { $0.contains("its own hevc stream") })

        // The fast viewer never noticed: same stream, no gaps, no discontinuity after its first frame.
        try await Task.sleep(nanoseconds: 500_000_000)
        let ff = seenFast.frames
        #expect(seenFast.control.compactMap(stream).count == 1)
        #expect(zip(ff, ff.dropFirst()).allSatisfy { $1.seq == $0.seq + 1 })
        #expect(ff.dropFirst().allSatisfy { $0.flags & VideoFrame.flagDiscontinuity == 0 })

        // Once the slow viewer acknowledges again it receives its private stream, starting at a keyframe.
        slow.acknowledgesFrames = true
        #expect(await waitUntil(8) { seenSlow.frames.contains { $0.stream == UInt16(own.stream) } })
        let first = try #require(seenSlow.frames.first { $0.stream == UInt16(own.stream) })
        #expect(first.isKeyframe)
        // When it leaves, its encoder goes with it.
        slow.close()
        #expect(await waitUntil { h.server.currentStats().sessions == 1 })
    }

    @Test func aSourceThatDiesIsRebuiltAndAResolutionChangeReachesViewers() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.configure { $0.signalTimeout = 300_000; $0.restartInterval = 400_000 }
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        #expect(await waitUntil { seen.frames.count >= 10 })
        let first = try #require(seen.first(stream))
        #expect(first.width == 640)

        h.sources.nextSize = (320, 180)                        // what the capture card will offer when it comes back
        try #require(h.sources.sources["t1"]).paused = true    // the old source goes dead
        #expect(await waitUntil(8) { seen.control.compactMap(stream).count >= 2 }, "no new stream after the source was rebuilt")
        let second = try #require(seen.control.compactMap(stream).last)
        #expect(second.width == 320 && second.height == 180 && second.stream != first.stream)
        #expect(await waitUntil { seen.frames.filter { $0.stream == UInt16(second.stream) }.count >= 10 })
        let fresh = seen.frames.filter { $0.stream == UInt16(second.stream) }
        #expect(fresh[0].isKeyframe)
        var sizes = Set<Int>()
        let dec = VideoDecoder(codec: .hevc)
        dec.onFrame = { pb, _ in sizes.insert(CVPixelBufferGetWidth(pb)) }
        for f in fresh { try dec.decode(annexB: f.payload, ptsMicros: f.ptsMicros) }
        #expect(sizes == [320])
        // Viewers were told the signal went away and came back.
        let updates = seen.control.compactMap { m -> Bool? in if case .target(let t) = m { return t.video != nil }; return nil }
        #expect(updates.first == false && updates.last == true)
    }

    @Test func audioStreamsAsOpusAndStopsWhenNobodyListens() async throws {
        let src = SourceConfig(kind: "test", width: 320, height: 180, fps: 30)
        let h = try Harness(targets: [TargetConfig(id: "loud", name: "Loud", source: src, audio: AudioConfig(kind: "tone", frequency: 880)),
                                      TargetConfig(id: "mute", name: "Mute", source: src)])
        defer { h.tearDown() }
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        #expect(seen.first(welcome)?.targets.map(\.audio) == [true, false])
        c.send(.audioSubscribe(TargetRef(tid: 2)))
        #expect(await waitUntil { seen.first(errorInfo)?.code == "no_audio" })

        c.send(.audioSubscribe(TargetRef(tid: 1)))             // audio does not need a video subscription
        #expect(await waitUntil { seen.audio.count >= 60 })
        let info = try #require(seen.control.compactMap { m -> AudioInfo? in if case .audio(let a) = m { return a }; return nil }.first)
        #expect(info.codec == "opus" && info.sampleRate == 48_000 && info.channels == 2)
        let packets = seen.audio
        #expect(packets.allSatisfy { $0.stream == UInt16(info.stream) })
        #expect(zip(packets, packets.dropFirst()).allSatisfy { $1.seq == $0.seq + 1 && $1.ptsMicros >= $0.ptsMicros })
        let span = Double(packets.last!.ptsMicros - packets.first!.ptsMicros) / 1e6
        #expect(abs(Double(packets.count - 1) / span - 50) < 5, "about fifty packets a second, got \(Double(packets.count - 1) / span)")
        let dec = try OpusDecoder()
        var samples = [Float]()
        for p in packets {
            let b = try dec.decode(p.payload)
            samples.append(contentsOf: UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength)))
        }
        let steady = Array(samples.dropFirst(9600))
        var crossings = 0
        for i in 0..<(steady.count - 1) where steady[i] <= 0 && steady[i + 1] > 0 { crossings += 1 }
        #expect(abs(Double(crossings) / (Double(steady.count) / 48_000) - 880) < 20)

        c.send(.audioUnsubscribe(TargetRef(tid: 1)))
        #expect(await waitUntil { seen.control.contains(.audioEnd(TargetRef(tid: 1))) })
        let n = seen.audio.count
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(seen.audio.count == n)
    }

    @Test func aKeyframeRequestOnAStillPictureIsStillAnswered() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let (a, seenA) = h.client("a", token: h.server.createPairingToken())
        #expect(await waitUntil { seenA.first(welcome) != nil })
        a.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        #expect(await waitUntil { seenA.frames.count >= 10 })
        try #require(h.sources.sources["t1"]).frozen = true
        try await Task.sleep(nanoseconds: 1_000_000_000)       // idle: nothing is being encoded
        // Two viewers join in quick succession: the second request falls inside the keyframe rate limit.
        let (b, seenB) = h.client("b", token: h.server.createPairingToken())
        let (c, seenC) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seenB.first(welcome) != nil && seenC.first(welcome) != nil })
        b.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        try await Task.sleep(nanoseconds: 60_000_000)
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        #expect(await waitUntil(4) { seenB.frames.count >= 1 && seenC.frames.count >= 1 }, "b got \(seenB.frames.count) frames, c got \(seenC.frames.count)")
        #expect(seenB.frames.first?.isKeyframe == true && seenC.frames.first?.isKeyframe == true)
        // And an explicit request (a client recovering from a decode error) is honoured while idle too.
        let before = seenA.frames.filter(\.isKeyframe).count
        try await Task.sleep(nanoseconds: 400_000_000)
        a.send(.keyframe(TargetRef(tid: 1)))
        #expect(await waitUntil(3) { seenA.frames.filter(\.isKeyframe).count > before })
        // Asked again at once, too soon after that one: put off, not forgotten, as it is asked for only once.
        let again = seenA.frames.filter(\.isKeyframe).count
        a.send(.keyframe(TargetRef(tid: 1)))
        #expect(await waitUntil(3) { seenA.frames.filter(\.isKeyframe).count > again })
    }

    @Test func powerButtonsNeedControlAndWiring() async throws {
        let src = SourceConfig(kind: "test", width: 320, height: 180, fps: 30)
        let h = try Harness(targets: [TargetConfig(id: "wired", name: "Wired", source: src, serial: "sim", power: true),
                                      TargetConfig(id: "bare", name: "Bare", source: src, serial: "sim")])
        defer { h.tearDown() }
        let wired = try #require(h.server.simulatedBridge(target: "wired")), bare = try #require(h.server.simulatedBridge(target: "bare"))
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        let (other, seenOther) = h.client("other", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome)?.targets.first?.hid == true && seenOther.first(welcome) != nil })
        #expect(seen.first(welcome)?.targets.map(\.power) == [true, false])
        func codes(_ s: Seen) -> [String] { s.control.compactMap(errorInfo).map(\.code) }

        c.send(.power(PowerAction(tid: 1, action: "press")))                     // no control yet
        #expect(await waitUntil { codes(seen) == ["no_control"] })
        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        c.send(.controlRequest(ControlRequest(tid: 2, force: false)))
        other.send(.power(PowerAction(tid: 1, action: "hold")))                  // somebody who is not the controller
        #expect(await waitUntil { codes(seenOther) == ["no_control"] })
        c.send(.power(PowerAction(tid: 1, action: "press")))
        c.send(.power(PowerAction(tid: 1, action: "reset")))
        c.send(.power(PowerAction(tid: 1, action: "hold")))
        c.send(.power(PowerAction(tid: 1, action: "explode")))
        c.send(.power(PowerAction(tid: 2, action: "press")))                     // that target is not wired
        #expect(await waitUntil { codes(seen) == ["no_control", "bad_message", "no_power"] })
        #expect(await waitUntil { wired.pulsesSnapshot().count == 3 })
        #expect(wired.pulsesSnapshot().map { "\($0.line):\($0.milliseconds)" } == ["0:250", "1:250", "0:6000"])
        #expect(bare.pulsesSnapshot().isEmpty)
    }

    @Test func audioThatDiesIsRebuiltForItsListeners() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let made = SourceList()
        h.server.configure { $0.audioFactory = { _ in let t = MutableTone(); made.add(t); return t } }
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.audioSubscribe(TargetRef(tid: 1)))
        #expect(await waitUntil { seen.audio.count >= 20 })
        func infos() -> [AudioInfo] { seen.control.compactMap { m in if case .audio(let a) = m { return a }; return nil } }
        #expect(infos().count == 1)

        made.all[0].dead = true                                 // the device stops delivering
        #expect(await waitUntil(12) { infos().count == 2 }, "the audio source was never rebuilt")
        let second = infos()[1]
        #expect(second.stream != infos()[0].stream)
        #expect(await waitUntil { seen.audio.filter { $0.stream == UInt16(second.stream) }.count >= 20 })
        #expect(made.all.count == 2)
        // A second listener joining now is told about the stream that is actually running.
        let (d, seenD) = h.client("d", token: h.server.createPairingToken())
        #expect(await waitUntil { seenD.first(welcome) != nil })
        d.send(.audioSubscribe(TargetRef(tid: 1)))
        #expect(await waitUntil { seenD.audio.count >= 5 })
        #expect(seenD.audio.allSatisfy { $0.stream == UInt16(second.stream) })
    }

    @Test func aVerySlowPathGetsAHalfSizePictureAndTheFullSizeBackLater() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.configure { $0.downscaleBelow = 1_000_000_000 }                // any bitrate counts as "very slow" once the path has shown congestion
        h.server.configure { $0.downscaleAfter = 300_000; $0.fullSizeProbeAfter = 1_000_000 }
        h.server.configure { $0.isolateAfter = 60_000_000_000 }
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        #expect(await waitUntil { seen.frames.count >= 30 })
        #expect(seen.control.compactMap(stream).count == 1)    // a healthy path keeps the full size
        let full = try #require(seen.first(stream))
        #expect(full.width == 640 && full.height == 360)

        c.acknowledgesFrames = false                           // the path chokes
        #expect(await waitUntil(10) { seen.control.compactMap(stream).count >= 2 }, "never switched to a smaller picture")
        let half = try #require(seen.control.compactMap(stream).last)
        #expect(half.width == 320 && half.height == 180 && half.stream != full.stream)
        c.acknowledgesFrames = true                            // and recovers
        #expect(await waitUntil(10) { seen.frames.contains { $0.stream == UInt16(half.stream) } })
        let firstHalf = try #require(seen.frames.first { $0.stream == UInt16(half.stream) })
        #expect(firstHalf.isKeyframe)
        var widths = Set<Int>()
        let dec = VideoDecoder(codec: .hevc)
        dec.onFrame = { pb, _ in widths.insert(CVPixelBufferGetWidth(pb)) }
        for f in seen.frames.filter({ $0.stream == UInt16(half.stream) }).prefix(20) { try dec.decode(annexB: f.payload, ptsMicros: f.ptsMicros) }
        #expect(widths == [320])

        #expect(half.reduced == true)
        // With the path clear again and allowing enough, the full size comes back.
        h.server.configure { $0.downscaleBelow = 2_800_000 }
        #expect(await waitUntil(15) { seen.control.compactMap(stream).last?.width == 640 }, "never went back to the full size")
        let back = try #require(seen.control.compactMap(stream).last)
        #expect(await waitUntil { seen.frames.filter { $0.stream == UInt16(back.stream) }.count >= 5 })
    }

    @Test func aSourceThatCannotStartYetIsRetriedUntilItCan() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.configure { $0.restartInterval = 300_000 }
        h.sources.blocked = true                               // like a capture card before camera access is granted
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        func updates() -> [Bool] { seen.control.compactMap { m in if case .target(let t) = m { return t.video != nil }; return nil } }
        #expect(await waitUntil { updates().first == false }, "the viewer was not told there is no picture")
        try await Task.sleep(nanoseconds: 1_000_000_000)        // several failed attempts
        #expect(seen.frames.isEmpty && seen.closed == nil)
        // Other things keep working meanwhile: the server is not stuck.
        c.send(.ping(Ping(id: 9, ts: 1)))
        #expect(await waitUntil { seen.control.contains { if case .pong(let p) = $0 { return p.id == 9 }; return false } })

        h.sources.blocked = false                              // access granted
        #expect(await waitUntil(8) { seen.frames.count >= 10 }, "video never started after the source became available")
        // The signal is declared back at the server's next periodic check, which can come after the first frames.
        #expect(await waitUntil { updates().last == true }, "the viewer was not told the picture is back")
        let info = try #require(seen.control.compactMap(stream).last)
        let frames = seen.frames.filter { $0.stream == UInt16(info.stream) }
        #expect(frames.first?.isKeyframe == true)
        let dec = VideoDecoder(codec: .hevc)
        for f in frames { try dec.decode(annexB: f.payload, ptsMicros: f.ptsMicros) }
    }
}

@Suite struct BitrateControllerTests {
    final class Clock { var now: UInt64 = 1_000_000 }

    @Test func rampsUpQuicklyOnAClearPath() {
        var c = BitrateController(maximum: 20_000_000)
        #expect(c.current == 6_000_000 && c.ramping)
        var changes = [Int]()
        for i in 0..<12 { if let r = c.update(delay: 0.005, nowMicros: UInt64(i) * 200_000) { changes.append(r) } }
        #expect(changes == [9_600_000, 15_360_000, 20_000_000])     // at the maximum within about 1.2 s
        #expect(BitrateController(maximum: 3_000_000).current == 3_000_000)   // a low ceiling is simply used
    }

    @Test func cutsToJustUnderTheDeliveryRateThenClimbsBack() {
        var c = BitrateController(maximum: 20_000_000, minimum: 1_000_000, start: 20_000_000)
        let clock = Clock()
        func step(_ delay: Double, rate: Double? = nil, dropped: Bool = false, _ dt: UInt64 = 200_000) -> Int? {
            clock.now += dt; return c.update(delay: delay, deliveryRate: rate, dropped: dropped, nowMicros: clock.now)
        }
        #expect(step(0.3, rate: 5_000_000) == nil)                 // congested, but only just
        #expect(step(0.3, rate: 5_000_000) == nil)
        #expect(step(0.3, rate: 5_000_000) == 4_000_000)           // persisted: 80% of what is getting through
        #expect(!c.ramping)
        #expect(step(0.25, rate: 5_000_000) == nil && step(0.2, rate: 5_000_000) == nil)   // the queue is draining: leave it
        #expect(step(0.2, rate: 5_000_000) == nil && step(0.2, rate: 5_000_000) == 3_600_000)   // stuck: ease down again
        #expect(step(0) == nil)
        #expect(step(0, 3_500_000) == nil)                         // clear, but not for long enough
        #expect(step(0.2) == nil && step(0, 900_000) == nil)       // a blip costs some of the time counted…
        #expect(step(0, 400_000) == 5_040_000)                     // …but not all of it, and then it is quick
        #expect(step(0.3, rate: 5_000_000, 400_000) == nil)
        #expect(step(0.3, rate: 5_000_000, 400_000) == 4_000_000)  // so 5.04 Mbit/s is where trouble begins now
        #expect(step(0, 4_000_000) == nil && step(0, 4_000_000) == 4_536_000)   // after a longer wait than last time, to just below that
        #expect(step(0, 1_500_000) == nil && step(0, 2_500_000) == 5_216_400)   // and carefully beyond it
        for _ in 0..<80 { _ = step(0, 5_000_000) }
        #expect(c.current == 20_000_000)                           // never above the maximum
        for _ in 0..<200 { _ = step(1, rate: 100_000, 500_000) }
        #expect(c.current == 1_000_000)                            // never below the minimum
    }

    @Test func aPausedViewerCutsImmediately() {
        var c = BitrateController(maximum: 20_000_000, start: 20_000_000)
        #expect(c.update(delay: 0, dropped: true, nowMicros: 1_000_000) == 10_000_000)
        #expect(c.update(delay: 0, dropped: true, nowMicros: 1_100_000) == nil)        // not twice within the spacing
        #expect(c.update(delay: 0.5, nowMicros: 1_400_000) == 7_000_000)              // no rate known: 70%
    }

    @Test func aPauseRightAfterACutIsNotPunishedAgain() {
        var c = BitrateController(maximum: 20_000_000, start: 20_000_000)
        for t in stride(from: UInt64(0), through: 600_000, by: 200_000) { _ = c.update(delay: 0.3, deliveryRate: 5_000_000, nowMicros: t) }
        #expect(c.current == 4_000_000)                                               // cut to what the path carries
        // The viewer is then paused to drain the queue the overload left behind: no further cut for that.
        #expect(c.update(delay: 0, dropped: true, loaded: false, nowMicros: 1_000_000) == nil)
        #expect(c.update(delay: 0, dropped: true, loaded: false, nowMicros: 2_000_000) == nil)
        #expect(c.current == 4_000_000)
        // Much later, a pause is news again.
        #expect(c.update(delay: 0, dropped: true, loaded: false, nowMicros: 9_000_000) == 2_000_000)
    }

    @Test func moderateDelayHoldsSteady() {
        var c = BitrateController(maximum: 10_000_000, start: 10_000_000)
        var changes = 0
        for i in 0..<200 { if c.update(delay: 0.08, nowMicros: UInt64(i) * 200_000) != nil { changes += 1 } }
        #expect(changes == 0 && c.current == 10_000_000)
    }
}

@Suite struct FlightTrackerTests {
    @Test func tracksDelayAndDeliveryRate() {
        var f = FlightTracker()
        #expect(!f.active && f.delay(now: 5) == 0 && f.deliveryRate(now: 5) == nil)
        for i in 0..<60 { f.recordSent(stream: 1, seq: UInt32(i), bytes: 10_000, now: UInt64(i) * 16_667) }
        #expect(abs(f.delay(now: 1_000_000) - 1.0) < 0.001)                    // nothing acknowledged yet
        // The client acknowledges frames at half the rate they were sent.
        for i in 0..<30 { f.acknowledge(stream: 1, seq: UInt32(i), now: 1_000_000 + UInt64(i) * 33_333) }
        #expect(f.active)
        let now: UInt64 = 1_000_000 + 29 * 33_333
        #expect(abs(f.delay(now: now) - Double(now - 30 * 16_667) / 1e6) < 0.001)   // oldest unacknowledged is frame 30
        let rate = try! #require(f.deliveryRate(now: now))
        #expect(abs(rate - 10_000 * 8 * 30) < 10_000 * 8 * 30 * 0.05)          // 30 frames of 10 kB per second
        f.acknowledge(stream: 1, seq: 59, now: now + 1000)
        #expect(f.delay(now: now + 2000) == 0)
        f.acknowledge(stream: 1, seq: 59, now: now + 3000)                      // duplicate acknowledgements are harmless
        f.recordSent(stream: 2, seq: 0, bytes: 1, now: now); f.drop(stream: 2)
        #expect(f.delay(now: now + 5000) == 0)
        #expect(f.deliveryRate(now: now + 5_000_000) == nil)                    // stale: no recent acknowledgements
    }

    @Test func aLongRoundTripIsNotMistakenForAQueue() {
        var f = FlightTracker()
        // A 300 ms path with no queueing: every frame is acknowledged 300 ms after it was sent.
        var now: UInt64 = 0
        for i in 0..<120 {
            now = UInt64(i) * 16_667
            f.recordSent(stream: 1, seq: UInt32(i), bytes: 5_000, now: now)
            if i >= 18 { f.acknowledge(stream: 1, seq: UInt32(i - 18), now: now) }
        }
        #expect(abs(f.baseline - 0.3) < 0.01)
        #expect(f.delay(now: now) > 0.28)                    // raw in-flight age is the round trip
        #expect(f.queueDelay(now: now) < 0.03)               // but nothing is queued
        // The path then stalls for half a second: that shows up as queueing.
        #expect(f.queueDelay(now: now + 500_000) > 0.45)
    }
}

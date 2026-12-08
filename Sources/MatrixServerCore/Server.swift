import Foundation
import Network
import CryptoKit
import CoreVideo
import MatrixProtocol
import MatrixCrypto
import MatrixTransport
import MatrixMedia
import MatrixHID

/// One encoder shared by every viewer of a target that negotiated the same codec.
final class EncoderSlot {
    let codec: VideoCodec
    let stream: UInt16
    let encoder: VideoEncoder
    var seq: UInt32 = 0
    var subscribers = Set<Int>()            // session numbers
    var lastKeyframeRequest: UInt64 = 0
    var bitrate: BitrateController
    var droppedSinceUpdate = false
    var appliedBitrate = 0
    /// Output actually produced, for comparing with the bitrate asked for.
    var bytesSinceUpdate = 0, lastRateUpdate: UInt64 = 0, outputRate = 0.0
    var lastDivisorChange: UInt64 = 0, clearSince: UInt64?
    /// Session this encoder exists for alone, when a viewer was too slow to share one; nil for the shared encoder.
    let owner: Int?
    /// Key in the target's slot table: the codec for a shared slot, codec plus owner for a private one.
    var key: String { EncoderSlot.key(codec, owner: owner) }
    static func key(_ codec: VideoCodec, owner: Int? = nil) -> String { owner.map { "\(codec.rawValue)#\($0)" } ?? codec.rawValue }
    /// Which viewer has been holding everyone else back, and since when.
    var laggard: Int?, laggardSince: UInt64 = 0
    /// 1 for the source's full size, 2 for half the width and height (for paths too slow for the full picture).
    var scale = 1
    var lowSince: UInt64?, scaledAt: UInt64 = 0, clearRunSince: UInt64?
    /// When viewers of this stream were recently paused for falling behind.
    var recentPauses = [UInt64]()
    /// Server ticks, since the last change of size, during which the stream was actually carrying data.
    var loadedTicks = 0
    /// How long a half-size stream waits on a clear path before trying the full size again; doubles each time that fails.
    /// 0 means the server's `fullSizeProbeAfter`.
    var probeAfter: UInt64 = 0
    init(codec: VideoCodec, stream: UInt16, encoder: VideoEncoder, owner: Int? = nil, start: Int? = nil) {
        self.codec = codec; self.stream = stream; self.encoder = encoder; self.owner = owner
        lastKeyframeRequest = hostMicros()          // a new encoder opens with a keyframe of its own accord
        bitrate = start.map { BitrateController(maximum: encoder.config.bitrate, start: $0) } ?? BitrateController(maximum: encoder.config.bitrate)
    }
}

final class TargetRuntime {
    let tid: Int
    let config: TargetConfig
    var source: FrameSource?
    var running = false
    var slots = [String: EncoderSlot]()
    /// Encoders as seen by the source thread.
    let encodersLock = NSLock()
    var activeEncoders = [VideoEncoder]()
    var hid: HIDController?
    var hidLink: HIDLink?
    var controller: Int?                    // session number holding control
    var controlGeneration: UInt64 = 0       // bumped on every change of controller, so a hand-over in the middle of something can be noticed
    var startedAt: UInt64 = 0, lastFrameAt: UInt64 = 0
    /// Source-thread state, guarded by `encodersLock`: when the source last delivered a frame, and
    /// how many consecutive frames have been identical to their predecessor.
    var sourceFrameAt: UInt64 = 0
    var unchangedFrames = 0
    /// Recent share of the picture that changes from frame to frame: rises at once, decays over about half a second.
    var activity = 1.0
    var signalLost = false
    var lastRestart: UInt64 = 0
    /// A rebuild of the video source is in progress on the worker queue.
    var restarting = false
    var lastStartError: String?
    var daemonSeen = false
    // Audio: one Opus stream per target, started for the first listener.
    var audioSource: AudioSource?
    var audioListeners = Set<Int>()
    var audioStream: UInt16 = 0, audioSeq: UInt32 = 0
    var audioStarting = false
    /// Listeners have been told audio is running, so a later failure is retried instead of reported.
    var audioAnnounced = false
    var audioStartedAt: UInt64 = 0, audioPacketAt: UInt64 = 0, audioRestartAt: UInt64 = 0
    init(tid: Int, config: TargetConfig) { self.tid = tid; self.config = config }
}

final class Session {
    let number: Int
    let link: PeerLink
    var client: ClientRecord?
    /// What it said in `hello`, kept so that its right to be here can be checked again later.
    var hello: Hello?
    var clientId: String { "c\(number)" }
    /// Per stream: true until the next keyframe, because this viewer missed frames or just joined.
    var awaitingKeyframe = [UInt16: Bool]()
    var framesSent = 0, framesDropped = 0
    var flight = FlightTracker()
    /// Per stream: until when a viewer that has just resumed is not paused again. The keyframe it
    /// resumes with is large, and on a slow path would otherwise trip the pause by itself.
    var graceUntil = [UInt16: UInt64]()
    /// Asked to be paired; waiting for a person at the server to answer.
    var awaitingApproval = false
    var kind = ""
    var connectedAt = Date()
    /// Where the connection came from, for limits on strangers: an address (an IPv6 /64), or "relay".
    let source: String
    init(number: Int, link: PeerLink, source: String) { self.number = number; self.link = link; self.source = source }
}

/// What the server is doing, for a status display. Written to a file by the server process so the
/// app (a separate process) can show it.
public struct ServerStatus: Codable, Equatable, Sendable {
    public struct Viewer: Codable, Equatable, Sendable {
        public var id: String, name: String, kind: String, address: String, since: Date
        /// Target ids this viewer watches, and the ones it controls.
        public var viewing: [String], controlling: [String]
    }
    public struct Target: Codable, Equatable, Sendable {
        public var id: String, name: String, source: String
        public var video: VideoInfo?
        /// Why there is no picture, when there is none and the reason is known.
        public var problem: String?
        public var input: Bool, inputReady: Bool
        public var controller: String?
    }
    public var name: String
    public var pid: Int32
    public var port: UInt16, httpPort: UInt16
    public var host: String?
    public var advertised: Bool
    public var startedAt: Date
    public var updatedAt: Date
    public var targets: [Target]
    public var viewers: [Viewer]
    /// A pairing request waiting for someone to answer it.
    public var pairingPending: Bool
    public var pairedClients: Int
    /// Pairing requests that did not end in a pairing (wrong code, cancelled, expired, abandoned)
    /// since the last one that did, and when requests are accepted again.
    public var failedPairings: Int?
    public var pairingBlockedUntil: Date?
}

public struct ServerStats: Sendable {
    public var sessions = 0
    public var framesSent = 0
    public var framesDropped = 0
    public var keyframes = 0
}

/// The Matrix server: accepts paired clients, streams each target's video, and relays input to its HID bridge.
/// All state lives on one serial queue.
public final class MatrixServer {
    public typealias SourceFactory = (TargetConfig) throws -> FrameSource
    public typealias HIDFactory = (TargetConfig) -> HIDLink?
    public typealias AudioFactory = (TargetConfig) throws -> AudioSource
    /// Shows a pairing code on the server's screen for the person to type into the client. Calls
    /// `dismissed` (any thread) if the person cancels it; the server calls the returned closure to
    /// take the code down once pairing has finished either way. Nil refuses every pairing request
    /// (links still work).
    public typealias PairingApproval = (_ clientName: String, _ code: String, _ dismissed: @escaping () -> Void) -> (() -> Void)
    public var approvePairing: PairingApproval?
    /// Who vouches for a client, asked in turn at `hello` (see `ClientAuthenticator`). A client none
    /// of them knows can only pair. Change through `configure` once the server has started.
    public var authenticators: [ClientAuthenticator]
    /// Connections that have not been admitted (still in the handshake, or refused and about to be
    /// closed) are limited to this many, so that strangers cannot hold unlimited state here, and to
    /// `maxUnadmittedPerSource` from any one address. Beyond either, the oldest connection from the
    /// address holding the most gives way: a flood from one place pushes out its own connections,
    /// not other people's. An honest client is admitted within a few round trips.
    public var maxUnadmitted = 32
    /// Tests only: behave like a server that ignores `proveServer`, to check that clients refuse it.
    var admitsWithoutProofForTests = false
    public var maxUnadmittedPerSource = 8
    /// New connections are taken at these rates (burst, then per second), from each address and in
    /// all. Beyond them a connection is closed before any handshake work: each costs the server
    /// public-key operations, which a stranger must not be able to make it do without limit.
    public var handshakeRate: (perSource: TokenBucket, total: TokenBucket) = (TokenBucket(burst: 32, perSecond: 8), TokenBucket(burst: 256, perSecond: 64)) {
        didSet { limiter = HandshakeLimiter(perSource: handshakeRate.perSource, total: handshakeRate.total) }
    }
    private lazy var limiter = HandshakeLimiter(perSource: handshakeRate.perSource, total: handshakeRate.total)
    /// Handshakes run here, beside the server's own queue (see `PeerLink.cryptoQueue`).
    private let handshakeQueue = DispatchQueue(label: "matrix.handshake", qos: .userInitiated, attributes: .concurrent)
    /// Host name or address clients should use, published with the Bonjour advertisement. Set before `start`.
    public var advertisedHost: String?
    /// Advertise the server on the local network as `_matrix._tcp`, so viewers can find it.
    public var advertise = true
    /// The pairing request on show: whose, which session waits, the code, and how to take it down.
    private var pendingPair: (key: Data, session: Session, code: String, verifier: Passkey.Verifier, close: () -> Void)?
    private var approvalPending: Bool { pendingPair != nil }
    /// Waits between pairing requests after ones that failed, longer after each (the last repeats).
    /// Across all clients: keys and addresses cost an attacker nothing, so per-client limits would not hold.
    public var pairingBackoff: [TimeInterval] = PairingThrottle.defaultDelays { didSet { queue.async { self.throttle.delays = self.pairingBackoff } } }
    private var throttle = PairingThrottle()

    private func pairingFailed(_ why: String) {
        throttle.failed(now: Date())
        let wait = throttle.blockedUntil.map { max(0, $0.timeIntervalSinceNow) } ?? 0
        log("pairing failed (\(why)); \(throttle.failures) in a row, next request accepted in \(Int(wait.rounded(.up))) s")
    }
    private var isAdvertised = false
    private let startedAt = Date()
    /// Builds a target's audio source. Replaceable for tests.
    public var audioFactory: AudioFactory = Factories.audio

    public let config: ServerConfig
    public let store: ServerStore
    private let queue = DispatchQueue(label: "matrix.server", qos: .userInteractive)
    private let sourceFactory: SourceFactory
    private let hidFactory: HIDFactory
    private var listener: NWListener?
    private var sessions = [Int: Session]()
    private var targets = [TargetRuntime]()
    private var nextSession = 1
    private var nextStream: UInt16 = 1
    private var pairingTokens = [String: (tenant: String, expires: Date)]()
    private var stats = ServerStats()
    public private(set) var port: UInt16 = 0
    /// Port of the browser client's web server, or 0 when it is disabled.
    public private(set) var httpPort: UInt16 = 0
    private var web: StaticHTTPServer?
    public var log: (String) -> Void = { _ in }

    /// A viewer that does not acknowledge frames has frames skipped while its unsent backlog exceeds this many bytes.
    public var backlogLimit = 750_000
    /// A viewer whose oldest unacknowledged frame is older than this (seconds) has frames skipped
    /// until it has caught up to within `resumeBelow`; it then resumes from a keyframe.
    public var skipAbove = 0.4
    public var resumeBelow = 0.06
    /// After resuming, a viewer is not paused again for this long (microseconds).
    public var resumeGrace: UInt64 = 1_500_000
    /// Minimum microseconds between keyframes forced by viewers.
    public var keyframeMinInterval: UInt64 = 300_000
    /// A running target that produces no frame for this many microseconds is reported as having no signal.
    public var signalTimeout: UInt64 = 2_000_000
    /// A viewer that alone holds a shared stream back for this long (microseconds) gets an encoder of its own.
    public var isolateAfter: UInt64 = 1_000_000
    /// Hardware encoder sessions are finite: at most this many private encoders per target.
    public var maxPrivateEncoders = 2
    /// A paused viewer whose frames stay unacknowledged this long (seconds) has stopped acknowledging;
    /// it is judged by the server's own send backlog from then on, so it cannot stay paused for ever.
    public var ackTimeout = 3.0
    /// A stream whose path limit stays under this many bits per second for `downscaleAfter`
    /// microseconds is sent at half the width and height: its keyframes shrink to a quarter, which
    /// is what makes a very slow path usable at all. 0 turns this off.
    public var downscaleBelow = 2_800_000
    public var downscaleAfter: UInt64 = 2_500_000
    /// How long a half-size stream's path must stay clear before the full size is tried again (microseconds).
    public var fullSizeProbeAfter: UInt64 = 30_000_000
    /// While a target has no signal, its source is rebuilt this often (microseconds).
    public var restartInterval: UInt64 = 3_000_000
    /// Do not encode frames identical to the one before, once the picture has been still for `settleFrames` frames.
    public var skipUnchangedFrames = true
    public var settleFrames = 30
    private var watchdog: DispatchSourceTimer?
    /// Capture devices can take hundreds of milliseconds to open, start and stop. That work happens
    /// here, so it never holds up video distribution or input for other targets.
    private let sourceWork = DispatchQueue(label: "matrix.server.sources")
    /// Reduce bitrate for viewers on slow paths instead of only skipping frames.
    public var adaptiveBitrate = true
    private var relayKeepAlive: DispatchSourceTimer?

    public init(config: ServerConfig, store: ServerStore, sourceFactory: @escaping SourceFactory, hidFactory: @escaping HIDFactory) {
        self.config = config; self.store = store; self.sourceFactory = sourceFactory; self.hidFactory = hidFactory
        authenticators = [PairedKeys(store: store)]
        for (i, t) in config.targets.enumerated() { targets.append(TargetRuntime(tid: i + 1, config: t)) }
    }

    // MARK: lifecycle

    /// Start listening. Blocks until the listener is ready and returns the bound port.
    @discardableResult
    public func start() throws -> UInt16 {
        let nwPort: NWEndpoint.Port = config.port == 0 ? .any : NWEndpoint.Port(rawValue: config.port)!
        let identity = try config.tls.map { try TransportTLS.identity(p12Path: $0.p12, password: $0.password) }
        let l = try NWListener(using: Transport.parameters(tls: identity.map(TransportTLS.serverOptions)), on: nwPort)
        let ready = DispatchSemaphore(value: 0)
        var failure: Error?
        l.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let e): failure = e; ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        if advertise && config.port != 0 {
            // Enough for a viewer to find the server. A viewer that has not paired cannot tell this key from
            // an impostor's; pairing by code (`Passkey`) is what binds the two.
            var txt = NWTXTRecord()
            txt["pk"] = store.identity.keyID.hex
            txt["tls"] = config.tls != nil ? "1" : "0"
            txt["port"] = String(config.port)
            if let host = advertisedHost { txt["host"] = host }
            l.service = NWListener.Service(name: config.name, type: "_matrix._tcp", domain: nil, txtRecord: txt)
            l.serviceRegistrationUpdateHandler = { [weak self] change in
                if case .add(let endpoint) = change { self?.queue.async { self?.isAdvertised = true }; self?.log("advertised on the local network as \(endpoint)") }
            }
        }
        l.start(queue: queue)
        if ready.wait(timeout: .now() + 5) == .timedOut { throw MediaError.source("listener did not become ready") }
        if let failure { throw failure }
        listener = l
        port = l.port?.rawValue ?? 0
        queue.sync { for t in targets { startHID(t) } }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        timer.setEventHandler { [weak self] in self?.checkSignals() }
        watchdog = timer; timer.resume()
        if config.relay != nil {
            queue.async { self.dialRelay() }
            let keepAlive = DispatchSource.makeTimerSource(queue: queue)
            keepAlive.schedule(deadline: .now() + 20, repeating: 20)
            keepAlive.setEventHandler { [weak self] in self?.relayIdle.forEach { $0.keepAlive() } }
            relayKeepAlive = keepAlive; keepAlive.resume()
        }
        if let dir = config.webDir {
            let wanted = config.httpPort ?? (port == UInt16.max ? 0 : port + 1)
            let server = StaticHTTPServer(root: URL(fileURLWithPath: (dir as NSString).expandingTildeInPath), tls: identity.map(TransportTLS.serverOptions))
            do { httpPort = try server.start(port: wanted); web = server }
            catch { log("web server not started: \(error)") }
        }
        log("listening on port \(port), key \(store.identity.keyID.hex)")
        return port
    }

    public func stop() {
        queue.sync {
            listener?.cancel(); listener = nil
            watchdog?.cancel(); watchdog = nil
            relayKeepAlive?.cancel(); relayKeepAlive = nil
            let idle = relayIdle; relayIdle.removeAll(); idle.forEach { $0.close("server stopping") }
            web?.stop(); web = nil
            for s in sessions.values { s.link.close("server stopping") }
            sessions.removeAll()
            for t in targets { stopVideo(t); t.hid?.stop(); t.hid = nil; stopAudio(t) }
        }
    }

    /// Create a one-time token that lets a new client pair. Valid for ten minutes.
    /// A snapshot of sessions and targets. Safe to call from any thread except the server's own queue.
    public func status() -> ServerStatus {
        queue.sync {
            let ordered = sessions.values.filter { $0.client != nil }.sorted { $0.number < $1.number }
            let viewers = ordered.map { s in
                ServerStatus.Viewer(id: s.clientId, name: s.client?.name ?? "?", kind: s.kind, address: s.link.remoteEndpoint, since: s.connectedAt,
                                    viewing: targets.filter { t in t.slots.values.contains { $0.subscribers.contains(s.number) } }.map(\.config.id),
                                    controlling: targets.filter { $0.controller == s.number }.map(\.config.id))
            }
            let ts = targets.map { t in
                let i = info(t)
                return ServerStatus.Target(id: t.config.id, name: t.config.name, source: t.config.source.kind, video: i.video,
                                           problem: i.video == nil ? t.lastStartError ?? (t.slots.isEmpty ? nil : "no signal") : nil,
                                           input: i.hid, inputReady: i.hidReady,
                                           controller: t.controller.flatMap { n in sessions[n]?.client?.name })
            }
            return ServerStatus(name: config.name, pid: ProcessInfo.processInfo.processIdentifier, port: port, httpPort: httpPort, host: advertisedHost,
                                advertised: isAdvertised, startedAt: startedAt, updatedAt: Date(), targets: ts, viewers: viewers,
                                pairingPending: approvalPending, pairedClients: store.allClients.count,
                                failedPairings: throttle.failures, pairingBlockedUntil: throttle.blockedUntil.flatMap { $0 > Date() ? $0 : nil })
        }
    }

    public func createPairingToken(tenant: String = ServerConfig.defaultTenant) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        // A token is a password: never hand out a predictable one.
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { fatalError("no system randomness") }
        let token = Data(bytes).hex
        queue.sync {
            let now = Date()
            pairingTokens = pairingTokens.filter { $0.value.expires > now }        // expired ones are of no use to anyone
            pairingTokens[token] = (tenant, now.addingTimeInterval(600))
        }
        return token
    }

    /// Change tuning settings on a running server. The settings are plain properties read on the
    /// server's queue, so once it has started they must be changed there too.
    public func configure(_ change: (MatrixServer) -> Void) { queue.sync { change(self) } }

    /// Re-read the paired clients from disk and disconnect any session whose client is no longer paired.
    /// One whose record changed (to view-only, say) carries on under the new one.
    public func reloadClients() {
        store.reload()
        queue.sync {
            for s in Array(sessions.values) {
                guard let key = s.link.remoteKeyID, s.client != nil, let hello = s.hello else { continue }
                guard let fresh = authenticate(key, hello) else {
                    log("\(s.clientId): no longer paired, disconnecting")
                    s.link.close("unpaired"); continue
                }
                s.client = fresh
                for t in targets where t.controller == s.number && !Authorizer.can(fresh, .control, t.config) { setController(t, nil) }
            }
        }
    }

    private func authenticate(_ key: Data, _ hello: Hello) -> ClientRecord? {
        for a in authenticators { if let record = a.authenticate(key: key, hello: hello) { return record } }
        return nil
    }

    /// A name a client gave for itself, made fit to show on this Mac's screen and in its log: one
    /// line, nothing invisible or direction-changing, and short. It is the client's own claim and
    /// proves nothing; this only stops it from dressing up the pairing alert or forging log lines.
    static func displayName(_ raw: String, limit: Int = 80) -> String {
        let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned]
        var kept = String.UnicodeScalarView()
        for u in raw.unicodeScalars.prefix(limit * 8) where u.value == 0x200D || !hidden.contains(u.properties.generalCategory) { kept.append(u) }
        let name = String(String(kept).trimmingCharacters(in: .whitespaces).prefix(limit))
        return name.isEmpty ? "unnamed" : name
    }

    public func currentStats() -> ServerStats { queue.sync { var s = stats; s.sessions = sessions.count; return s } }

    /// The simulated HID bridge of a target, when it is configured with `serial: "sim"` (for tests and demos).
    public func simulatedBridge(target id: String) -> SimulatedBridge? {
        queue.sync { targets.first { $0.config.id == id }?.hidLink as? SimulatedBridge }
    }

    // MARK: sessions

    // MARK: relay

    /// Rooms on a relay are named after the server's public key, so a client that knows the key can find the server.
    public var relayRoom: String { RelayRoom.name(serverKey: store.identity.keyID) }
    private var relaySecretWithheld = false
    private var relayIdle = [PeerLink]()
    private var relayBackoff = 1.0
    private var relayRetryPending = false
    public private(set) var relayConnected = false
    /// Connections kept parked at the relay, so that clients arriving together each find one.
    public var relayPoolSize = 3

    /// Keep idle connections parked at the relay. The relay joins each arriving client to one; the
    /// client's first handshake message is what tells us, and we park a replacement.
    private func dialRelay() {
        guard let relay = config.relay, listener != nil,
              let url = URL(string: relay.url.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/host/" + relayRoom) else { return }
        // The relay's secret is a bearer token: it only goes out under TLS (or to this machine, for tests).
        let secretIsSafe = url.scheme == "wss" || ["127.0.0.1", "::1", "localhost"].contains(url.host ?? "")
        if relay.secret != nil, !secretIsSafe, !relaySecretWithheld {
            relaySecretWithheld = true
            log("relay: not sending the relay secret over an unencrypted connection; use a wss:// relay address")
        }
        while relayIdle.count < relayPoolSize {
            let headers = secretIsSafe ? relay.secret.map { [("Authorization", "Bearer \($0)")] } ?? [] : []
            let tls = url.scheme == "wss" ? NWProtocolTLS.Options() : nil        // a relay is a public server: verify its certificate
            let connection = NWConnection(to: .url(url), using: Transport.parameters(tls: tls, headers: headers))
            let link = PeerLink(connection: connection, role: .responder, identity: store.identity, queue: queue)
            link.cryptoQueue = handshakeQueue
            relayIdle.append(link)
            let parkedAt = hostMicros()
            // The relay says "paired" when it joins a client to this connection (and the client's first
            // handshake message says the same, for relays that do not). From then on it is a session
            // with the usual handshake deadline, and its place in the pool is refilled.
            let taken: () -> Void = { [weak self, weak link] in
                guard let self, let link, let i = self.relayIdle.firstIndex(where: { $0 === link }) else { return }
                self.relayIdle.remove(at: i); self.relayBackoff = 1; self.relayConnected = true
                self.adopt(link, source: "relay")
                self.dialRelay()
            }
            link.onNotice = { if $0 == "paired" { taken() } }
            link.onFirstMessage = taken
            link.onClose = { [weak self, weak link] reason in
                guard let self, let link, let i = self.relayIdle.firstIndex(where: { $0 === link }) else { return }
                self.relayIdle.remove(at: i)
                // A link that sat parked for a while shows the relay is fine; do not make the next attempt wait longer.
                if hostMicros() - parkedAt > 5_000_000 { self.relayBackoff = 1 }
                guard !self.relayRetryPending else { return }
                if self.relayBackoff == 1 { self.log("relay: \(reason); retrying") }
                self.relayConnected = false; self.relayRetryPending = true
                let delay = self.relayBackoff; self.relayBackoff = min(30, self.relayBackoff * 2)
                self.queue.asyncAfter(deadline: .now() + delay) { self.relayRetryPending = false; self.dialRelay() }
            }
            link.start()
        }
    }

    private func accept(_ connection: NWConnection) {
        let source = HandshakeLimiter.source(of: connection.endpoint)
        guard limiter.allow(source, now: hostMicros()) else { connection.cancel(); return }
        let link = PeerLink(connection: connection, role: .responder, identity: store.identity, queue: queue)
        link.cryptoQueue = handshakeQueue
        guard adopt(link, source: source) else { return }
        link.start()
    }

    /// Turn a link into a session. The link is already started when it comes from the relay.
    @discardableResult
    private func adopt(_ link: PeerLink, source: String) -> Bool {
        // A relay's connections all share one source; only the overall rate applies to them.
        if source == "relay", !limiter.allowTotal(now: hostMicros()) { link.close("too many connections"); return false }
        let waiting = sessions.values.filter { $0.client == nil && !$0.awaitingApproval }
        let mine = waiting.filter { $0.source == source }
        let perSourceFull = source != "relay" && mine.count >= maxUnadmittedPerSource
        if perSourceFull || waiting.count >= maxUnadmitted {
            let heaviest = perSourceFull ? mine : Dictionary(grouping: waiting, by: \.source).values.max { $0.count < $1.count } ?? []
            heaviest.min { $0.number < $1.number }?.link.close("too many connections waiting")
        }
        let number = nextSession; nextSession += 1
        let session = Session(number: number, link: link, source: source)
        sessions[number] = session
        link.setReceiveLimits(Reassembler.unadmittedLimits)
        link.onMessage = { [weak self, weak session] channel, message in
            guard let self, let session else { return }
            self.handle(session, channel, message)
        }
        link.onClose = { [weak self, weak session] reason in
            guard let self, let session else { return }
            self.closed(session, reason)
        }
        // A connection that never completes the handshake and hello is dropped.
        queue.asyncAfter(deadline: .now() + 10) { [weak session] in
            if let session, session.client == nil, !session.awaitingApproval { session.link.close("handshake timeout") }
        }
        return true
    }

    private func closed(_ session: Session, _ reason: String) {
        guard sessions.removeValue(forKey: session.number) != nil else { return }
        pendingNames[session.number] = nil
        if let p = pendingPair, p.session === session { p.close(); pendingPair = nil; pairingFailed("request from \(p.key.hex.prefix(12)) withdrawn") }
        log("\(session.clientId) disconnected: \(reason)")
        for t in targets {
            unsubscribe(session, t)
            stopListening(session, t)
            if t.controller == session.number { setController(t, nil) }
        }
    }

    private func fail(_ session: Session, _ code: String, _ message: String, close: Bool = false) {
        session.link.send(.error(ErrorInfo(code: code, message: message)))
        if close { queue.asyncAfter(deadline: .now() + 0.2) { session.link.close(message) } }
    }

    private func visibleTargets(_ client: ClientRecord) -> [TargetRuntime] {
        targets.filter { Authorizer.can(client, .view, $0.config) }
    }

    private func info(_ t: TargetRuntime) -> TargetInfo {
        let video = t.signalLost ? nil : t.source.map { VideoInfo(width: $0.width, height: $0.height, fps: $0.fps) }
        return TargetInfo(tid: t.tid, id: t.config.id, name: t.config.name, video: video, hid: t.hid != nil, hidReady: t.hid?.ready ?? false,
                          controller: t.controller.map { "c\($0)" }, layout: t.config.layout, daemon: t.daemonSeen, audio: t.config.audio != nil, power: t.config.power && t.hid != nil)
    }

    private func target(_ session: Session, _ tid: Int, _ action: Authorizer.Action) -> TargetRuntime? {
        guard let client = session.client, let t = targets.first(where: { $0.tid == tid }), Authorizer.can(client, .view, t.config) else {
            fail(session, "no_target", "unknown target \(tid)"); return nil
        }
        guard Authorizer.can(client, action, t.config) else { fail(session, "no_control", "this client may only view \(t.config.id)"); return nil }
        return t
    }

    private func broadcast(_ t: TargetRuntime, _ make: (Session) -> ControlMessage) {
        for s in sessions.values {
            guard let c = s.client, Authorizer.can(c, .view, t.config) else { continue }
            s.link.send(make(s))
        }
    }

    // MARK: messages

    private func handle(_ session: Session, _ channel: Channel, _ message: Data) {
        switch channel {
        case .control:
            guard let msg = try? ControlMessage.decodeJSON(message) else {
                // A stranger gets one go at saying something sensible. (One waiting to type its pairing code
                // has said hello; what else it sends is ignored, as a newer client's messages should be.)
                fail(session, "bad_message", "undecodable control message", close: session.client == nil && !session.awaitingApproval); return
            }
            if session.client != nil { control(session, msg) }
            else if session.awaitingApproval { pairingMessage(session, msg) }       // nothing else counts until it is paired
            else { hello(session, msg) }
        case .input:
            guard session.client != nil, let (tid, event) = try? InputEvent.decode(message) else { return }
            // Input from anyone but the current controller is dropped silently; the client already knows who holds control.
            guard let t = targets.first(where: { $0.tid == Int(tid) }), t.controller == session.number else { return }
            t.hid?.handle(event)
        default: break
        }
    }

    private func hello(_ session: Session, _ msg: ControlMessage) {
        guard case .hello(let h) = msg, let key = session.link.remoteKeyID else { fail(session, "expected_hello", "first message must be hello", close: true); return }
        guard h.v == MatrixVersion.proto else { fail(session, "version", "server speaks protocol \(MatrixVersion.proto)", close: true); return }
        let name = MatrixServer.displayName(h.name), kind = MatrixServer.displayName(h.kind, limit: 16)
        session.hello = h
        var client = authenticate(key, h)
        // Not known to anyone: it may enrol, with a token from a pairing link or (below) a code from this screen.
        if client == nil, let token = h.pairToken, let grant = pairingTokens[token], grant.expires > Date() {
            do {
                client = try store.pair(key: key, name: name, tenant: grant.tenant)
                pairingTokens[token] = nil
                log("paired new client \(name) (\(key.hex.prefix(12)))")
            } catch {
                // The token stays valid: nothing was recorded, so the client can try again.
                log("could not save pairing for \(name): \(error)")
                fail(session, "server_error", "the server could not save the pairing", close: true); return
            }
        }
        // A client that cannot trust the key it reached this server by asks for the code even when it is paired.
        let wantsCode = h.pairRequest == true && (client == nil || (h.proveServer == true && h.pairToken == nil && !admitsWithoutProofForTests))
        if wantsCode, let approve = approvePairing {
            // A new request (not the same client reconnecting to the one on show) waits out the back-off.
            if pendingPair?.key != key, let wait = throttle.wait(now: Date()) {
                let s = Int(wait.rounded(.up))
                fail(session, "rate_limited", "too many failed pairing attempts; try again in \(s >= 120 ? "\(s / 60) minutes" : "\(s) seconds")", close: true); return
            }
            askToPair(session, key: key, name: name, kind: kind, approve: approve); return
        }
        guard let client else { fail(session, "unauthorized", "this client is not paired with the server", close: true); return }
        guard h.proveServer != true || h.pairToken != nil || admitsWithoutProofForTests else { fail(session, "unauthorized", "\(config.name) cannot show a pairing code", close: true); return }
        admit(session, client, kind: kind)
    }

    /// Show a code on this Mac's screen and wait for the client to prove it has it (see `Passkey`).
    private func askToPair(_ session: Session, key: Data, name: String, kind: String, approve: PairingApproval) {
        if let p = pendingPair {
            guard p.key == key else { fail(session, "busy", "another pairing request is waiting for an answer", close: true); return }
            // The same client again (it reconnected). Before any of the code has been revealed, the code
            // on screen stays and this session takes over. After, it is spent: a client could otherwise
            // learn the code a bit at a time by reconnecting instead of answering.
            guard !p.verifier.started, let verifier = verifier(code: p.code, session: session, key: key) else {
                endPairing("request from \(name) restarted part-way")
                fail(p.session, "unauthorized", "the pairing was interrupted", close: true)
                fail(session, "unauthorized", "the pairing was interrupted; choose \(config.name) again for a new code", close: true)
                return
            }
            pendingPair = (key, session, p.code, verifier, p.close)
            p.session.awaitingApproval = false; p.session.link.close("replaced by a newer connection")
            session.awaitingApproval = true; session.kind = kind
            pendingNames[session.number] = name
            session.link.send(.pairPrompt(PairPrompt(server: config.name)))
            return
        }
        let code = PairingCode.random()
        guard let verifier = verifier(code: code, session: session, key: key) else { fail(session, "server_error", "pairing is not available", close: true); return }
        session.awaitingApproval = true; session.kind = kind
        log("pairing request from \(name) (\(key.hex.prefix(12))); showing a code")        // never the code itself: logs get read and shared
        // Both end the request for this client, whichever of its connections is waiting by then.
        let close = approve(name, code) { [weak self] in
            self?.queue.async {
                guard let self, let p = self.pendingPair, p.key == key, p.code == code else { return }
                self.pendingPair = nil
                self.log("pairing with \(name) cancelled on this Mac")
                self.pairingFailed("cancelled")
                self.fail(p.session, "unauthorized", "pairing was cancelled on \(self.config.name)", close: true)
            }
        }
        pendingPair = (key, session, code, verifier, close)
        pendingNames[session.number] = name
        session.link.send(.pairPrompt(PairPrompt(server: config.name)))
        // Nobody finished it: take the code down.
        queue.asyncAfter(deadline: .now() + 180) { [weak self] in
            guard let self, let p = self.pendingPair, p.key == key, p.code == code else { return }
            p.close(); self.pendingPair = nil
            self.pairingFailed("code expired")
            self.fail(p.session, "unauthorized", "the pairing code expired", close: true)
        }
    }

    /// The code bound to this session: its handshake and the keys at both ends.
    private func verifier(code: String, session: Session, key: Data) -> Passkey.Verifier? {
        guard let h = session.link.handshakeHash else { return nil }
        return Passkey.Verifier(code: code, transcript: h, clientKeyID: key, serverKeyID: store.identity.keyID)
    }

    /// Take the code down and count the attempt as failed.
    /// The session stays marked as waiting, so it can say nothing more (not even a new `hello`)
    /// before it is closed.
    private func endPairing(_ why: String) {
        guard let p = pendingPair else { return }
        p.close(); pendingPair = nil
        pairingFailed(why)
    }

    private var pendingNames = [Int: String]()

    /// While a pairing request waits, the only messages that count are the rounds proving the code.
    /// Any failure is final and spends the code; the next request gets a new one.
    private func pairingMessage(_ session: Session, _ msg: ControlMessage) {
        guard let p = pendingPair, p.session === session else { return }
        let name = pendingNames[session.number] ?? "viewer"
        do {
            switch msg {
            case .pairCommit(let c):
                guard let commitment = Data(hex: c.c) else { throw Passkey.Failure.protocolError }
                let wasStarted = p.verifier.started
                let bit = try p.verifier.commit(round: c.round, commitment: commitment)
                if !wasStarted {
                    // Twenty quick round trips: a client that stalls part-way is not given time to
                    // find out the rest of the code some other way.
                    let verifier = p.verifier
                    queue.asyncAfter(deadline: .now() + 30) { [weak self] in
                        guard let self, let p = self.pendingPair, p.verifier === verifier else { return }
                        self.endPairing("exchange with \(name) stalled")
                        self.fail(p.session, "unauthorized", "the pairing took too long", close: true)
                    }
                }
                session.link.send(.pairBit(PairBit(round: c.round, bit: bit)))
                return
            case .pairOpen(let o):
                guard let nonce = Data(hex: o.n) else { throw Passkey.Failure.protocolError }
                guard try p.verifier.open(round: o.round, nonce: nonce) else { return }
            default:
                return                                                     // pings and the like: ignored, not fatal
            }
        } catch {
            pendingNames[session.number] = nil
            endPairing(error as? Passkey.Failure == .wrongCode ? "wrong code from \(name)" : "bad pairing message from \(name)")
            fail(session, "bad_code", "that is not the code \(config.name) showed", close: true)
            return
        }
        // Every round passed.
        p.close(); pendingPair = nil
        session.awaitingApproval = false
        pendingNames[session.number] = nil
        if let known = authenticate(p.key, session.hello ?? Hello(name: name, kind: session.kind)) {
            // Already paired, and asked for the code only to check this server: as it was, access unchanged.
            log("\(name) checked this server with a code")
            throttle.succeeded()
            admit(session, known, kind: session.kind); return
        }
        do {
            let record = try store.pair(key: p.key, name: name, tenant: ServerConfig.defaultTenant)
            log("paired new client \(name) (\(p.key.hex.prefix(12))) with a code")
            throttle.succeeded()
            admit(session, record, kind: session.kind)
        } catch {
            fail(session, "server_error", "the server could not save the pairing", close: true)
        }
    }

    private func admit(_ session: Session, _ client: ClientRecord, kind: String) {
        session.client = client
        session.link.setReceiveLimits(Reassembler.serverLimits)
        session.kind = kind; session.connectedAt = Date()
        log("\(session.clientId) connected: \(client.name) [\(kind)]")
        for t in visibleTargets(client) { ensureSource(t) }
        session.link.send(.welcome(Welcome(server: config.name, clientId: session.clientId, tenant: client.tenant,
                                           targets: visibleTargets(client).map(info))))
    }

    private func control(_ session: Session, _ msg: ControlMessage) {
        switch msg {
        case .subscribe(let s):
            guard let t = target(session, s.tid, .view) else { return }
            subscribe(session, t, codecs: s.codecs)
        case .unsubscribe(let r):
            guard let t = target(session, r.tid, .view) else { return }
            unsubscribe(session, t)
            session.link.send(.streamEnd(TargetRef(tid: t.tid)))
        case .keyframe(let r):
            guard let t = target(session, r.tid, .view) else { return }
            for slot in t.slots.values where slot.subscribers.contains(session.number) { requestKeyframe(slot) }
        case .controlRequest(let r):
            guard let t = target(session, r.tid, .control) else { return }
            if t.controller == nil || t.controller == session.number || r.force { setController(t, session.number) }
            else { session.link.send(.control(ControlState(tid: t.tid, holder: t.controller.map { "c\($0)" }, you: false))) }
        case .controlRelease(let r):
            guard let t = target(session, r.tid, .control) else { return }
            if t.controller == session.number { setController(t, nil) }
        case .paste(let p):
            guard let t = target(session, p.tid, .control) else { return }
            paste(session, t, p)
        case .pasteCancel(let r):
            guard let t = target(session, r.tid, .control), t.controller == session.number else { return }
            t.hid?.cancelTyping()
        case .clipboardSet(let c):
            guard let t = target(session, c.tid, .control) else { return }
            guard t.controller == session.number else { fail(session, "no_control", "request control before sending the clipboard"); return }
            guard let hid = t.hid, hid.ready, t.daemonSeen else {
                fail(session, "no_daemon", "the clipboard daemon is not running on the target; type the text instead"); return
            }
            guard c.text.utf8.count <= TypingEngine.maxTextBytes else { fail(session, "too_large", "clipboard text is limited to \(TypingEngine.maxTextBytes / 1024) kB"); return }
            // Same stream format as the daemon uses towards us: UTF-8, zero terminated, 0x18 reserved.
            // A leading 0x18 makes the daemon discard anything left over from an interrupted transfer.
            var bytes = Data([0x18]); bytes.append(contentsOf: c.text.utf8.filter { $0 != 0 && $0 != 0x18 }); bytes.append(0)
            hid.sendVendor(bytes)
        case .power(let p):
            guard let t = target(session, p.tid, .control) else { return }
            guard t.controller == session.number else { fail(session, "no_control", "request control before using the power buttons"); return }
            guard t.config.power, let hid = t.hid, hid.ready else { fail(session, "no_power", "this target's power buttons are not wired to its HID bridge"); return }
            // Fixed, bounded pulses: clients choose what to do, never for how long a button is held.
            switch p.action {
            case "press": hid.pulse(line: 0, milliseconds: 250)
            case "hold": hid.pulse(line: 0, milliseconds: 6000)
            case "reset": hid.pulse(line: 1, milliseconds: 250)
            default: fail(session, "bad_message", "unknown power action \(p.action)"); return
            }
            log("\(session.clientId) (\(session.client?.name ?? "?")): power \(p.action) on \(t.config.id)")
        case .audioSubscribe(let r):
            guard let t = target(session, r.tid, .view) else { return }
            listen(session, t)
        case .audioUnsubscribe(let r):
            guard let t = target(session, r.tid, .view) else { return }
            stopListening(session, t)
            session.link.send(.audioEnd(TargetRef(tid: t.tid)))
        case .ping(let p):
            session.link.send(.pong(Pong(id: p.id, ts: p.ts, st: Double(hostMicros()))))
        case .videoAck(let a):
            if a.stream >= 0, a.stream <= Int(UInt16.max), a.seq >= 0, a.seq <= Int(UInt32.max) {
                session.flight.acknowledge(stream: UInt16(a.stream), seq: UInt32(a.seq), now: hostMicros())
            }
        case .pong: break
        default: fail(session, "unexpected", "unexpected message \(msg.typeName)")
        }
    }

    // MARK: control and paste

    private func setController(_ t: TargetRuntime, _ number: Int?) {
        if t.controller != number { t.hid?.releaseAll(); t.controlGeneration &+= 1 }       // never leave the previous holder's keys down
        t.controller = number
        broadcast(t) { s in .control(ControlState(tid: t.tid, holder: number.map { "c\($0)" }, you: s.number == number)) }
    }

    private func paste(_ session: Session, _ t: TargetRuntime, _ p: Paste) {
        let layout: KeyboardLayout
        do { layout = try KeyboardLayout.load(t.config.layout) } catch { fail(session, "layout", "\(error)"); return }
        guard p.text.utf8.count <= TypingEngine.maxTextBytes else {
            fail(session, "too_large", "text to type is limited to \(TypingEngine.maxTextBytes / 1024) kB"); return
        }
        let capsOn = (t.hid?.leds ?? 0) & 0x02 != 0
        let plan = TypingEngine.plan(p.text, layout: layout, capsLockOn: capsOn)
        let unmappable = plan.unmappable.map(String.init)
        func result(typed: Int, cancelled: Bool) -> ControlMessage {
            .pasteResult(PasteResult(tid: t.tid, typed: typed, unmappable: unmappable, dryRun: p.dryRun, cancelled: cancelled))
        }
        if p.dryRun { session.link.send(result(typed: plan.typed, cancelled: false)); return }
        guard t.controller == session.number else { fail(session, "no_control", "request control before pasting"); return }
        guard let hid = t.hid, hid.ready else { fail(session, "hid_unavailable", "the HID bridge is not connected"); return }
        let started = hid.type(plan, interval: config.typingInterval) { [weak session] _, cancelled in
            session?.link.send(result(typed: cancelled ? 0 : plan.typed, cancelled: cancelled))
        }
        if !started { fail(session, "busy", "another paste is still being typed") }
    }

    // MARK: HID

    private func startHID(_ t: TargetRuntime) {
        guard let link = hidFactory(t.config) else { return }
        let hid = HIDController(link: link, queue: queue)
        hid.onReadyChanged = { [weak self, weak t] ready in
            guard let self, let t else { return }
            if !ready { t.daemonSeen = false; self.clipboardBuffers[t.tid] = nil }   // the daemon announces itself again; half a text is dropped
            self.broadcast(t) { _ in .target(self.info(t)) }
        }
        hid.onLeds = { [weak self, weak t] leds in
            guard let self, let t else { return }
            self.broadcast(t) { _ in .leds(Leds(tid: t.tid, leds: Int(leds))) }
        }
        hid.onVendorData = { [weak self, weak t] data in
            // The target-side daemon sends clipboard text as UTF-8 chunks terminated by a zero byte.
            guard let self, let t else { return }
            self.clipboardChunk(t, data)
        }
        t.hidLink = link; t.hid = hid
        hid.start()
    }

    /// A serial adapter that was unplugged closes its link; open it again once the device node is back.
    private var lastHIDRetry: UInt64 = 0
    private func reviveHID(now: UInt64) {
        guard now - lastHIDRetry > 2_000_000 else { return }
        lastHIDRetry = now
        for t in targets {
            guard let path = t.config.serial, path != "sim", path != "local" else { continue }
            if let link = t.hidLink as? SerialLink, link.isClosed {
                log("target \(t.config.id): HID bridge disconnected")
                t.hid?.stop(); t.hid = nil; t.hidLink = nil
                broadcast(t) { _ in .target(self.info(t)) }
            }
            if t.hid == nil && FileManager.default.fileExists(atPath: path) {
                startHID(t)
                if t.hid != nil { log("target \(t.config.id): HID bridge connected"); broadcast(t) { _ in .target(self.info(t)) } }
            }
        }
    }

    private var clipboardBuffers = [Int: Data]()
    private var clipboardStarts = [Int: UInt64]()      // control generation when the text being buffered began
    private func clipboardChunk(_ t: TargetRuntime, _ data: Data) {
        if !t.daemonSeen { t.daemonSeen = true; broadcast(t) { _ in .target(self.info(t)) } }
        var buf = clipboardBuffers[t.tid] ?? Data()
        for byte in data {
            if byte == 0x18 { buf.removeAll(); continue }      // the daemon reconnected: what came before is incomplete
            if byte == 0 {
                if let text = String(data: buf, encoding: .utf8), !text.isEmpty {
                    // Only a client that held control from the first byte to the last gets it: it lands on that machine's clipboard.
                    // Otherwise (nobody in control, or a hand-over mid-text, even release and retake) the whole text is dropped, not kept for later.
                    if let n = t.controller, clipboardStarts[t.tid] == t.controlGeneration { sessions[n]?.link.send(.clipboard(ClipboardText(tid: t.tid, text: text))) }
                }
                buf.removeAll()
            } else {
                if buf.isEmpty { clipboardStarts[t.tid] = t.controlGeneration }
                if buf.count < 1 << 20 { buf.append(byte) }
            }
        }
        clipboardBuffers[t.tid] = buf
    }

    // MARK: audio

    private func listen(_ session: Session, _ t: TargetRuntime) {
        guard t.config.audio != nil else { fail(session, "no_audio", "target \(t.config.id) has no audio"); return }
        t.audioListeners.insert(session.number)
        if t.audioSource != nil, t.audioAnnounced {
            session.link.send(.audio(AudioInfo(tid: t.tid, stream: Int(t.audioStream))))
        } else {
            startAudio(t)           // everyone listening is told when it is running
        }
    }

    /// (Re)build the target's audio source on the worker queue, then tell the listeners.
    private func startAudio(_ t: TargetRuntime) {
        guard !t.audioStarting else { return }
        t.audioStarting = true
        let old = t.audioSource
        t.audioSource = nil
        let stream = allocateStream()
        t.audioStream = stream; t.audioSeq = 0
        let targetConfig = t.config, factory = audioFactory
        sourceWork.async { [weak self] in
            old?.stop()
            let result = Result { () throws -> AudioSource in
                let source = try factory(targetConfig)
                let encoder = try OpusEncoder()             // only ever used from the audio source's own thread
                try source.start { [weak self, weak t] buffer, pts in
                    guard let packets = try? encoder.encode(buffer), !packets.isEmpty else { return }
                    self?.queue.async { if let self, let t { self.distributeAudio(t, stream, packets, pts) } }
                }
                return source
            }
            self?.queue.async { self?.audioStarted(t, stream, result) }
        }
    }

    private func audioStarted(_ t: TargetRuntime, _ stream: UInt16, _ result: Result<AudioSource, Error>) {
        t.audioStarting = false
        switch result {
        case .success(let source):
            guard !t.audioListeners.isEmpty, listener != nil, t.audioStream == stream else { sourceWork.async { source.stop() }; return }
            t.audioSource = source; t.audioAnnounced = true
            t.audioStartedAt = hostMicros(); t.audioPacketAt = 0
            for number in t.audioListeners { sessions[number]?.link.send(.audio(AudioInfo(tid: t.tid, stream: Int(stream)))) }
        case .failure(let error):
            // If sound was already running this is an outage: keep the listeners and keep trying.
            // Otherwise it never worked, and they should hear why.
            guard !t.audioAnnounced else { return }
            for number in t.audioListeners { if let s = sessions[number] { fail(s, "no_audio", "cannot start audio: \(error)") } }
            t.audioListeners.removeAll()
        }
    }

    private func stopListening(_ session: Session, _ t: TargetRuntime) {
        guard t.audioListeners.remove(session.number) != nil, t.audioListeners.isEmpty else { return }
        stopAudio(t)
    }

    private func stopAudio(_ t: TargetRuntime) {
        let old = t.audioSource
        t.audioSource = nil; t.audioAnnounced = false; t.audioListeners.removeAll()
        if let old { sourceWork.async { old.stop() } }
    }

    private func distributeAudio(_ t: TargetRuntime, _ stream: UInt16, _ packets: [Data], _ pts: UInt64) {
        guard t.audioSource != nil, t.audioStream == stream else { return }
        t.audioPacketAt = hostMicros()
        for packet in packets {
            t.audioSeq &+= 1
            let message = AudioPacket(stream: t.audioStream, seq: t.audioSeq, ptsMicros: pts, payload: packet).encode()
            for number in t.audioListeners {
                // Sound for a listener that is far behind would only arrive late; skip it and let the gap show in `seq`.
                guard let s = sessions[number], s.link.pendingBytes < 256_000 else { continue }
                s.link.send(.audio, message)
            }
        }
    }

    // MARK: video

    private func ensureSource(_ t: TargetRuntime) {
        guard t.source == nil, !t.restarting else { return }
        do { t.source = try sourceFactory(t.config) } catch { t.lastStartError = "\(error)"; log("target \(t.config.id): source unavailable: \(error)") }
    }

    /// The closure a source delivers frames to. It runs on the source's own thread.
    private func sourceHandler(_ t: TargetRuntime) -> (CVPixelBuffer, UInt64) -> Void {
        let settle = settleFrames, skipping = skipUnchangedFrames
        t.encodersLock.lock(); t.sourceFrameAt = 0; t.unchangedFrames = 0; t.activity = 1; t.encodersLock.unlock()
        // Each handler has a detector of its own. A previous source may still be delivering its last
        // frames on its thread when this one is created, and the two must not share one.
        final class Detector { var value = FrameChangeDetector() }
        let detector = Detector()
        return { [weak t] pixelBuffer, pts in
            guard let t else { return }
            let fraction = skipping ? detector.value.changedFraction(pixelBuffer) : 1
            let changed = fraction > 0
            t.encodersLock.lock()
            t.sourceFrameAt = hostMicros()
            t.activity = max(fraction, t.activity * 0.93)
            t.unchangedFrames = changed ? 0 : t.unchangedFrames + 1
            // Keep encoding for a moment after the last change so the still picture reaches full quality.
            let idle = t.unchangedFrames > settle
            let encoders = t.activeEncoders
            t.encodersLock.unlock()
            for e in encoders { e.encode(pixelBuffer, ptsMicros: pts, skippable: idle) }
        }
    }

    /// A source that went quiet may be gone for good (card unplugged) or may have changed format
    /// (the target switched resolution). Build it again; if the picture size is different now, the
    /// encoders are rebuilt too and viewers are told about their new streams.
    private func restartSource(_ t: TargetRuntime) {
        guard !t.restarting else { return }
        t.restarting = true
        let old = t.source
        t.source = nil; t.running = false
        let targetConfig = t.config, factory = sourceFactory
        sourceWork.async { [weak self] in
            old?.stop()
            let fresh = try? factory(targetConfig)
            self?.queue.async { self?.installRebuiltSource(t, fresh) }
        }
    }

    private func installRebuiltSource(_ t: TargetRuntime, _ fresh: FrameSource?) {
        t.restarting = false
        t.lastRestart = hostMicros()            // the next attempt is timed from here, not from when this one was asked for
        guard let fresh, listener != nil else { return }        // not there yet: try again at the next interval
        t.source = fresh
        // Nobody is watching any more: keep the source ready, unstarted, for whoever comes next.
        guard !t.slots.isEmpty else { broadcast(t) { _ in .target(self.info(t)) }; return }
        launchSource(t)
    }

    /// Start `t.source` for the target's encoders, on the worker queue. First any encoder built for
    /// another picture size is replaced (the source may have come back different). Used for the
    /// first viewer and for rebuilt sources alike, so opening a capture device never holds up `queue`.
    private func launchSource(_ t: TargetRuntime) {
        guard let source = t.source, !t.restarting, !t.running else { return }
        t.restarting = true
        var resized = false
        for (key, slot) in t.slots {
            let size = encodedSize(source, scale: slot.scale)
            // An encoder built for another picture size is replaced, and its viewers told.
            if slot.encoder.config.width != size.width || slot.encoder.config.height != size.height {
                if replaceEncoder(t, key: key, slot: slot, source: source, scale: slot.scale) != nil { resized = true }
            }
        }
        if resized { log("target \(t.config.id): video is now \(source.width)x\(source.height)") }
        for slot in t.slots.values where !slot.subscribers.isEmpty { slot.encoder.requestKeyframe() }
        let handler = sourceHandler(t)
        sourceWork.async { [weak self] in
            let failure: Error?
            do { try source.start(handler); failure = nil } catch { failure = error }
            self?.queue.async {
                guard let self else { return }
                t.restarting = false
                t.lastRestart = hostMicros()
                if let failure {
                    // Reported as a lost signal; the watchdog keeps trying (this is also where a
                    // capture card waits for camera access to be granted).
                    if t.lastStartError != "\(failure)" { t.lastStartError = "\(failure)"; self.log("target \(t.config.id): cannot start video: \(failure)") }
                    if t.source === source { t.source = nil }
                    if !t.signalLost && !t.slots.isEmpty { t.signalLost = true; self.broadcast(t) { _ in .target(self.info(t)) } }
                } else if t.source === source, !t.slots.isEmpty, self.listener != nil {
                    t.lastStartError = nil
                    t.running = true; t.startedAt = hostMicros(); t.lastFrameAt = 0
                } else {
                    // Everyone left while it was starting. Drop it, so that nothing starts this object again
                    // while its stop is still waiting on the worker queue.
                    if t.source === source { t.source = nil }
                    self.sourceWork.async { source.stop() }
                }
            }
        }
    }

    private func encodedSize(_ source: FrameSource, scale: Int) -> (width: Int, height: Int) {
        ((source.width / scale) & ~1, (source.height / scale) & ~1)          // encoders want even dimensions
    }

    /// Swap a slot's encoder for one of a different size. Its viewers get a new `stream` and start again from a keyframe.
    @discardableResult
    private func replaceEncoder(_ t: TargetRuntime, key: String, slot: EncoderSlot, source: FrameSource, scale: Int, probing: Bool = false) -> EncoderSlot? {
        let size = encodedSize(source, scale: scale)
        guard let enc = try? VideoEncoder(config: .init(codec: slot.codec, width: size.width, height: size.height, fps: source.fps, bitrate: config.bitrate)) else { return nil }
        let replacement = EncoderSlot(codec: slot.codec, stream: allocateStream(), encoder: enc, owner: slot.owner, start: slot.bitrate.current)
        replacement.scale = scale; replacement.scaledAt = slot.scaledAt; replacement.probeAfter = slot.probeAfter
        // What has been learnt about the path carries over; only a stream that was still climbing keeps
        // climbing. A probe of the full size is the exception: it has to climb to find out whether
        // the path can now carry it, and it gives up only on real congestion.
        replacement.bitrate = BitrateController(maximum: enc.config.bitrate, start: probing ? max(slot.bitrate.current, downscaleBelow) : slot.bitrate.current,
                                                ramping: probing || slot.bitrate.ramping)
        if adaptiveBitrate { enc.setBitrate(replacement.bitrate.current); replacement.appliedBitrate = replacement.bitrate.current }
        enc.onFrame = { [weak self, weak t, weak replacement] frame in
            self?.queue.async { if let self, let t, let replacement { self.distribute(t, replacement, frame) } }
        }
        replacement.subscribers = slot.subscribers
        t.slots[key] = replacement
        syncEncoders(t)
        slot.encoder.invalidate()
        for number in slot.subscribers {
            guard let s = sessions[number] else { continue }
            s.awaitingKeyframe[slot.stream] = nil; s.flight.drop(stream: slot.stream); s.graceUntil[slot.stream] = nil
            s.awaitingKeyframe[replacement.stream] = true
            s.link.send(.stream(StreamInfo(tid: t.tid, stream: Int(replacement.stream), codec: replacement.codec, width: size.width, height: size.height, fps: source.fps)))
        }
        return replacement
    }

    /// Halve the picture for a stream whose path stays very slow, and try the full size again after a clear spell.
    /// Returns true if the slot was replaced.
    private func adaptResolution(_ t: TargetRuntime, key: String, slot: EncoderSlot, clear: Bool, busy: Bool, now: UInt64) -> Bool {
        guard downscaleBelow > 0, let source = t.source, t.running else { return false }
        if busy { slot.loadedTicks += 1 }
        if slot.scale == 1 {
            // A probe has succeeded once the full size has carried real traffic for a while (about 20 s
            // of it; time spent on a still screen does not count). The next probe then waits no longer than usual.
            if slot.scaledAt != 0 && slot.loadedTicks >= 100 { slot.probeAfter = 0; slot.scaledAt = 0 }
            // `ramping` is true until the path first shows congestion, so a stream that is still finding
            // its level (including a full-size probe) is never judged "very slow" yet.
            guard slot.bitrate.current < downscaleBelow * 2, !slot.bitrate.ramping else { slot.lowSince = nil; return false }
            // Two signs that the full-size picture does not fit: the path limit has settled very low, or
            // viewers keep being paused. Each pause is followed by a keyframe, and on a slow path a
            // full-size keyframe is itself enough to cause the next pause, so that loop is broken at once.
            let pausedRepeatedly = slot.recentPauses.count >= 2
            if !pausedRepeatedly {
                guard slot.bitrate.current < downscaleBelow else { slot.lowSince = nil; return false }
                guard let since = slot.lowSince else { slot.lowSince = now; return false }
                guard now - since >= downscaleAfter else { return false }
            }
            guard encodedSize(source, scale: 2).width >= 320 else { return false }
            // The full size was tried only a moment ago and did not hold: wait longer before the next try.
            let failedProbe = slot.scaledAt != 0
            guard let half = replaceEncoder(t, key: key, slot: slot, source: source, scale: 2) else { return false }
            if failedProbe { half.probeAfter = min(600_000_000, max(slot.probeAfter, fullSizeProbeAfter) * 2) }
            half.scaledAt = now
            log("target \(t.config.id) \(slot.codec.rawValue): path is very slow, sending half-size picture")
            return true
        }
        // The wait is counted in time spent carrying data on a clear path: a still screen says nothing about the path.
        if !clear { slot.clearRunSince = nil; slot.loadedTicks = 0; return false }
        guard let since = slot.clearRunSince else { slot.clearRunSince = now; slot.loadedTicks = 0; return false }
        guard now - since >= max(slot.probeAfter, fullSizeProbeAfter), slot.loadedTicks >= 25 else { return false }
        guard let full = replaceEncoder(t, key: key, slot: slot, source: source, scale: 1, probing: true) else { return false }
        full.scaledAt = now
        log("target \(t.config.id) \(slot.codec.rawValue): path has been clear, trying the full-size picture again")
        return true
    }

    /// A stream number that no live encoder is using (0 is never issued).
    private func allocateStream() -> UInt16 {
        let inUse = Set(targets.flatMap { $0.slots.values.map(\.stream) + ($0.audioSource != nil || $0.audioStarting ? [$0.audioStream] : []) })
        repeat { nextStream = nextStream == UInt16.max ? 1 : nextStream + 1 } while inUse.contains(nextStream)
        return nextStream
    }

    private func subscribe(_ session: Session, _ t: TargetRuntime, codecs: [VideoCodec]) {
        ensureSource(t)
        guard let source = t.source else { fail(session, "no_signal", "target \(t.config.id) has no video source"); return }
        // Settle on the new stream before touching the existing subscription, so a request that
        // cannot be met leaves the client with what it had.
        var chosen: EncoderSlot?
        var created = false
        for codec in codecs {
            if let slot = t.slots[EncoderSlot.key(codec)] { chosen = slot; break }
            do {
                let enc = try VideoEncoder(config: .init(codec: codec, width: source.width, height: source.height, fps: source.fps, bitrate: config.bitrate))
                let slot = EncoderSlot(codec: codec, stream: allocateStream(), encoder: enc)
                if adaptiveBitrate { enc.setBitrate(slot.bitrate.current); slot.appliedBitrate = slot.bitrate.current }   // begin at the controller's starting point
                enc.onFrame = { [weak self, weak t, weak slot] frame in
                    self?.queue.async { if let self, let t, let slot { self.distribute(t, slot, frame) } }
                }
                chosen = slot; created = true; break
            } catch { log("target \(t.config.id): cannot encode \(codec.rawValue): \(error)") }
        }
        guard let slot = chosen else { fail(session, "no_codec", "no codec in common"); return }
        unsubscribe(session, t, keeping: slot)
        t.slots[slot.key] = slot
        slot.subscribers.insert(session.number)
        session.awaitingKeyframe[slot.stream] = true
        syncEncoders(t)
        launchSource(t)             // no-op if it is already running or starting
        session.link.send(.stream(StreamInfo(tid: t.tid, stream: Int(slot.stream), codec: slot.codec, width: slot.encoder.config.width, height: slot.encoder.config.height, fps: source.fps)))
        // A new encoder starts with a keyframe anyway. Joining a running one needs a fresh keyframe;
        // the request is rate limited, and `distribute` asks again while this viewer is still waiting.
        if !created { requestKeyframe(slot) }
    }

    private func unsubscribe(_ session: Session, _ t: TargetRuntime, keeping kept: EncoderSlot? = nil) {
        for (key, slot) in t.slots where slot !== kept && slot.subscribers.remove(session.number) != nil {
            session.awaitingKeyframe[slot.stream] = nil
            session.flight.drop(stream: slot.stream)
            if slot.subscribers.isEmpty { t.slots[key] = nil; syncEncoders(t); slot.encoder.invalidate() }
        }
        if t.slots.isEmpty && kept == nil { stopVideo(t) }
    }

    private func syncEncoders(_ t: TargetRuntime) {
        t.encodersLock.lock(); t.activeEncoders = t.slots.values.map(\.encoder); t.encodersLock.unlock()
    }

    /// Lower a stream's bitrate while its slowest viewer cannot keep up, and restore it afterwards.
    /// The encoder is shared, so one slow viewer lowers quality for everyone on the same codec.
    private func adaptBitrates(now: UInt64) {
        for t in targets {
            for (key, slot) in t.slots {
                var worstDelay = 0.0; var rate: Double?
                var struggling = [Int](), comfortable = 0
                for number in slot.subscribers {
                    guard let s = sessions[number] else { continue }
                    let delay = s.flight.active ? s.flight.queueDelay(now: now) : Double(s.link.pendingBytes) * 8 / Double(max(1, slot.bitrate.current))
                    let paused = s.awaitingKeyframe[slot.stream] == true && delay > resumeBelow
                    if paused || delay > slot.bitrate.congestedAbove { struggling.append(number) } else if delay < slot.bitrate.clearBelow { comfortable += 1 }
                    // A paused viewer is draining, not receiving; its delay says nothing about the current bitrate.
                    if s.awaitingKeyframe[slot.stream] == true { continue }
                    if delay >= worstDelay { worstDelay = delay; rate = s.flight.active ? s.flight.deliveryRate(now: now) : nil }
                }
                // One viewer far slower than the rest should not set the quality for all of them.
                if slot.owner == nil, struggling.count == 1, comfortable == slot.subscribers.count - 1, comfortable >= 1 {
                    if slot.laggard != struggling[0] { slot.laggard = struggling[0]; slot.laggardSince = now }
                    else if now - slot.laggardSince >= isolateAfter, let s = sessions[struggling[0]], isolate(s, t, from: slot) { continue }
                } else { slot.laggard = nil }
                let dropped = slot.droppedSinceUpdate; slot.droppedSinceUpdate = false
                if dropped { slot.recentPauses.append(now) }
                slot.recentPauses.removeAll { now > $0 && now - $0 > 8_000_000 }
                // Raising is only justified while the encoder is really using what it has been given.
                let loaded = slot.outputRate > Double(slot.bitrate.current) * 0.6
                if let bitrate = slot.bitrate.update(delay: worstDelay, deliveryRate: rate, dropped: dropped, loaded: loaded, nowMicros: now) {
                    log("target \(t.config.id) \(slot.codec.rawValue): bitrate limit now \(bitrate / 1000) kbit/s")
                }
                // The encoder spends whatever it is given, even when only a cursor blinks. Give it
                // less while little of the picture is changing; the path's limit still applies on top.
                t.encodersLock.lock(); let activity = t.activity; t.encodersLock.unlock()
                let share = activity < 0.07 ? 0.15 : activity < 0.3 ? 0.45 : 1.0
                let wanted = min(slot.bitrate.current, max(slot.bitrate.minimum, Int(Double(slot.bitrate.maximum) * share)))
                if wanted != slot.appliedBitrate { slot.appliedBitrate = wanted; slot.encoder.setBitrate(wanted) }
                // "Carrying data": a still screen sends nothing, and a quiet path then proves nothing.
                let busy = slot.outputRate > Double(max(1, slot.appliedBitrate)) * 0.5
                if adaptResolution(t, key: key, slot: slot, clear: worstDelay < slot.bitrate.clearBelow, busy: busy, now: now) { continue }
                adaptFrameRate(t, slot, congested: worstDelay > slot.bitrate.congestedAbove || dropped, clear: worstDelay < slot.bitrate.clearBelow, now: now)
            }
        }
    }

    /// Move a viewer that cannot keep up onto an encoder of its own, and let the shared one return to full quality.
    private func isolate(_ session: Session, _ t: TargetRuntime, from shared: EncoderSlot) -> Bool {
        guard let source = t.source, t.slots.values.filter({ $0.owner != nil }).count < maxPrivateEncoders else { return false }
        let start = session.flight.deliveryRate(now: hostMicros()).map { Int($0 * 0.7) } ?? shared.bitrate.minimum * 2
        // The private stream starts at the size the shared one had been reduced to, if it had: this is the viewer that needed that.
        let size = encodedSize(source, scale: shared.scale)
        guard let enc = try? VideoEncoder(config: .init(codec: shared.codec, width: size.width, height: size.height, fps: source.fps, bitrate: config.bitrate)) else { return false }
        let slot = EncoderSlot(codec: shared.codec, stream: allocateStream(), encoder: enc, owner: session.number, start: start)
        slot.scale = shared.scale
        enc.setBitrate(slot.bitrate.current); slot.appliedBitrate = slot.bitrate.current
        enc.onFrame = { [weak self, weak t, weak slot] frame in
            self?.queue.async { if let self, let t, let slot { self.distribute(t, slot, frame) } }
        }
        shared.subscribers.remove(session.number)
        session.awaitingKeyframe[shared.stream] = nil
        session.flight.drop(stream: shared.stream)
        shared.laggard = nil
        // The viewers left on the shared encoder were fine: give them their quality back at once.
        shared.bitrate = BitrateController(maximum: shared.encoder.config.bitrate, start: max(shared.bitrate.current, shared.encoder.config.bitrate * 6 / 10))
        shared.encoder.frameDivisor = 1
        t.slots[slot.key] = slot
        slot.subscribers.insert(session.number)
        session.awaitingKeyframe[slot.stream] = true
        syncEncoders(t)
        log("target \(t.config.id): \(session.clientId) is much slower than the other viewers; giving it its own \(slot.codec.rawValue) stream")
        session.link.send(.stream(StreamInfo(tid: t.tid, stream: Int(slot.stream), codec: slot.codec, width: size.width, height: size.height, fps: source.fps)))
        // And the viewers who were fine get the full-size picture back straight away.
        if shared.scale == 2, let full = replaceEncoder(t, key: shared.key, slot: shared, source: source, scale: 1, probing: true) { full.scaledAt = hostMicros() }
        return true
    }

    /// Busy content has a floor below which the encoder cannot go at full frame rate. When the path
    /// is congested and the encoder is producing well over what was asked for, halve the work by
    /// encoding fewer frames; give them back once the path has been clear for a while.
    private func adaptFrameRate(_ t: TargetRuntime, _ slot: EncoderSlot, congested: Bool, clear: Bool, now: UInt64) {
        if slot.lastRateUpdate == 0 { slot.lastRateUpdate = now; return }
        let elapsed = Double(now - slot.lastRateUpdate) / 1e6
        if elapsed >= 0.2 {
            let instant = Double(slot.bytesSinceUpdate) * 8 / elapsed
            slot.outputRate = slot.outputRate == 0 ? instant : slot.outputRate * 0.6 + instant * 0.4
            slot.bytesSinceUpdate = 0; slot.lastRateUpdate = now
        }
        let divisor = slot.encoder.frameDivisor
        if !clear { slot.clearSince = nil } else if slot.clearSince == nil { slot.clearSince = now }
        guard now - slot.lastDivisorChange >= 1_000_000 else { return }
        if congested && slot.outputRate > Double(max(1, slot.appliedBitrate)) * 1.3 && divisor < 6 {
            slot.encoder.frameDivisor = divisor + 1; slot.lastDivisorChange = now
            log("target \(t.config.id) \(slot.codec.rawValue): encoding every \(divisor + 1)\(divisor + 1 == 2 ? "nd" : divisor + 1 == 3 ? "rd" : "th") frame")
        } else if divisor > 1, let since = slot.clearSince, now - since >= 3_000_000 {
            slot.encoder.frameDivisor = divisor - 1; slot.lastDivisorChange = now; slot.clearSince = now
            log("target \(t.config.id) \(slot.codec.rawValue): encoding every \(divisor - 1 == 1 ? "frame" : "\(divisor - 1) frames")")
        }
    }

    /// Tell viewers when a target that should be producing video goes quiet (cable pulled, source asleep).
    private func checkSignals() {
        let now = hostMicros()
        if adaptiveBitrate { adaptBitrates(now: now) }
        // A viewer waiting for a keyframe normally gets asked for again as frames go by. On a still
        // picture no frames go by, so ask from here too.
        for t in targets {
            for slot in t.slots.values {
                let waiting = slot.subscribers.contains { n in
                    guard let s = sessions[n], s.awaitingKeyframe[slot.stream] == true else { return false }
                    let delay = s.flight.active ? s.flight.queueDelay(now: now) : 0
                    return delay <= resumeBelow && s.link.pendingBytes <= backlogLimit
                }
                // Not straight after the last request, though: that keyframe may simply not have arrived yet
                // (a new encoder takes a moment to produce its first frame).
                // (A slot created during this very tick has a request time later than `now`.)
                if waiting && now > slot.lastKeyframeRequest && now - slot.lastKeyframeRequest > 600_000 { requestKeyframe(slot) }
            }
        }
        reviveHID(now: now)
        for t in targets where !t.slots.isEmpty {
            // Judged by frames arriving from the source, not frames sent: an unchanging screen sends nothing.
            t.encodersLock.lock(); let arrived = t.sourceFrameAt; t.encodersLock.unlock()
            // Before the first frame the start time stands in for it. Once the signal has been declared
            // lost, though, only a real frame counts: a source that restarts without a picture is not "back".
            let last = t.signalLost ? arrived : max(arrived, t.startedAt)
            let silent = !t.running || last == 0 || (now > last && now - last > signalTimeout)
            if t.restarting { continue }                    // a start is in progress; judge it when it has finished
            if silent && !t.signalLost {
                t.signalLost = true; t.lastRestart = now
                log("target \(t.config.id): no signal")
                broadcast(t) { _ in .target(self.info(t)) }
            } else if silent && now > t.lastRestart && now - t.lastRestart > restartInterval {
                t.lastRestart = now
                restartSource(t)
            } else if !silent && t.signalLost {
                t.signalLost = false
                log("target \(t.config.id): signal is back")
                broadcast(t) { _ in .target(self.info(t)) }
            }
        }
        // Audio that has gone quiet (card unplugged) is rebuilt the same way.
        for t in targets where !t.audioListeners.isEmpty && !t.audioStarting {
            let last = max(t.audioPacketAt, t.audioStartedAt)
            let quiet = t.audioSource == nil || (now > last && now - last > 3_000_000)
            if quiet && now > t.audioRestartAt && now - t.audioRestartAt > 3_000_000 { t.audioRestartAt = now; startAudio(t) }
        }
    }

    private func stopVideo(_ t: TargetRuntime) {
        if t.signalLost { t.signalLost = false; broadcast(t) { _ in .target(self.info(t)) } }
        if t.running, let source = t.source {
            t.running = false
            sourceWork.async { source.stop() }       // same serial queue as every start, so the order holds
        }
        for slot in t.slots.values { slot.encoder.invalidate() }
        t.slots.removeAll(); syncEncoders(t)
    }

    private func requestKeyframe(_ slot: EncoderSlot) {
        let now = hostMicros()
        guard now - slot.lastKeyframeRequest >= keyframeMinInterval else { return }
        slot.lastKeyframeRequest = now
        slot.encoder.requestKeyframe()
    }

    private func distribute(_ t: TargetRuntime, _ slot: EncoderSlot, _ frame: EncodedFrame) {
        guard t.slots[slot.key] === slot else { return }
        t.lastFrameAt = hostMicros()
        slot.seq &+= 1
        slot.bytesSinceUpdate += frame.data.count
        if frame.isKeyframe { stats.keyframes += 1 }
        // The same bytes go to every viewer, except that a viewer resuming after a gap gets the discontinuity flag.
        var plain: Data?, resuming: Data?
        let base: UInt8 = frame.isKeyframe ? VideoFrame.flagKeyframe : 0
        func packet(_ flags: UInt8) -> Data {
            VideoFrame(stream: slot.stream, seq: slot.seq, ptsMicros: frame.ptsMicros, flags: flags, payload: frame.data).encode()
        }
        var needKeyframe = false
        let now = t.lastFrameAt
        for number in slot.subscribers {
            guard let s = sessions[number] else { continue }
            let waiting = s.awaitingKeyframe[slot.stream] ?? false
            // How far behind this viewer is: measured from its acknowledgements when it sends them,
            // otherwise estimated from what has not left this machine yet.
            let delay = s.flight.active ? s.flight.queueDelay(now: now) : Double(s.link.pendingBytes) * 8 / Double(max(1, slot.bitrate.current))
            if s.flight.active && delay > ackTimeout { s.flight = FlightTracker() }
            let inGrace = now < (s.graceUntil[slot.stream] ?? 0)
            let behind = !inGrace && (s.flight.active ? delay > skipAbove : s.link.pendingBytes > backlogLimit)
            if behind || (waiting && s.flight.active && delay > resumeBelow) {
                // The viewer cannot keep up. Send nothing until it has caught up, then resume from a keyframe.
                if !waiting { slot.droppedSinceUpdate = true }
                s.awaitingKeyframe[slot.stream] = true
                s.framesDropped += 1; stats.framesDropped += 1
                continue
            }
            if waiting && !frame.isKeyframe {
                s.framesDropped += 1; stats.framesDropped += 1
                needKeyframe = true
                continue
            }
            let data: Data
            if waiting {
                s.awaitingKeyframe[slot.stream] = false
                s.graceUntil[slot.stream] = now + resumeGrace
                if resuming == nil { resuming = packet(base | VideoFrame.flagDiscontinuity) }
                data = resuming!
            } else {
                if plain == nil { plain = packet(base) }
                data = plain!
            }
            s.link.send(.video, data)
            s.flight.recordSent(stream: slot.stream, seq: slot.seq, bytes: data.count, now: now)
            s.framesSent += 1; stats.framesSent += 1
        }
        if needKeyframe { requestKeyframe(slot) }
    }
}

/// A rate: `burst` at once, refilled at `perSecond`.
public struct TokenBucket: Sendable {
    public var burst: Double, perSecond: Double
    var tokens: Double, last: UInt64 = 0
    public init(burst: Double, perSecond: Double) { self.burst = burst; self.perSecond = perSecond; tokens = burst }
    mutating func take(now: UInt64) -> Bool {
        if last != 0 { tokens = min(burst, tokens + Double(now &- last) / 1e6 * perSecond) }
        last = now
        guard tokens >= 1 else { return false }
        tokens -= 1; return true
    }
}

/// Rate limits on new connections, before any handshake work is done for them.
struct HandshakeLimiter {
    let perSourceTemplate: TokenBucket
    var total: TokenBucket
    private var sources = [String: TokenBucket]()
    init(perSource: TokenBucket, total: TokenBucket) { perSourceTemplate = perSource; self.total = total }

    /// Takes from both buckets, or from neither.
    mutating func allow(_ source: String, now: UInt64) -> Bool {
        var mine = sources[source] ?? perSourceTemplate
        guard mine.take(now: now) else { sources[source] = mine; return false }
        guard total.take(now: now) else { mine.tokens += 1; sources[source] = mine; return false }
        sources[source] = mine
        // Forget addresses whose buckets have refilled, so the table stays small.
        if sources.count > 4096 {
            sources = sources.filter { _, b in b.tokens + Double(now &- b.last) / 1e6 * b.perSecond < b.burst }
        }
        return true
    }

    mutating func allowTotal(now: UInt64) -> Bool { total.take(now: now) }

    /// The address a connection came from; IPv6 addresses by their /64, which one subscriber usually holds whole.
    static func source(of endpoint: NWEndpoint) -> String {
        guard case .hostPort(let host, _) = endpoint else { return "\(endpoint)" }
        switch host {
        case .ipv4(let a): return "\(a)"
        case .ipv6(let a):
            if let v4 = a.asIPv4 { return "\(v4)" }
            return a.rawValue.prefix(8).map { String(format: "%02x", $0) }.joined()
        case .name(let n, _): return n
        @unknown default: return "\(host)"
        }
    }
}

/// Back-off for pairing requests. Each request that ends without a pairing makes the next one wait
/// longer: with the defaults, guessing the 6-digit code settles at one try an hour (about 1 in 100
/// a year at worst), while a person who mistypes waits seconds. A pairing resets it; so does a day
/// without failures.
public struct PairingThrottle: Sendable {
    public static let defaultDelays: [TimeInterval] = [2, 10, 60, 300, 900, 3600]
    public var delays: [TimeInterval]
    public private(set) var failures = 0
    public private(set) var blockedUntil: Date?
    private var lastFailure: Date?

    public init(delays: [TimeInterval] = PairingThrottle.defaultDelays) { self.delays = delays }

    public mutating func failed(now: Date) {
        forgetIfQuiet(now)
        failures += 1; lastFailure = now
        let d = delays.isEmpty ? 0 : delays[min(failures, delays.count) - 1]
        blockedUntil = now.addingTimeInterval(d)
    }

    public mutating func succeeded() { failures = 0; blockedUntil = nil; lastFailure = nil }

    /// Seconds until a new request is accepted, or nil if it is accepted now.
    public mutating func wait(now: Date) -> TimeInterval? {
        forgetIfQuiet(now)
        guard let b = blockedUntil, b > now else { return nil }
        return b.timeIntervalSince(now)
    }

    private mutating func forgetIfQuiet(_ now: Date) {
        if let l = lastFailure, now.timeIntervalSince(l) > 86_400 { succeeded() }
    }
}

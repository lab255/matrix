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
    /// A client's request came too soon after the last keyframe, and is to be met once it may be.
    var keyframeOwed = false
    var bitrate: BitrateController
    var droppedSinceUpdate = false
    var appliedBitrate = 0
    /// The limit the log last gave (see `worthLogging`).
    var loggedBitrate = 0
    /// Output actually produced, for comparing with the bitrate asked for.
    var bytesSinceUpdate = 0, lastRateUpdate: UInt64 = 0, outputRate = 0.0
    var lastDivisorChange: UInt64 = 0, clearForRate = ClearClock()
    /// What its viewers asked for, all alike.
    let quality: StreamQuality
    /// Session this encoder exists for alone, when a viewer was too slow to share one; nil for the shared encoder.
    let owner: Int?
    /// Key in the target's slot table: codec and quality, plus the owner for a private one.
    var key: String { EncoderSlot.key(codec, quality, owner: owner) }
    static func key(_ codec: VideoCodec, _ quality: StreamQuality = .automatic, owner: Int? = nil) -> String {
        codec.rawValue + quality.key + (owner.map { "#\($0)" } ?? "")
    }
    /// Which viewer has been holding everyone else back, and since when.
    var laggard: Int?, laggardSince: UInt64 = 0
    /// The size it is sent at, and when that changes.
    var resolution = ResolutionController()
    /// For a private encoder: how long its viewer has kept up as well as it would need to on the shared one.
    var keepingUp = ClearClock()
    /// When viewers of this stream were recently paused for falling behind.
    var recentPauses = [UInt64]()
    /// When this stream last produced a keyframe: a recording is given one at regular intervals.
    var lastKeyframeAt: UInt64 = 0
    /// The subscriber number that stands for the display's recorder. Session numbers start at 1,
    /// so it is never a viewer's, and everything that looks a subscriber up as a session passes over it.
    static let recorder = 0
    var recorded: Bool { subscribers.contains(EncoderSlot.recorder) }
    /// The recorder cannot write anything until this stream's next keyframe.
    var recorderWaiting = false
    init(codec: VideoCodec, stream: UInt16, encoder: VideoEncoder, quality: StreamQuality, owner: Int? = nil, start: Int? = nil) {
        self.quality = quality; self.codec = codec; self.stream = stream; self.encoder = encoder; self.owner = owner
        lastKeyframeRequest = hostMicros()          // a new encoder opens with a keyframe of its own accord
        bitrate = start.map { BitrateController(maximum: encoder.config.bitrate, start: $0) } ?? BitrateController(maximum: encoder.config.bitrate)
    }
}

/// One display of a target: its video source, and an encoder per codec for as long as somebody
/// watches it or it is being recorded.
final class DisplayRuntime {
    unowned let target: TargetRuntime
    /// Position among the target's displays, and the identifier and name viewers know it by.
    let index: Int
    let id: String, name: String
    /// The target's configuration with this display as its only source (see `TargetConfig.display`).
    let config: TargetConfig
    var source: FrameSource?
    var running = false
    var slots = [String: EncoderSlot]()
    /// Encoders as seen by the source thread.
    let encodersLock = NSLock()
    var activeEncoders = [VideoEncoder]()
    var startedAt: UInt64 = 0, lastFrameAt: UInt64 = 0
    /// Source-thread state, guarded by `encodersLock`: when the source last delivered a frame, and
    /// how many consecutive frames have been identical to their predecessor.
    var sourceFrameAt: UInt64 = 0
    var unchangedFrames = 0
    /// Recent share of the picture that changes from frame to frame: rises at once, decays over about half a second.
    var activity = 1.0
    var signalLost = false
    var lastRestart: UInt64 = 0
    /// The source is built, started and stopped here, in that order and never on the server's
    /// queue: a capture card can take hundreds of milliseconds to open, and listing displays can
    /// take seconds. Each display has a queue of its own, so one that is slow holds up no other.
    let work: DispatchQueue
    /// A rebuild of the video source is in progress on the worker queue.
    var restarting = false
    /// The rate the source was last asked to capture at (`RateAdjustableSource`); 0 for its own.
    var captureRate = 0.0
    var lastStartError: String?
    /// Set for as long as this display is to be recorded, whether or not there is a picture to record just now.
    var recorder: StreamRecorder?
    /// When the recorder last tried to get a stream to record, for trying again while there is none.
    var recordAttachAt: UInt64 = 0
    /// A recording the configuration asks for that had to stop (the disk filled up, or would not be
    /// written): when it began and stopped, how many times in a row it stopped soon after
    /// beginning, and whether the disk is being asked right now if it may begin again.
    var recordStartedAt: UInt64 = 0, recordStoppedAt: UInt64 = 0, recordStops = 0, recordResuming = false
    /// What to do once the source being built is there (or turns out not to be). See `withSource`.
    var sourceWaiters = [(FrameSource?) -> Void]()
    /// Attempts to build the source that failed, in a row, and when the next may be made.
    var buildFailures = 0, nextBuildAt: UInt64 = 0
    /// Rebuilds made since the display was last woken (see `MatrixServer.wakeDisplays`): the first
    /// few come quickly, as a display that has just been switched on takes a moment to be listed.
    var wakeRetries = 0
    /// Source-thread state, guarded by `encodersLock`: when the source last delivered a frame that
    /// differed from the one before. A repeated or idle frame does not count, so this tells a
    /// picture that came back after a wake from one that is only being repeated.
    var changedFrameAt: UInt64 = 0
    /// Changes its resolution, where that is possible, and what it was last seen to offer and have.
    var switcher: DisplayModeSwitching?
    var modes = [DisplayMode](), mode: DisplayMode?
    /// The viewer that chose the resolution it has, and since when that viewer has not been watching it.
    var modeOwner: Int?, modeOwnerGone: UInt64?
    /// How log lines name it: by its target alone when that has only this display.
    var label: String { target.displays.count > 1 ? "target \(target.config.id) display \(id)" : "target \(target.config.id)" }
    init(target: TargetRuntime, index: Int) {
        self.target = target; self.index = index
        id = target.config.displayID(index); name = target.config.displayName(index); config = target.config.display(index)
        work = DispatchQueue(label: "matrix.server.source.\(target.config.id).\(id)")
    }
}

final class TargetRuntime {
    let tid: Int
    let config: TargetConfig
    private(set) var displays = [DisplayRuntime]()
    var hid: HIDController?
    var hidLink: HIDLink?
    var controller: Int?                    // session number holding control
    var controlGeneration: UInt64 = 0       // bumped on every change of controller, so a hand-over in the middle of something can be noticed
    var daemonSeen = false
    /// The keyboard layout of the target's system, and how the server knows it (`TargetInfo.layoutSource`).
    var layout: KeyboardLayout?
    var layoutSource = "assumed"
    var translator = KeyTranslator()
    /// What tells the app on its screen, the app when last looked, and where the pointer was sent.
    var apps: AppDetector?
    var app: ScreenApp?
    var appCheckedAt: UInt64 = 0
    var pointer: (x: UInt16, y: UInt16, display: Int)?
    var buttons: UInt8 = 0
    /// When scrolling was last found to be allowed.
    var scrolledAt: UInt64 = 0
    /// A power cycle in progress: which step it is at ("off", "wait", "on"), and a number that
    /// tells its timers apart from those of a cycle that was cancelled.
    var powerCycle: (step: String, generation: UInt64)?
    var powerGeneration: UInt64 = 0
    /// Per line of the bridge (0 power, 1 reset): when the press it was last asked for is over.
    var pulseEnds = [UInt8: UInt64]()
    var lastWake: UInt64 = 0
    /// The target is this Mac, shown with ScreenCaptureKit: its displays can be woken from here.
    let wakesDisplays: Bool
    /// The last time its displays were woken, and until when the server waits for their picture
    /// (0: it is not waiting). Viewers are told (`TargetInfo.waking`) while it waits.
    var wokenAt: UInt64 = 0, wakingUntil: UInt64 = 0
    /// Its displays were dark when last woken, rather than on already.
    var wokenFromDark = false
    // Audio: one Opus stream per target, started for the first listener.
    var audioSource: AudioSource?
    var audioListeners = Set<Int>()
    var audioStream: UInt16 = 0, audioSeq: UInt32 = 0
    var audioStarting = false
    /// Listeners have been told audio is running, so a later failure is retried instead of reported.
    var audioAnnounced = false
    var audioStartedAt: UInt64 = 0, audioPacketAt: UInt64 = 0, audioRestartAt: UInt64 = 0
    init(tid: Int, config: TargetConfig) {
        self.tid = tid; self.config = config
        wakesDisplays = config.sources.contains { $0.kind == "screen" }
        displays = config.sources.indices.map { DisplayRuntime(target: self, index: $0) }
    }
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
    /// Per target (`tid`): which of its displays this viewer is watching, by position.
    var viewing = [Int: Int]()
    /// Per target (`tid`): counts its `subscribe` and `unsubscribe` messages, so that one still
    /// waiting for its display's source can tell it has been overtaken.
    var subscribeRequests = [Int: Int]()
    /// Frames a second this client has use for, by target (`view.rate`); absent: all of them.
    var maxFps = [Int: Double]()
    /// How good a picture it wants, by target (`view.quality`), and the codecs it last subscribed with.
    var quality = [Int: StreamQuality](), codecs = [Int: [VideoCodec]]()
    /// How often it was too slow to share an encoder: it goes back to sharing more carefully each time.
    var isolations = 0
    /// It has been sent `welcome`, and from then on hears what changes about its targets.
    var welcomed = false
    /// Asked to be paired; waiting for a person at the server to answer.
    var awaitingApproval = false
    var kind = ""
    /// Which of the app rules hold for it. Saying it is an agent, or being known as one, is enough.
    var audience: AppPolicy.Audience { kind == "agent" || client?.kind == "agent" ? .agents : .people }
    /// The last refusal it was told of, and when: held keys and scrolling would repeat it endlessly.
    var toldRefusal: (what: String, at: UInt64)?
    /// An `access.check` waiting for a person's answer.
    var waitingCheck: AccessCheck?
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
        /// At least one of its displays is being recorded.
        public var recording: Bool?
        public var layout: String?, layoutSource: String?
        /// The app on its screen, while someone the app rules restrict is in control.
        public var app: String?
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
    /// What the app rules decided lately, newest first; and why they could not be read, if so.
    public var appEvents: [AppRuleEvent]?
    public var appRulesProblem: String?
    /// The release of Matrix this server is, for the app to tell whether it is the same one.
    public var version: String?, build: String?

    /// How often the file is written again while nothing changes, to show the server is alive.
    public static let rewriteEvery: TimeInterval = 3
    /// From what age it says the server is down. Well over `rewriteEvery`: the server looks once a
    /// second, so a write can come a second late, and `updatedAt` loses up to another in the file,
    /// which keeps whole seconds. At 4 s a healthy server seemed to stop and start all the time.
    public static let staleAfter: TimeInterval = 8
    public func isFresh(now: Date = Date()) -> Bool { now.timeIntervalSince(updatedAt) < ServerStatus.staleAfter }

    /// The same for two statuses that differ only in when they were taken. The keys are sorted:
    /// without that their order can differ each time, and the same status looks like a new one.
    public var fingerprint: Data {
        var s = self; s.updatedAt = .distantPast
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
        return (try? enc.encode(s)) ?? Data()
    }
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
    /// Asks the person at the server whether a client may use an app. Calls `answered` once (any
    /// thread); the server calls the returned closure to take the question down. Nil: nobody can be
    /// asked, and what needs approval is refused.
    public typealias AppApproval = (_ request: AppApprovalRequest, _ answered: @escaping (AppApprovalAnswer) -> Void) -> (() -> Void)
    public var approveApp: AppApproval?
    /// Tells the app on a target's screen. Replaceable for tests. Set before `start`.
    public var appDetector: (TargetConfig) -> AppDetector? = Factories.apps
    /// What changes a display's resolution; called with the target's configuration for that display alone. Replaceable for tests.
    public var displayModes: (TargetConfig) -> DisplayModeSwitching? = Factories.modes
    /// Reports the server Mac's own keyboard layout, now and whenever it changes (any thread). Set before `start`.
    public var watchLayout: ((@escaping (KeyboardLayout) -> Void) -> Void)?
    private var policy = AppPolicy.standard, policyProblem: String?
    private var approvals = AppApprovals()
    private var question: (key: AppApprovals.Key, session: Int, tid: Int, app: ScreenApp?, number: Int, close: () -> Void)?
    private var questions = 0
    private var appEvents = [AppRuleEvent]()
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
    /// Told in `status`.
    public var release: (version: String, build: String)?
    /// Advertise the server on the local network as `_matrix._tcp`, so viewers can find it.
    public var advertise = true
    /// The pairing request on show: whose, which session waits, the code, and how to take it down.
    private var pendingPair: (key: Data, session: Session, code: String, verifier: Passkey.Verifier, close: () -> Void)?
    private var approvalPending: Bool { pendingPair != nil }
    /// Waits between pairing requests after ones that failed, longer after each (the last repeats).
    /// Across all clients: keys and addresses cost an attacker nothing, so per-client limits would not hold.
    public var pairingBackoff: [TimeInterval] = PairingThrottle.defaultDelays { didSet { queue.async { self.throttle.delays = self.pairingBackoff } } }
    private var throttle = PairingThrottle()

    /// A request that ended before any of its code was revealed taught its sender nothing about any
    /// code, so it does not count towards `throttle`: that would let anyone shut pairing off for
    /// everyone by asking and walking away. It slows down requests from the same source instead
    /// (all of a relay's clients share one), which is what limits prompts popping up on this Mac.
    public var unansweredPairingBackoff: [TimeInterval] = [10, 60, 300, 900] { didSet { queue.async { self.promptThrottles = [:] } } }
    private var promptThrottles = [String: PairingThrottle]()
    /// Until when the person at this Mac asked not to be shown pairing requests.
    private var pairingIgnoredUntil: Date?

    /// Take no pairing requests for a while (the person at this Mac chose to ignore them). Any thread.
    public func ignorePairingRequests(for seconds: TimeInterval) {
        queue.async {
            self.pairingIgnoredUntil = Date().addingTimeInterval(seconds)
            self.log("pairing requests ignored for \(Int(seconds / 60)) minutes, as asked on this Mac")
        }
    }

    private func pairingFailed(_ why: String, source: String, codeRevealed: Bool) {
        let now = Date()
        guard codeRevealed else {
            var t = promptThrottles[source] ?? PairingThrottle(delays: unansweredPairingBackoff)
            t.failed(now: now); promptThrottles[source] = t
            if promptThrottles.count > 1024 { promptThrottles = promptThrottles.filter { $0.value.blockedUntil.map { $0 > now } ?? false } }
            let wait = t.blockedUntil.map { max(0, $0.timeIntervalSince(now)) } ?? 0
            log("pairing request ended unanswered (\(why)); next request from \(source) accepted in \(Int(wait.rounded(.up))) s")
            return
        }
        throttle.failed(now: now)
        let wait = throttle.blockedUntil.map { max(0, $0.timeIntervalSince(now)) } ?? 0
        log("pairing failed (\(why)); \(throttle.failures) in a row, next request accepted in \(Int(wait.rounded(.up))) s")
    }

    /// Seconds a new pairing request from `source` has to wait, or nil if it is taken now.
    private func pairingWait(source: String) -> TimeInterval? {
        let now = Date()
        let waits = [throttle.wait(now: now), promptThrottles[source]?.wait(now: now),
                     pairingIgnoredUntil.flatMap { $0 > now ? $0.timeIntervalSince(now) : nil }].compactMap { $0 }
        return waits.max()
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
    /// Encoders for viewers who chose a quality of their own (`view.quality`), per display. Beyond
    /// these, such a viewer shares the automatic one.
    public var maxChosenEncoders = 4
    /// The bitrate a 1920×1080 picture needs to look right (other sizes in proportion). A stream whose
    /// path allows less for `downscaleAfter` microseconds is sent smaller: its keyframes shrink with
    /// it, which is what makes a very slow path usable at all. 0 turns this off.
    public var downscaleBelow = 2_800_000
    public var downscaleAfter: UInt64 = 2_500_000
    /// How long the path of a stream sent smaller must be clear before a larger size (microseconds).
    /// Doubles, up to two minutes, each time a larger one does not hold.
    public var fullSizeProbeAfter: UInt64 = 8_000_000
    /// How long a viewer on an encoder of its own must keep up before it shares one again (microseconds).
    public var rejoinAfter: UInt64 = 15_000_000
    /// How long after the viewer that chose a display's resolution has left it is put back (microseconds):
    /// long enough for a connection that dropped to be made again.
    public var modeGrace: UInt64 = 10_000_000
    /// While a target has no signal, its source is rebuilt this often (microseconds). A source that
    /// cannot even be built (no such display, no such card) is tried less and less often, the wait
    /// doubling up to `restartIntervalLimit`: it is unlikely to be back within seconds, and each
    /// try costs the worker queue time other targets are waiting for.
    public var restartInterval: UInt64 = 3_000_000
    public var restartIntervalLimit: UInt64 = 30_000_000
    /// A client is welcomed once the sources of its targets have been built, so that `welcome` can
    /// say what each shows, but waits no longer than this (seconds) for ones that are slow to answer.
    public var welcomeWait = 2.0
    /// A recording the configuration asks for that had to stop is tried again after this long
    /// (microseconds), doubling up to an hour while it keeps stopping.
    public var recordRetryInterval: UInt64 = 60_000_000
    /// Do not encode frames identical to the one before, once the picture has been still for `settleFrames` frames.
    public var skipUnchangedFrames = true
    public var settleFrames = 30
    /// Sends a Wake-on-LAN packet for a target. Replaceable for tests. Called off the server's queue.
    public var wakeSender: (_ mac: MACAddress, _ broadcast: String?) throws -> Void = { try WakeOnLAN.send($0, broadcast: $1) }
    /// Wakes this Mac's displays and takes down a screen saver (see `DisplayWake`). Replaceable for tests. Called on the server's queue.
    public var displayWaker: (_ reason: String) -> Bool = { DisplayWake.shared.wake($0) }
    /// Whether any of this Mac's displays is asleep. Replaceable for tests. Called on the server's queue.
    public var displaysDark: () -> Bool = { DisplayWake.anyDisplayAsleep() }
    /// Connections that end before anyone is admitted are summed up in the log over this long (microseconds).
    public var strangerLogWindow: UInt64 = 600_000_000
    /// How many of them ended for each reason since the log last said so.
    private var strangers = [String: Int]()
    /// After waking this Mac's displays, how long to wait for their picture (microseconds) before
    /// giving up on saying so, and how soon to rebuild a source that is still silent: this, doubling
    /// with each try, up to `restartInterval`.
    public var wakeWindow: UInt64 = 8_000_000
    public var wakeRetryInterval: UInt64 = 500_000
    /// Input from the controller wakes the displays again at most this often (microseconds).
    public var inputWakeInterval: UInt64 = 1_000_000
    /// A power cycle: the power button is held for `hold` seconds (long enough for the machine to
    /// cut power), left alone for `wait` seconds, then pressed for `press` seconds to start it again.
    public var powerCycleTiming: (hold: Double, wait: Double, press: Double) = (6, 4, 0.25)
    /// Where recordings go and how many are kept. Set before `start` to change it from what the configuration says.
    public var recordings: RecordingStore
    private var allDisplays: [DisplayRuntime] { targets.flatMap(\.displays) }
    private var watchdog: DispatchSourceTimer?
    /// How often the watchdog looks at signals, bitrates and keyframes while there is something to
    /// watch (a viewer, a recording, a wake, sound), and how often while there is not. A server left
    /// running all day with nobody connected then wakes the Mac once a second instead of five times.
    public var watchInterval: TimeInterval = 0.2
    public var idleWatchInterval: TimeInterval = 1
    private var watchingClosely = false
    /// Audio devices can take hundreds of milliseconds to open, start and stop. That work happens
    /// here, so it never holds up video distribution or input. (Video sources have a queue per
    /// display: `DisplayRuntime.work`.)
    private let sourceWork = DispatchQueue(label: "matrix.server.sources")
    /// Reduce bitrate for viewers on slow paths instead of only skipping frames.
    public var adaptiveBitrate = true
    private var relayKeepAlive: DispatchSourceTimer?

    public init(config: ServerConfig, store: ServerStore, sourceFactory: @escaping SourceFactory, hidFactory: @escaping HIDFactory) {
        self.config = config; self.store = store; self.sourceFactory = sourceFactory; self.hidFactory = hidFactory
        authenticators = [PairedKeys(store: store)]
        recordings = RecordingStore(config: config.recording, stateDirectory: store.directory)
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
        recordings.warn = { [weak self] line in self?.log(line) }
        queue.sync {
            loadPolicy()
            for t in targets {
                t.apps = appDetector(t.config)
                for d in t.displays { d.switcher = displayModes(d.config) }
                loadLayout(t)
                startHID(t)
                // Targets recorded always are recorded from now on, with or without viewers.
                if t.config.record { t.displays.forEach(startRecording) }
            }
        }
        watchLayout? { [weak self] layout in
            self?.queue.async { [weak self] in
                guard let self else { return }
                for t in self.targets where t.config.serial == "local" {
                    guard t.layout?.name != layout.name || t.layoutSource != "detected" else { continue }
                    t.layout = layout; t.layoutSource = "detected"
                    self.log("target \(t.config.id): keyboard layout \(layout.name)")
                    self.announce(t)
                }
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.checkSignals() }
        watchdog = timer
        queue.sync { watch(closely: true) }
        timer.resume()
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
        var recorders = [StreamRecorder]()
        queue.sync {
            listener?.cancel(); listener = nil
            watchdog?.cancel(); watchdog = nil
            relayKeepAlive?.cancel(); relayKeepAlive = nil
            question?.close(); question = nil
            let idle = relayIdle; relayIdle.removeAll(); idle.forEach { $0.close("server stopping") }
            web?.stop(); web = nil
            for s in sessions.values { s.link.close("server stopping") }
            sessions.removeAll()
            for t in targets {
                t.powerCycle = nil; t.powerGeneration &+= 1
                for d in t.displays where d.modeOwner != nil { d.modeOwner = nil; let s = d.switcher; d.work.async { try? s?.set(nil) } }
                for d in t.displays { recorders += [d.recorder].compactMap { $0 }; d.recorder = nil; stopVideo(d) }
                t.hid?.stop(); t.hid = nil; stopAudio(t)
            }
        }
        // Off the server's queue: each file is completed before the process may exit.
        recorders.forEach { $0.finishAndWait() }
    }

    /// Create a one-time token that lets a new client pair. Valid for ten minutes.
    /// A snapshot of sessions and targets. Safe to call from any thread except the server's own queue.
    public func status() -> ServerStatus {
        queue.sync {
            let ordered = sessions.values.filter { $0.client != nil }.sorted { $0.number < $1.number }
            let viewers = ordered.map { s in
                ServerStatus.Viewer(id: s.clientId, name: s.client?.name ?? "?", kind: s.kind, address: s.link.remoteEndpoint, since: s.connectedAt,
                                    viewing: targets.filter { s.viewing[$0.tid] != nil }.map(\.config.id),
                                    controlling: targets.filter { $0.controller == s.number }.map(\.config.id))
            }
            let ts = targets.map { t in
                let i = info(t)
                return ServerStatus.Target(id: t.config.id, name: t.config.name, source: t.config.source.kind, video: i.video,
                                           problem: i.video == nil ? t.displays[0].lastStartError ?? (t.displays[0].slots.isEmpty ? nil : "no signal") : nil,
                                           input: i.hid, inputReady: i.hidReady,
                                           controller: t.controller.flatMap { n in sessions[n]?.client?.name }, recording: i.recording,
                                           layout: i.layout, layoutSource: i.layoutSource, app: t.app?.name)
            }
            return ServerStatus(name: config.name, pid: ProcessInfo.processInfo.processIdentifier, port: port, httpPort: httpPort, host: advertisedHost,
                                advertised: isAdvertised, startedAt: startedAt, updatedAt: Date(), targets: ts, viewers: viewers,
                                pairingPending: approvalPending, pairedClients: store.allClients.count,
                                failedPairings: throttle.failures, pairingBlockedUntil: throttle.blockedUntil.flatMap { $0 > Date() ? $0 : nil },
                                appEvents: appEvents.isEmpty ? nil : appEvents, appRulesProblem: policyProblem,
                                version: release?.version, build: release?.build)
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
    /// The app rules are read again with them.
    public func reloadClients() {
        store.reload()
        queue.sync {
            loadPolicy()
            for s in Array(sessions.values) {
                guard let key = s.link.remoteKeyID, s.client != nil, let hello = s.hello else { continue }
                guard let fresh = authenticate(key, hello) else {
                    log("\(s.clientId): no longer paired, disconnecting")
                    s.link.close("unpaired"); continue
                }
                let was = s.client
                s.client = fresh
                for t in targets where t.controller == s.number && !Authorizer.can(fresh, .control, t.config) { setController(t, nil) }
                // What it may do is part of what it is told about each target.
                if was?.access != fresh.access || was?.kind != fresh.kind, s.welcomed { for t in visibleTargets(fresh) { s.link.send(.target(info(t, for: s))) } }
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
            var headers = secretIsSafe ? relay.secret.map { [("Authorization", "Bearer \($0)")] } ?? [] : []
            // Every parked connection proves it is this server's, so no one else can park in its room.
            do { headers += try RelayRoom.hostProofHeaders(identity: store.identity, relayHost: url.host ?? "") } catch {
                log("relay: cannot sign the proof of this server's key: \(error)"); return
            }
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
        if let p = pendingPair, p.session === session { p.close(); pendingPair = nil; pairingFailed("request from \(p.key.hex.prefix(12)) withdrawn", source: session.source, codeRevealed: p.verifier.started) }
        if session.client == nil && !session.awaitingApproval { strangerLeft(session, reason) }
        else { log("\(session.clientId) disconnected: \(reason)") }
        for t in targets {
            unsubscribe(session, t)
            stopListening(session, t)
            if let q = question, q.session == session.number { q.close(); question = nil }
            if t.controller == session.number { setController(t, nil) }
        }
    }

    /// A connection ended before anyone was admitted: a port scan, or a Matrix that cannot get in
    /// and keeps trying (one of an older generation wrote 18,000 lines this way). The first is
    /// logged as it happens; the rest are counted, and the count is logged once per window.
    private func strangerLeft(_ session: Session, _ reason: String) {
        // A reason can carry text that differs every time; past a point they are all counted as one.
        let reason = strangers[reason] != nil || strangers.count < 16 ? reason : "other reasons"
        if let n = strangers[reason] { strangers[reason] = n + 1; return }
        strangers[reason] = 0
        // What a viewer makes of the same failure (`Session.swift`): the other end speaks another generation of the protocol.
        let hint = reason == "handshake failed: truncated" ? " (probably a different version of Matrix; update the older one)" : ""
        log("\(session.clientId) disconnected before it was let in: \(reason)\(hint)")
        sumUpStrangers(reason)
    }

    private func sumUpStrangers(_ reason: String) {
        queue.asyncAfter(deadline: .now() + .microseconds(Int(strangerLogWindow))) { [weak self] in
            guard let self, let n = self.strangers[reason] else { return }
            guard n > 0 else { self.strangers[reason] = nil; return }      // quiet for a whole window: the next is news again
            self.strangers[reason] = 0
            let minutes = self.strangerLogWindow / 60_000_000
            self.log("\(n) more disconnected before being let in, in the last \(minutes) min: \(reason)")
            self.sumUpStrangers(reason)
        }
    }

    private func fail(_ session: Session, _ code: String, _ message: String, close: Bool = false) {
        session.link.send(.error(ErrorInfo(code: code, message: message)))
        if close { queue.asyncAfter(deadline: .now() + 0.2) { session.link.close(message) } }
    }

    private func visibleTargets(_ client: ClientRecord) -> [TargetRuntime] {
        targets.filter { Authorizer.can(client, .view, $0.config) }
    }

    /// Clients with control access may start and stop recordings (`recording.enabled`).
    private var clientsMayRecord: Bool { config.recording?.enabled ?? false }

    /// - Parameter client: who is being told, which decides what it is told it may do. Nil is the
    ///   server's own view (the status display).
    private func info(_ t: TargetRuntime, for session: Session) -> TargetInfo {
        var i = info(t, for: session.client)
        i.app = t.app.map { AppOnScreen(id: $0.id, name: $0.name, rule: standing(session, t, $0).rawValue) }
        return i
    }
    private func info(_ t: TargetRuntime, for client: ClientRecord? = nil) -> TargetInfo {
        let mayControl = client.map { Authorizer.can($0, .control, t.config) } ?? true
        let displays = t.displays.map { d in
            DisplayInfo(id: d.id, name: d.name, video: d.signalLost ? nil : d.source.map { VideoInfo(width: $0.width, height: $0.height, fps: $0.fps) },
                        recording: d.recorder != nil, modes: mayControl && !d.modes.isEmpty ? d.modes : nil, mode: d.mode, modeChosen: d.modeOwner != nil ? true : nil)
        }
        // `video` is the first display's, which is all a viewer that knows nothing of displays shows.
        return TargetInfo(tid: t.tid, id: t.config.id, name: t.config.name, video: displays[0].video, hid: t.hid != nil, hidReady: t.hid?.ready ?? false,
                          controller: t.controller.map { "c\($0)" }, layout: t.layout?.name ?? t.config.layout, daemon: t.daemonSeen, audio: t.config.audio != nil, power: t.config.power && t.hid != nil,
                          wake: t.config.wakeMAC != nil || t.wakesDisplays, powerStep: t.powerCycle?.step, displays: displays,
                          // `record` would be refused for a target that is always recorded, and for a client that may only watch.
                          canRecord: clientsMayRecord && !t.config.record && mayControl,
                          recording: t.displays.contains { $0.recorder != nil }, viewOnly: mayControl ? nil : true,
                          waking: t.wakingUntil != 0 ? true : nil, layoutSource: t.layoutSource, app: nil)
    }

    private func announce(_ t: TargetRuntime) { broadcast(t) { s in .target(self.info(t, for: s)) } }

    /// A client's name for the log: its own claim, and possibly edited by hand in clients.json.
    private func who(_ session: Session) -> String { "\(session.clientId) (\(MatrixServer.displayName(session.client?.name ?? "?")))" }

    private func target(_ session: Session, _ tid: Int, _ action: Authorizer.Action) -> TargetRuntime? {
        guard let client = session.client, let t = targets.first(where: { $0.tid == tid }), Authorizer.can(client, .view, t.config) else {
            fail(session, "no_target", "unknown target \(tid)"); return nil
        }
        guard Authorizer.can(client, action, t.config) else { fail(session, "no_control", "this client may only view \(t.config.id)"); return nil }
        return t
    }

    private func broadcast(_ t: TargetRuntime, _ make: (Session) -> ControlMessage) {
        for s in sessions.values {
            guard let c = s.client, s.welcomed, Authorizer.can(c, .view, t.config) else { continue }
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
            // Posted events do not wake a sleeping display; a person's keyboard or pointer would.
            if t.wakesDisplays {
                let now = hostMicros()
                if now < t.wokenAt || now - t.wokenAt >= inputWakeInterval { wakeDisplays(t, reason: "Matrix: input from \(who(session))") }
            }
            guard permits(session, t, event) else { return }
            // A pointer position is relative to the picture the controller is looking at.
            if case .mouseAbs(let x, let y) = event, let region = t.config.sources[session.viewing[t.tid] ?? 0].pointer {
                let mapped = region.map(x: x, y: y)
                t.hid?.handle(.mouseAbs(x: mapped.x, y: mapped.y))
            } else {
                for e in t.translator.translate(event, layout: t.layoutSource == "assumed" ? nil : t.layout) { t.hid?.handle(e) }
            }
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
                client = try store.pair(key: key, name: name, tenant: grant.tenant, kind: kind)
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
            if pendingPair?.key != key, let wait = pairingWait(source: session.source) {
                let s = Int(wait.rounded(.up))
                fail(session, "rate_limited", "\(config.name) is not taking pairing requests from here right now; try again in \(s >= 120 ? "\(s / 60) minutes" : "\(s) seconds")", close: true); return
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
                self.pairingFailed("cancelled", source: p.session.source, codeRevealed: p.verifier.started)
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
            self.pairingFailed("code expired", source: p.session.source, codeRevealed: p.verifier.started)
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
        pairingFailed(why, source: p.session.source, codeRevealed: p.verifier.started)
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
            throttle.succeeded(); promptThrottles[session.source] = nil
            admit(session, known, kind: session.kind); return
        }
        do {
            let record = try store.pair(key: p.key, name: name, tenant: ServerConfig.defaultTenant, kind: session.hello.map { MatrixServer.displayName($0.kind, limit: 16) })
            log("paired new client \(name) (\(p.key.hex.prefix(12))) with a code")
            throttle.succeeded(); promptThrottles[session.source] = nil
            admit(session, record, kind: session.kind)
        } catch {
            fail(session, "server_error", "the server could not save the pairing", close: true)
        }
    }

    private func admit(_ session: Session, _ client: ClientRecord, kind: String) {
        session.client = client
        session.link.setReceiveLimits(Reassembler.serverLimits)
        session.kind = kind; session.connectedAt = Date()
        // Clients paired before this was kept are known from their next visit; an agent always is.
        if client.kind == nil || (kind == "agent" && client.kind != "agent") {
            try? store.update(key: client.key) { $0.kind = kind }
            session.client?.kind = kind
        }
        log("\(session.clientId) connected: \(client.name) [\(kind)]")
        // `welcome` says what each target shows, which takes its sources. They are built on the
        // worker queue, and the welcome follows when the last is there, or after `welcomeWait` if
        // one is slow: a display that does not answer holds up neither this client for long nor
        // anybody else at all. What comes later is told in `target` messages.
        var waiting = 0, sent = false
        let welcome = { [weak self, weak session] in
            guard let self, let session, !sent, self.sessions[session.number] === session, let client = session.client else { return }
            sent = true; session.welcomed = true
            session.link.send(.welcome(Welcome(server: self.config.name, clientId: session.clientId, tenant: client.tenant,
                                               targets: self.visibleTargets(client).map { self.info($0, for: session) },
                                               features: [ViewRate.feature, InputEvent.keyCharFeature, AccessCheck.feature, LayoutChoice.feature, ViewQuality.feature, DisplayModeRequest.feature],
                                               layouts: Layouts.all.keys.sorted() + MacLayout.common)))
        }
        let displays = visibleTargets(client).flatMap(\.displays)
        waiting = displays.count
        for d in displays { withSource(d) { _ in waiting -= 1; if waiting == 0 { welcome() } } }
        if displays.isEmpty { welcome() } else if !sent { queue.asyncAfter(deadline: .now() + welcomeWait, execute: welcome) }
    }

    private func control(_ session: Session, _ msg: ControlMessage) {
        switch msg {
        case .subscribe(let s):
            guard let t = target(session, s.tid, .view) else { return }
            subscribe(session, t, display: s.display, codecs: s.codecs)
        case .unsubscribe(let r):
            guard let t = target(session, r.tid, .view) else { return }
            session.subscribeRequests[t.tid, default: 0] += 1      // a subscribe still waiting for its source is withdrawn
            unsubscribe(session, t)
            session.link.send(.streamEnd(TargetRef(tid: t.tid)))
        case .viewRate(let r):
            guard let t = target(session, r.tid, .view) else { return }
            // Never below a few frames a second: a picture that is shown at all should still move.
            session.maxFps[t.tid] = r.maxFps.map { min(max($0, ViewRates.lowest), 240) }
            t.displays.forEach(applyViewRates)
        case .viewQuality(let q):
            guard let t = target(session, q.tid, .view) else { return }
            chooseQuality(session, t, q)
        case .displayMode(let r):
            guard let t = target(session, r.tid, .control) else { return }
            chooseMode(session, t, r)
        case .keyframe(let r):
            guard let t = target(session, r.tid, .view) else { return }
            for d in t.displays { for slot in d.slots.values where slot.subscribers.contains(session.number) { keyframeAsked(slot) } }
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
            guard permitsKeys(session, t) else { return }
            var bytes = Data([0x18]); bytes.append(contentsOf: c.text.utf8.filter { $0 != 0 && $0 != 0x18 }); bytes.append(0)
            hid.sendVendor(bytes)
        case .power(let p):
            guard let t = target(session, p.tid, .control) else { return }
            power(session, t, p)
        case .accessCheck(let c):
            guard let t = target(session, c.tid, .control) else { return }
            check(session, t, c)
        case .layoutSet(let c):
            guard let t = target(session, c.tid, .control) else { return }
            chooseLayout(session, t, c.layout)
        case .record(let r):
            guard let t = target(session, r.tid, .control) else { return }
            record(session, t, r)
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

    // MARK: app rules

    /// How long a question waits on the screen for an answer (seconds).
    public static let questionTimeout: TimeInterval = 120

    private func loadPolicy() {
        let (fresh, problem) = AppPolicy.load(from: store.directory)
        if let problem, problem != policyProblem { log("app rules: \(problem)") }
        policyProblem = problem
        guard fresh != policy else { return }
        policy = fresh
        approvals.clear()
        for t in targets where t.app != nil { announce(t) }
    }

    /// Whether the rules could refuse this client anything on this target.
    private func restricted(_ session: Session, _ t: TargetRuntime) -> Bool { policy.restricts(session.audience) }

    private func approvalKey(_ session: Session, _ t: TargetRuntime, _ app: ScreenApp?) -> AppApprovals.Key {
        AppApprovals.Key(client: session.client?.key ?? session.clientId, target: t.config.id, app: app.map { $0.id ?? $0.name } ?? "")
    }

    /// What the rules say now, with the answers already given: "ask" only if asking would help.
    private func standing(_ session: Session, _ t: TargetRuntime, _ app: ScreenApp?) -> AppPolicy.Decision {
        let d = policy.decision(for: app, session.audience)
        guard d == .ask else { return d }
        let k = approvalKey(session, t, app), now = Date()
        if approvals.isAllowed(k, now: now) { return .allow }
        return approveApp == nil || approvals.isRefused(k, now: now) ? .block : .ask
    }

    /// Whether an input event may go to the target. Letting go is always allowed, so nothing is ever
    /// left held down, and so is moving the pointer, which changes nothing by itself.
    private func permits(_ session: Session, _ t: TargetRuntime, _ event: InputEvent) -> Bool {
        switch event {
        case .mouseAbs(let x, let y): t.pointer = (x, y, session.viewing[t.tid] ?? 0); return true
        case .mouseRel: t.pointer = nil; return true
        case .mouseButtons(let mask):
            guard mask & ~t.buttons == 0 || permitsPointer(session, t) else { return false }
            t.buttons = mask
            return true
        case .wheel: return permitsPointer(session, t, recent: true)
        // Shift and its like do nothing alone, and are held for clicks as well as for keys.
        case .keyDown(let u) where (0xE0...0xE7).contains(u): return true
        case .keyDown, .keyChar: return permitsKeys(session, t)
        case .consumer(_, let down): return !down || permitsKeys(session, t)
        case .releaseAll: t.buttons = 0; return true
        case .keyUp: return true
        }
    }

    private func permitsKeys(_ session: Session, _ t: TargetRuntime) -> Bool { permits(session, t) { t.apps?.focused() } }

    /// - Parameter recent: an answer from the last moment will do (scrolling sends a great many events).
    private func permitsPointer(_ session: Session, _ t: TargetRuntime, recent: Bool = false) -> Bool {
        let now = hostMicros()
        if recent, now > t.scrolledAt, now - t.scrolledAt < 150_000 { return true }
        let ok = permits(session, t) { t.apps?.under(t.pointer) }
        t.scrolledAt = ok ? now : 0
        return ok
    }

    private func permits(_ session: Session, _ t: TargetRuntime, _ look: () -> ScreenApp?) -> Bool {
        guard restricted(session, t) else { return true }
        // The question itself is on this Mac's screen: no agent gets to press its buttons.
        if question != nil, session.audience == .agents, t.apps != nil {
            refuse(session, "app_approval", "\(config.name) is showing a question that only a person may answer", about: "question")
            return false
        }
        let app = look()
        switch standing(session, t, app) {
        case .allow: return true
        case .ask:
            ask(session, t, app)
            refuse(session, "app_approval", "a person at \(config.name) has to approve using \(naming(app)) first; they have been asked", about: naming(app))
        case .block:
            if refuse(session, "app_blocked", refusal(session, t, app), about: naming(app)) { note(session, app, "blocked") }
        }
        return false
    }

    private func naming(_ app: ScreenApp?) -> String { app.map { MatrixServer.displayName($0.name, limit: 60) } ?? "this machine" }

    private func refusal(_ session: Session, _ t: TargetRuntime, _ app: ScreenApp?) -> String {
        let who = session.audience == .agents ? "agents" : "viewers"
        guard policy.decision(for: app, session.audience) == .ask else { return "\(config.name)'s app rules do not let \(who) use \(naming(app))" }
        return approveApp == nil ? "using \(naming(app)) needs approval, and nobody can be asked on \(config.name)" : "a person at \(config.name) did not approve using \(naming(app))"
    }

    /// Tell a client its input was dropped, but not for every event of the same kind.
    @discardableResult
    private func refuse(_ session: Session, _ code: String, _ message: String, about: String) -> Bool {
        let now = hostMicros(), what = "\(code) \(about)"
        if let last = session.toldRefusal, last.what == what, now >= last.at, now - last.at < 2_000_000 { return false }
        session.toldRefusal = (what, now)
        fail(session, code, message)
        return true
    }

    private func note(_ session: Session, _ app: ScreenApp?, _ outcome: String) {
        log("\(who(session)): \(naming(app)) \(outcome) by the app rules")
        appEvents.insert(AppRuleEvent(at: Date(), client: MatrixServer.displayName(session.client?.name ?? "?"), app: naming(app), outcome: outcome), at: 0)
        if appEvents.count > 20 { appEvents.removeLast(appEvents.count - 20) }
    }

    /// Put the question on the screen, one at a time.
    private func ask(_ session: Session, _ t: TargetRuntime, _ app: ScreenApp?) {
        guard question == nil, let approveApp else { return }
        questions += 1
        let number = questions
        note(session, app, "asked")
        let request = AppApprovalRequest(client: MatrixServer.displayName(session.client?.name ?? "?"), app: app, target: t.config.name, minutes: policy.approvalMinutes)
        let close = approveApp(request) { [weak self] answer in self?.queue.async { self?.answered(number, answer) } }
        question = (approvalKey(session, t, app), session.number, t.tid, app, number, close)
        queue.asyncAfter(deadline: .now() + MatrixServer.questionTimeout) { [weak self] in self?.answered(number, .unanswered) }
    }

    private func answered(_ number: Int, _ answer: AppApprovalAnswer) {
        guard let q = question, q.number == number else { return }
        question = nil
        q.close()
        let now = Date(), session = sessions[q.session]
        switch answer {
        case .allow, .always:
            approvals.allow(q.key, until: now.addingTimeInterval(policy.approvalMinutes * 60))
            if answer == .always, let app = q.app, let audience = session?.audience, policyProblem == nil {
                // The file as it is now, not as it was when the question was put.
                var fresh = AppPolicy.load(from: store.directory).policy
                let name = app.id ?? app.name
                for i in fresh.rules.indices where fresh.rules[i].matches(app) && fresh.rules[i][audience] == .ask { fresh.rules[i][audience] = .allow }
                if fresh.decision(for: app, audience) == .ask {
                    var rule = AppPolicy.Rule(app: name, name: app.name); rule[audience] = .allow
                    fresh.rules.append(rule)
                }
                do { try fresh.save(in: store.directory); policy = fresh } catch { log("app rules: could not be saved: \(error)") }
            }
        case .deny, .unanswered: approvals.refuse(q.key, now: now)
        }
        if let session {
            note(session, q.app, answer == .allow ? "approved" : answer == .always ? "always" : answer == .deny ? "denied" : "unanswered")
            session.toldRefusal = nil
        }
        if let t = targets.first(where: { $0.tid == q.tid }), t.app != nil { announce(t) }
        // Whoever waited hears how it stands now; the next question, if there is one, goes up.
        for s in sessions.values.sorted(by: { $0.number < $1.number }) {
            guard let c = s.waitingCheck, let t = targets.first(where: { $0.tid == c.tid }) else { continue }
            check(s, t, c)
        }
    }

    /// `access.check`: how things stand for typing, or for a click at a position.
    private func check(_ session: Session, _ t: TargetRuntime, _ c: AccessCheck) {
        session.waitingCheck = nil
        var app: ScreenApp?
        if let x = c.x, let y = c.y {
            app = t.apps?.under((UInt16(max(0, min(32767, x))), UInt16(max(0, min(32767, y))), session.viewing[t.tid] ?? 0))
        } else { app = t.apps?.focused() }
        var state = AccessState(tid: t.tid, decision: "allow", app: app.map { MatrixServer.displayName($0.name, limit: 60) })
        let busy = question != nil && session.audience == .agents && t.apps != nil
        switch standing(session, t, app) {
        case .allow where !busy: break
        case .block: state.decision = "block"; state.reason = refusal(session, t, app)
        default:
            state.decision = "ask"
            state.reason = "a person at \(config.name) has been asked"
            ask(session, t, app)
            session.waitingCheck = c
        }
        session.link.send(.accessState(state))
    }

    /// While someone the rules restrict is in control: keep an eye on which app they are in, tell
    /// viewers when it changes, and stop text being typed when it would run on into another app.
    private func watchApps(now: UInt64) {
        for t in targets {
            guard let apps = t.apps else { continue }
            guard let session = t.controller.flatMap({ sessions[$0] }), restricted(session, t) else {
                if t.app != nil { t.app = nil; announce(t) }
                continue
            }
            guard now > t.appCheckedAt, now - t.appCheckedAt > 300_000 else { continue }
            t.appCheckedAt = now
            let app = apps.focused()
            if app != t.app { t.app = app; announce(t) }
            if t.hid?.isTyping == true, !permitsKeys(session, t) { t.hid?.cancelTyping() }
        }
    }

    // MARK: keyboard layout

    /// Work out which layout a target has. A client's choice comes before the configuration; the
    /// server's own Mac tells by itself (`watchLayout`).
    private func loadLayout(_ t: TargetRuntime) {
        t.layout = Layouts.us; t.layoutSource = "assumed"
        guard t.config.serial != "local" else { return }
        let chosen = store.chosenLayouts()[t.config.id]
        guard let name = chosen ?? (t.config.layoutKnown ? t.config.layout : nil) else { return }
        let source = chosen != nil ? "chosen" : "configured"
        let done = { [weak self, weak t] (result: Result<KeyboardLayout, Error>) in
            guard let self, let t else { return }
            t.layoutSource = source
            switch result {
            case .success(let l): t.layout = l
            case .failure(let e): t.layout = nil; self.log("target \(t.config.id): \(e)")
            }
        }
        // macOS's own layouts can only be read on the main thread, which may be waiting for this queue.
        if name.hasPrefix(MacLayout.prefix) {
            DispatchQueue.main.async { [weak self, weak t] in
                let result = Result { try KeyboardLayout.load(name) }
                self?.queue.async { done(result); if let t { self?.announce(t) } }
            }
        } else { done(Result { try KeyboardLayout.load(name) }) }
    }

    private func chooseLayout(_ session: Session, _ t: TargetRuntime, _ name: String?) {
        guard t.config.serial != "local" else { fail(session, "layout", "\(t.config.name) reads its keyboard layout from its own settings"); return }
        // Only names from the list: a path would have this server read a file of the client's choosing.
        guard name.map({ Layouts.all[$0] != nil || MacLayout.common.contains($0) }) ?? true else { fail(session, "layout", "unknown keyboard layout"); return }
        do { try store.chooseLayout(name, target: t.config.id) } catch { fail(session, "server_error", "the layout could not be saved"); return }
        log("\(who(session)): keyboard layout of \(t.config.id) set to \(name ?? "the configured one")")
        loadLayout(t)
        announce(t)
    }

    // MARK: control and paste

    private func setController(_ t: TargetRuntime, _ number: Int?) {
        if t.controller != number { t.hid?.releaseAll(); t.translator.reset(); t.buttons = 0; t.pointer = nil; t.controlGeneration &+= 1 }       // never leave the previous holder's keys down
        t.controller = number
        syncPointerDisplay(t)
        broadcast(t) { s in .control(ControlState(tid: t.tid, holder: number.map { "c\($0)" }, you: s.number == number)) }
    }

    /// Tell a link that serves several displays (this Mac's own) which one the controller is
    /// looking at, so that pointer positions land on it.
    private func syncPointerDisplay(_ t: TargetRuntime) {
        guard let link = t.hidLink as? DisplaySelecting else { return }
        link.selectDisplay(t.controller.flatMap { sessions[$0]?.viewing[t.tid] } ?? 0)
    }

    // MARK: power

    private func power(_ session: Session, _ t: TargetRuntime, _ p: PowerAction) {
        if p.action == "wake" { wake(session, t); return }
        // The buttons act on the machine the controller is working on; nobody else presses them.
        guard t.controller == session.number else { fail(session, "no_control", "request control before using the power buttons"); return }
        if p.action == "cancel" {
            guard t.powerCycle != nil else { return }
            endPowerCycle(t)
            log("\(who(session)): power cycle of \(t.config.id) cancelled")
            return
        }
        guard t.config.power, t.hid?.ready == true else { fail(session, "no_power", "this target's power buttons are not wired to its HID bridge"); return }
        guard ["press", "hold", "reset", "cycle"].contains(p.action) else { fail(session, "bad_message", "unknown power action \(p.action)"); return }
        // A press in the middle of a cycle would undo it.
        guard t.powerCycle == nil else { fail(session, "busy", "a power cycle is running on \(t.config.id); cancel it first"); return }
        // Fixed, bounded pulses: clients choose what to do, never for how long a button is held.
        let line: UInt8 = p.action == "reset" ? 1 : 0
        let seconds = p.action == "hold" ? 6 : p.action == "cycle" ? powerCycleTiming.hold : 0.25
        // A press must not end a longer one of the same button that is still under way: the bridge
        // starts a line's timer afresh with every pulse (docs/hid-uart.md), so a short press sent
        // during a six-second hold would let the button go after a quarter of a second, and the
        // machine being forced off would stay on. The same goes for the hold of a cycle that was
        // cancelled part-way. (One that lasts longer only extends the press, which does no harm.)
        if let left = pulseLeft(t, line: line), left > seconds {
            fail(session, "busy", "the \(line == 0 ? "power" : "reset") button of \(t.config.id) is being held for another \(Int(left.rounded(.up))) s, and a press now would let it go early; try again then"); return
        }
        switch p.action {
        case "press", "hold", "reset": pulse(t, line: line, seconds: seconds)
        default:
            guard p.confirm == true else { fail(session, "confirm", "a power cycle switches \(t.config.id) off; ask the person first, then send confirm"); return }
            startPowerCycle(t)
        }
        log("\(who(session)): power \(p.action) on \(t.config.id)")
    }

    /// Press a button of the target, and remember until when the bridge holds it.
    private func pulse(_ t: TargetRuntime, line: UInt8, seconds: Double) {
        t.hid?.pulse(line: line, milliseconds: Int(seconds * 1000))
        t.pulseEnds[line] = hostMicros() + UInt64(seconds * 1e6)
    }

    /// For how many more seconds the bridge is pressing this button of the target; nil if it is not.
    private func pulseLeft(_ t: TargetRuntime, line: UInt8) -> Double? {
        let now = hostMicros()
        guard let end = t.pulseEnds[line], end > now else { return nil }
        return Double(end - now) / 1e6
    }

    /// Off and on again: hold the power button until the machine cuts power, wait, press it to
    /// start. The steps are timed here, so the sequence finishes even if the viewer that asked
    /// for it has gone, and the machine is not left switched off by a dropped connection.
    private func startPowerCycle(_ t: TargetRuntime) {
        let timing = powerCycleTiming
        t.powerGeneration &+= 1
        let generation = t.powerGeneration
        func step(_ name: String) { t.powerCycle = (name, generation); announce(t) }
        func after(_ seconds: Double, _ next: @escaping () -> Void) {
            queue.asyncAfter(deadline: .now() + seconds) {
                guard t.powerCycle?.generation == generation else { return }       // cancelled meanwhile, or the server stopped
                next()
            }
        }
        step("off")
        pulse(t, line: 0, seconds: timing.hold)
        after(timing.hold) {
            step("wait")
            after(timing.wait) {
                guard t.hid?.ready == true else {
                    self.log("target \(t.config.id): power cycle stopped before switching on again: the HID bridge is not connected")
                    self.endPowerCycle(t); return
                }
                step("on")
                self.pulse(t, line: 0, seconds: timing.press)
                after(timing.press) {
                    self.log("target \(t.config.id): power cycle finished")
                    self.endPowerCycle(t)
                }
            }
        }
    }

    /// Stop a cycle where it is. A press already under way finishes by itself in the bridge (and
    /// until it has, no shorter press of that button is accepted); nothing further is pressed. A
    /// cycle stopped while the button is held to switch the machine off leaves it off.
    private func endPowerCycle(_ t: TargetRuntime) {
        guard t.powerCycle != nil else { return }
        t.powerCycle = nil; t.powerGeneration &+= 1
        announce(t)
    }

    private func wake(_ session: Session, _ t: TargetRuntime) {
        // This Mac: its displays are woken here and now, as a person at it would wake them.
        if t.wakesDisplays {
            log("\(who(session)): wake \(t.config.id)")
            if !wakeDisplays(t, reason: "Matrix: wake asked for by \(who(session))") {
                fail(session, "no_wake", "macOS did not accept the request to wake the displays of \(t.config.id)")
            }
            if t.config.wakeMAC == nil { return }
        }
        guard let mac = t.config.wakeMAC else { fail(session, "no_wake", "no network address is configured for waking \(t.config.id)"); return }
        // A second is plenty between packets, and keeps a client from making this host flood its network.
        let now = hostMicros()
        guard t.lastWake == 0 || now - t.lastWake >= 1_000_000 else { return }
        t.lastWake = now
        log("\(who(session)): wake \(t.config.id)")
        let send = wakeSender, broadcast = t.config.wakeBroadcast, id = t.config.id
        // Sockets are not for the server's queue.
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak session] in
            do { try send(mac, broadcast) } catch {
                self?.queue.async {
                    self?.log("target \(id): wake packet not sent: \(error)")
                    if let self, let session, self.sessions[session.number] === session { self.fail(session, "no_wake", "the wake packet could not be sent: \(error)") }
                }
            }
        }
    }

    /// Wake this Mac's displays (a target with "screen" sources), and get their picture back
    /// quickly. A display that is asleep shows nothing, and while it is dark ScreenCaptureKit sends
    /// only idle frames, as for a still screen; a display that has dropped out of the list cannot be
    /// captured at all, and attempts to build its source back off to `restartIntervalLimit`. So
    /// after a wake, a source with no signal is rebuilt within `wakeRetryInterval`, not seconds
    /// later, and one that could not be built is tried again at once. Viewers are told the target
    /// is waking until a changed picture arrives or `wakeWindow` has passed.
    ///
    /// Done when someone asks (`power` with `wake`), when a viewer starts watching (Apple Remote
    /// Desktop also wakes the screen when it connects), and when the controller uses the keyboard
    /// or pointer, which a person at the Mac would expect to wake it. Never for a recording alone:
    /// recording must not keep the screen on.
    @discardableResult
    private func wakeDisplays(_ t: TargetRuntime, reason: String) -> Bool {
        guard t.wakesDisplays else { return false }
        watchClosely()
        let now = hostMicros()
        let dark = displaysDark()                       // asked first: the wake changes the answer
        let accepted = displayWaker(reason)
        guard accepted else { log("target \(t.config.id): macOS did not accept the request to wake its displays"); return false }
        t.wokenAt = now
        let wasWaking = t.wakingUntil != 0
        t.wokenFromDark = dark || (wasWaking && t.wokenFromDark)
        t.wakingUntil = now + wakeWindow
        for d in t.displays {
            d.wakeRetries = 0
            // Built again at once by the next viewer or recorder to ask, and by the watchdog.
            if d.buildFailures > 0 { d.buildFailures = 0; d.nextBuildAt = 0 }
            // The first rebuild of a silent source comes `wakeRetryInterval` from now.
            if d.signalLost && !d.restarting { d.lastRestart = now }
        }
        if !wasWaking { announce(t) }
        return true
    }

    /// Whether a target being woken is waiting for no more: every display someone watches shows a
    /// picture that has changed since the wake, or the wait has run out.
    private func finishWaking(_ t: TargetRuntime, now: UInt64) {
        guard t.wakingUntil != 0 else { return }
        let watched = t.displays.filter { !$0.slots.isEmpty }
        let back = !watched.isEmpty && watched.allSatisfy { d in
            d.encodersLock.lock(); defer { d.encodersLock.unlock() }
            return d.running && !d.signalLost && d.changedFrameAt > t.wokenAt
        }
        guard back || now >= t.wakingUntil else { return }
        t.wakingUntil = 0
        // Input wakes the displays every second it goes on, nearly always when they are on already: not worth a line each.
        if back { if t.wokenFromDark { log("target \(t.config.id): awake, picture is back") } }
        else if watched.contains(where: \.signalLost) { log("target \(t.config.id): still no picture \(wakeWindow / 1_000_000) s after waking its displays") }
        announce(t)
    }

    private func paste(_ session: Session, _ t: TargetRuntime, _ p: Paste) {
        guard let layout = t.layout else { fail(session, "layout", "the keyboard layout \(t.config.layout) of \(t.config.id) could not be loaded"); return }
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
        guard permitsKeys(session, t) else { return }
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
            if !ready { t.translator.reset() }
            if !ready { t.daemonSeen = false; self.clipboardBuffers[t.tid] = nil }   // the daemon announces itself again; half a text is dropped
            self.announce(t)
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
                announce(t)
            }
            if t.hid == nil && FileManager.default.fileExists(atPath: path) {
                startHID(t)
                if t.hid != nil { log("target \(t.config.id): HID bridge connected"); announce(t) }
            }
        }
    }

    private var clipboardBuffers = [Int: Data]()
    private var clipboardStarts = [Int: UInt64]()      // control generation when the text being buffered began
    private func clipboardChunk(_ t: TargetRuntime, _ data: Data) {
        if !t.daemonSeen { t.daemonSeen = true; announce(t) }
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
        watchClosely()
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

    /// Call `then` with the display's source: at once if there is one, otherwise when it has been
    /// built, or with nil if it cannot be. Building is never done on this queue: listing displays
    /// or opening a capture card can take seconds, and for those seconds no viewer of any target
    /// would get a frame or have a key pressed. `then` runs on this queue, possibly before
    /// `withSource` returns.
    private func withSource(_ d: DisplayRuntime, _ then: @escaping (FrameSource?) -> Void) {
        if let source = d.source { then(source); return }
        if !d.restarting {
            // One that could not be built a moment ago is not tried again for everyone who asks.
            guard d.buildFailures == 0 || hostMicros() >= d.nextBuildAt else { then(nil); return }
            restartSource(d)
        }
        d.sourceWaiters.append(then)
    }

    /// How long to leave a display alone before building its source again: `restartInterval`,
    /// doubling with each attempt in a row that could not build one at all.
    ///
    /// Just after its displays were woken, a display is tried sooner: `wakeRetryInterval`,
    /// doubling with each try, never later than it would have been.
    private func restartDelay(_ d: DisplayRuntime) -> UInt64 {
        let usual = min(max(restartInterval, restartIntervalLimit), restartInterval << UInt64(min(d.buildFailures, 16)))
        guard d.target.wakingUntil != 0 else { return usual }
        return min(usual, wakeRetryInterval << UInt64(min(max(d.wakeRetries - 1, 0), 16)))
    }

    /// The closure a source delivers frames to. It runs on the source's own thread. The third value is
    /// the share of the picture that changed, when the source knows it (`ChangeReportingSource`);
    /// otherwise each frame is compared with the one before.
    private func sourceHandler(_ d: DisplayRuntime) -> (CVPixelBuffer, UInt64, Double?) -> Void {
        let settle = settleFrames, skipping = skipUnchangedFrames
        d.encodersLock.lock(); d.sourceFrameAt = 0; d.unchangedFrames = 0; d.activity = 1; d.encodersLock.unlock()
        // Each handler has a detector of its own. A previous source may still be delivering its last
        // frames on its thread when this one is created, and the two must not share one.
        final class Detector { var value = FrameChangeDetector() }
        let detector = Detector()
        return { [weak d] pixelBuffer, pts, known in
            guard let d else { return }
            let fraction = skipping ? known ?? detector.value.changedFraction(pixelBuffer) : 1
            let changed = fraction > 0
            d.encodersLock.lock()
            d.sourceFrameAt = hostMicros()
            if changed { d.changedFrameAt = d.sourceFrameAt }
            d.activity = max(fraction, d.activity * 0.93)
            d.unchangedFrames = changed ? 0 : d.unchangedFrames + 1
            // Keep encoding for a moment after the last change so the still picture reaches full quality.
            let idle = d.unchangedFrames > settle
            let encoders = d.activeEncoders
            d.encodersLock.unlock()
            for e in encoders { e.encode(pixelBuffer, ptsMicros: pts, skippable: idle) }
        }
    }

    /// A source that went quiet may be gone for good (card unplugged) or may have changed format
    /// (the target switched resolution). Build it again; if the picture size is different now, the
    /// encoders are rebuilt too and viewers are told about their new streams.
    private func restartSource(_ d: DisplayRuntime) {
        guard !d.restarting else { return }
        d.restarting = true
        if d.target.wakingUntil != 0 { d.wakeRetries += 1 }
        let old = d.source
        d.source = nil; d.running = false
        let targetConfig = d.config, factory = sourceFactory, switcher = d.switcher
        d.work.async { [weak self] in
            old?.stop()
            let built = Result { try factory(targetConfig) }
            let modes = switcher?.modes() ?? [], mode = switcher?.current()
            self?.queue.async { d.modes = modes; d.mode = mode; self?.installRebuiltSource(d, built) }
        }
    }

    private func installRebuiltSource(_ d: DisplayRuntime, _ built: Result<FrameSource, Error>) {
        d.restarting = false
        d.lastRestart = hostMicros()            // the next attempt is timed from here, not from when this one was asked for
        let waiters = d.sourceWaiters; d.sourceWaiters = []
        guard case .success(let fresh) = built, listener != nil else {
            // Not there yet: try again later, and later still each time it cannot be built at all.
            if case .failure(let error) = built {
                d.buildFailures += 1; d.nextBuildAt = d.lastRestart + restartDelay(d)
                // Said once, not every time a recording or a viewer tries again.
                if d.lastStartError != "\(error)" { d.lastStartError = "\(error)"; log("\(d.label): source unavailable: \(error)") }
            }
            waiters.forEach { $0(nil) }
            return
        }
        d.buildFailures = 0
        d.source = fresh; d.captureRate = 0
        if let resizing = fresh as? ResizingSource {
            resizing.onResize = { [weak self, weak d, weak fresh] in
                self?.queue.async {
                    guard let self, let d, let fresh, d.source === fresh, self.listener != nil else { return }
                    self.log("\(d.label): the display has changed its resolution")
                    self.restartSource(d)
                }
            }
        }
        // Nobody is watching: the source is kept ready, unstarted, for whoever comes next, and
        // those already here learn what the display shows. (With viewers it is a rebuild after the
        // signal went, and the watchdog says when the picture is back.)
        let idle = d.slots.isEmpty
        if idle { announce(d.target) }
        // Then whoever was waiting for it: viewers subscribing, a recorder, a client about to be
        // welcomed (which reads it in its welcome, and so was not told just now).
        waiters.forEach { $0(fresh) }
        if !idle { launchSource(d) }
    }

    /// Start `d.source` for the display's encoders, on the worker queue. First any encoder built for
    /// another picture size is replaced (the source may have come back different). Used for the
    /// first viewer and for rebuilt sources alike, so opening a capture device never holds up `queue`.
    private func launchSource(_ d: DisplayRuntime) {
        guard let source = d.source, !d.restarting, !d.running else { return }
        d.restarting = true
        var resized = false
        for (key, slot) in d.slots {
            let size = encodedSize(source, slot)
            // An encoder built for another picture size is replaced, and its viewers told.
            if slot.encoder.config.width != size.width || slot.encoder.config.height != size.height {
                if replaceEncoder(d, key: key, slot: slot, source: source) != nil { resized = true }
            }
        }
        if resized { log("\(d.label): video is now \(source.width)x\(source.height)"); announce(d.target) }
        for slot in d.slots.values where !slot.subscribers.isEmpty { slot.encoder.requestKeyframe() }
        let handler = sourceHandler(d)
        d.work.async { [weak self] in
            let failure: Error?
            do {
                if let reporting = source as? ChangeReportingSource { try reporting.start(reportingChanges: handler) }
                else { try source.start { handler($0, $1, nil) } }
                failure = nil
            } catch { failure = error }
            self?.queue.async {
                guard let self else { return }
                d.restarting = false
                d.lastRestart = hostMicros()
                if let failure {
                    // Reported as a lost signal; the watchdog keeps trying (this is also where a
                    // capture card waits for camera access to be granted).
                    if d.lastStartError != "\(failure)" { d.lastStartError = "\(failure)"; self.log("\(d.label): cannot start video: \(failure)") }
                    if d.source === source { d.source = nil }
                    if !d.signalLost && !d.slots.isEmpty { d.signalLost = true; self.announce(d.target) }
                } else if d.source === source, !d.slots.isEmpty, self.listener != nil {
                    d.lastStartError = nil
                    d.running = true; d.startedAt = hostMicros(); d.lastFrameAt = 0
                } else {
                    // Everyone left while it was starting. Drop it, so that nothing starts this object again
                    // while its stop is still waiting on the worker queue.
                    if d.source === source { d.source = nil }
                    d.work.async { source.stop() }
                }
            }
        }
    }

    private func encodedSize(_ source: FrameSource, _ slot: EncoderSlot) -> (width: Int, height: Int) {
        PictureSize.size(of: (source.width, source.height), slot.quality, step: slot.resolution.step)
    }

    private func encoder(_ codec: VideoCodec, _ quality: StreamQuality, step: Int, for source: FrameSource) throws -> VideoEncoder {
        let size = PictureSize.size(of: (source.width, source.height), quality, step: step)
        return try VideoEncoder(config: .init(codec: codec, width: size.width, height: size.height, fps: source.fps, bitrate: min(config.bitrate, quality.bitrate ?? .max)))
    }

    private func streamInfo(_ d: DisplayRuntime, _ slot: EncoderSlot) -> StreamInfo {
        let c = slot.encoder.config
        return StreamInfo(tid: d.target.tid, stream: Int(slot.stream), codec: slot.codec, width: c.width, height: c.height, fps: c.fps, display: d.id, reduced: slot.resolution.step > 0 ? true : nil)
    }

    /// Swap a slot's encoder for one of the size it should now have. Its viewers get a new `stream` and start again from a keyframe.
    @discardableResult
    private func replaceEncoder(_ d: DisplayRuntime, key: String, slot: EncoderSlot, source: FrameSource) -> EncoderSlot? {
        guard let enc = try? encoder(slot.codec, slot.quality, step: slot.resolution.step, for: source) else { return nil }
        let replacement = EncoderSlot(codec: slot.codec, stream: allocateStream(), encoder: enc, quality: slot.quality, owner: slot.owner)
        // What has been learnt about the path carries over.
        replacement.resolution = slot.resolution; replacement.bitrate = slot.bitrate; replacement.keepingUp = slot.keepingUp
        // (Not the thinned-out frames, though: those were for the old size.)
        enc.minimumInterval = slot.encoder.minimumInterval
        if adaptiveBitrate { enc.setBitrate(replacement.bitrate.current); replacement.appliedBitrate = replacement.bitrate.current }
        enc.onFrame = { [weak self, weak d, weak replacement] frame in
            self?.queue.async { if let self, let d, let replacement { self.distribute(d, replacement, frame) } }
        }
        replacement.subscribers = slot.subscribers
        d.slots[key] = replacement
        syncEncoders(d)
        slot.encoder.invalidate()
        for number in slot.subscribers {
            guard let s = sessions[number] else { continue }
            s.awaitingKeyframe[slot.stream] = nil; s.flight.drop(stream: slot.stream); s.graceUntil[slot.stream] = nil
            s.awaitingKeyframe[replacement.stream] = true
            s.link.send(.stream(streamInfo(d, replacement)))
        }
        return replacement
    }

    /// Send a smaller picture on a path that stays too slow for this one, and a larger one again when
    /// it allows more. Returns true if the slot was replaced.
    private func adaptResolution(_ d: DisplayRuntime, key: String, slot: EncoderSlot, path: ClearClock.Path, now: UInt64) -> Bool {
        guard downscaleBelow > 0, let source = d.source, d.running else { return false }
        let needs = PictureSize.needs(of: (source.width, source.height), slot.quality, fullHD: downscaleBelow)
        let before = slot.resolution, limit = slot.bitrate.current
        guard slot.resolution.update(limit: limit, settled: !slot.bitrate.ramping, needs: needs, pausing: slot.recentPauses.count >= 2, path: path,
                                     lowAfter: downscaleAfter, clearAfter: fullSizeProbeAfter, now: now) != nil else { return false }
        guard let new = replaceEncoder(d, key: key, slot: slot, source: source) else { slot.resolution = before; return false }
        log("\(d.label) \(slot.codec.rawValue): path allows \(limit / 1000) kbit/s, sending \(new.encoder.config.width)x\(new.encoder.config.height)")
        return true
    }

    // MARK: quality and resolution chosen by a viewer

    /// What `view.quality` asks for, as an encoder's setting: nothing the display already is.
    private func streamQuality(_ session: Session, _ t: TargetRuntime, for source: FrameSource) -> StreamQuality {
        var q = session.quality[t.tid] ?? .automatic
        if let w = q.width, w >= source.width { q.width = nil }
        if let h = q.height, h >= source.height { q.height = nil }
        if let b = q.bitrate, b >= config.bitrate { q.bitrate = nil }
        return q
    }

    private func chooseQuality(_ session: Session, _ t: TargetRuntime, _ v: ViewQuality) {
        // Rounded, so that viewers with nearly the same wish share an encoder.
        session.quality[t.tid] = StreamQuality(width: v.width.map { min(max($0, 320), 16384) & ~15 }, height: v.height.map { min(max($0, 180), 16384) & ~1 },
                                               bitrate: v.bitrate.map { min(max($0, 500_000), 1_000_000_000) / 100_000 * 100_000 }, fixedSize: v.fixedSize ?? false)
        guard let index = session.viewing[t.tid], let codecs = session.codecs[t.tid] else { return }       // for when it subscribes
        let d = t.displays[index]
        guard let source = d.source, let (key, slot) = d.slots.first(where: { $0.value.subscribers.contains(session.number) }) else { return }
        session.isolations = 0
        guard slot.quality == streamQuality(session, t, for: source) else { subscribe(session, t, to: d, source: source, codecs: codecs); return }
        // The same as before: the person wants it tried again now.
        guard slot.bitrate.current < slot.bitrate.maximum || slot.resolution.step > 0 else { return }
        slot.bitrate = BitrateController(maximum: slot.bitrate.maximum, start: max(slot.bitrate.current, 6_000_000))
        slot.recentPauses.removeAll(); slot.encoder.frameDivisor = 1
        if slot.resolution.step > 0 {
            let before = slot.resolution
            slot.resolution = ResolutionController()
            if replaceEncoder(d, key: key, slot: slot, source: source) == nil { slot.resolution = before }
        }
    }

    private func chooseMode(_ session: Session, _ t: TargetRuntime, _ r: DisplayModeRequest) {
        guard let d = r.display.map({ id in t.displays.first { $0.id == id } }) ?? t.displays.first else { fail(session, "no_display", "\(t.config.name) has no such display"); return }
        guard let switcher = d.switcher else { fail(session, "display_mode", "\(d.name)'s resolution cannot be set from here"); return }
        // It changes what everyone sees, the person at the machine included, so it goes with control.
        guard session.audience == .people, t.controller == nil || t.controller == session.number else {
            fail(session, "no_control", "the resolution is for whoever controls \(t.config.name) to choose"); return
        }
        if let m = r.mode, !d.modes.contains(m) { fail(session, "display_mode", "\(d.name) has no resolution \(m.width)×\(m.height)"); return }
        guard r.mode != nil || d.modeOwner != nil else { return }
        if let m = r.mode, m == d.mode { if d.modeOwner != nil { d.modeOwner = session.number; d.modeOwnerGone = nil }; return }
        log("\(who(session)): resolution of \(d.label) set to \(r.mode.map { "\($0.width)x\($0.height)" } ?? "its own")")
        d.modeOwner = r.mode == nil ? nil : session.number; d.modeOwnerGone = nil
        setMode(d, switcher, r.mode, for: session)
    }

    private func setMode(_ d: DisplayRuntime, _ switcher: DisplayModeSwitching, _ mode: DisplayMode?, for session: Session?) {
        d.work.async { [weak self, weak session] in
            let result = Result { try switcher.set(mode) }
            let now = switcher.current()
            self?.queue.async {
                guard let self else { return }
                if case .failure(let error) = result {
                    self.log("\(d.label): \(error)")
                    if let session { self.fail(session, "display_mode", "\(error)") }
                    if mode != nil, now == d.mode { d.modeOwner = nil }
                }
                guard self.listener != nil else { return }
                let changed = now != d.mode
                d.mode = now
                // The picture has another size now: capture it afresh, without waiting for the source to notice.
                if changed, d.source != nil { self.restartSource(d) }
                self.announce(d.target)
            }
        }
    }

    /// A display goes back to its own resolution when whoever chose another has gone.
    private func restoreModes(now: UInt64) {
        for d in allDisplays {
            guard let owner = d.modeOwner, let switcher = d.switcher else { continue }
            if let s = sessions[owner], s.viewing[d.target.tid] == d.index { d.modeOwnerGone = nil; continue }
            guard let gone = d.modeOwnerGone else { d.modeOwnerGone = now; continue }
            guard now > gone, now - gone >= modeGrace else { continue }
            log("\(d.label): whoever chose its resolution has left; putting its own back")
            d.modeOwner = nil; d.modeOwnerGone = nil
            setMode(d, switcher, nil, for: nil)
        }
    }

    /// A stream number that no live encoder is using (0 is never issued).
    private func allocateStream() -> UInt16 {
        let inUse = Set(allDisplays.flatMap { $0.slots.values.map(\.stream) } + targets.filter { $0.audioSource != nil || $0.audioStarting }.map(\.audioStream))
        repeat { nextStream = nextStream == UInt16.max ? 1 : nextStream + 1 } while inUse.contains(nextStream)
        return nextStream
    }

    /// A new shared encoder for a display, not yet in its slot table.
    private func makeSlot(_ d: DisplayRuntime, _ codec: VideoCodec, _ quality: StreamQuality = .automatic, source: FrameSource) throws -> EncoderSlot {
        let enc = try encoder(codec, quality, step: 0, for: source)
        let slot = EncoderSlot(codec: codec, stream: allocateStream(), encoder: enc, quality: quality)
        if adaptiveBitrate { enc.setBitrate(slot.bitrate.current); slot.appliedBitrate = slot.bitrate.current }   // begin at the controller's starting point
        enc.onFrame = { [weak self, weak d, weak slot] frame in
            self?.queue.async { if let self, let d, let slot { self.distribute(d, slot, frame) } }
        }
        return slot
    }

    /// Show one display of a target to a viewer, in place of whichever of its displays it was watching.
    private func subscribe(_ session: Session, _ t: TargetRuntime, display: String?, codecs: [VideoCodec]) {
        guard let d = display.map({ id in t.displays.first { $0.id == id } }) ?? t.displays.first else {
            fail(session, "no_display", "target \(t.config.id) has no display \(MatrixServer.displayName(display ?? "", limit: 40))"); return
        }
        session.subscribeRequests[t.tid, default: 0] += 1
        let request = session.subscribeRequests[t.tid]
        // A viewer arriving at this Mac wakes its screen first, so that the source is built for (and
        // the first frames show) a display that is on. Once per wake window: a viewer asking again
        // while there is no picture should not restart the wait each time.
        if t.wakesDisplays && t.wakingUntil == 0 { wakeDisplays(t, reason: "Matrix: viewer \(who(session)) connected") }
        withSource(d) { [weak self, weak session] source in
            // The answer may come a moment later: by then the client may have gone, or asked for something else.
            guard let self, let session, self.sessions[session.number] === session, session.subscribeRequests[t.tid] == request else { return }
            guard let source else { self.fail(session, "no_signal", "\(d.label) has no video source"); return }
            self.subscribe(session, t, to: d, source: source, codecs: codecs)
        }
    }

    private func subscribe(_ session: Session, _ t: TargetRuntime, to d: DisplayRuntime, source: FrameSource, codecs: [VideoCodec]) {
        // Settle on the new stream before touching the existing subscription, so a request that
        // cannot be met leaves the client with what it had.
        var chosen: EncoderSlot?
        var created = false
        var quality = streamQuality(session, t, for: source)
        if quality != .automatic, !codecs.contains(where: { d.slots[EncoderSlot.key($0, quality)] != nil }),
           d.slots.values.filter({ $0.quality != .automatic && $0.owner == nil && $0.subscribers != [session.number] }).count >= maxChosenEncoders {
            log("\(d.label): too many different qualities at once; \(session.clientId) gets the automatic one")
            quality = .automatic
        }
        session.codecs[t.tid] = codecs
        for codec in codecs {
            if let slot = d.slots[EncoderSlot.key(codec, quality)] { chosen = slot; break }
            do { chosen = try makeSlot(d, codec, quality, source: source); created = true; break }
            catch { log("\(d.label): cannot encode \(codec.rawValue): \(error)") }
        }
        guard let slot = chosen else { fail(session, "no_codec", "no codec in common"); return }
        unsubscribe(session, t, keeping: slot, on: d)
        d.slots[slot.key] = slot
        slot.subscribers.insert(session.number)
        session.awaitingKeyframe[slot.stream] = true
        session.viewing[t.tid] = d.index
        if t.controller == session.number { syncPointerDisplay(t) }
        syncEncoders(d)
        launchSource(d)             // no-op if it is already running or starting
        applyViewRates(d)
        watchClosely()
        session.link.send(.stream(streamInfo(d, slot)))
        // A new encoder starts with a keyframe anyway. Joining a running one needs a fresh keyframe;
        // the request is rate limited, and `distribute` asks again while this viewer is still waiting.
        if !created { requestKeyframe(slot) }
    }

    /// Take a viewer off every stream of a target, except `kept`, which is (or is about to be) a
    /// stream of `keptDisplay`. A display left with nobody watching, and not recorded, stops capturing.
    private func unsubscribe(_ session: Session, _ t: TargetRuntime, keeping kept: EncoderSlot? = nil, on keptDisplay: DisplayRuntime? = nil) {
        for d in t.displays {
            for (key, slot) in d.slots where slot !== kept && slot.subscribers.contains(session.number) {
                drop(session.number, from: slot, key: key, of: d, stoppingIdle: d !== keptDisplay)
            }
        }
        if kept == nil {
            session.viewing[t.tid] = nil
            if t.controller == session.number { syncPointerDisplay(t) }
        }
    }

    /// Remove one subscriber (a session, or the recorder) from a stream, and the stream with its last one.
    private func drop(_ number: Int, from slot: EncoderSlot, key: String, of d: DisplayRuntime, stoppingIdle: Bool = true) {
        slot.subscribers.remove(number)
        if let s = sessions[number] {
            s.awaitingKeyframe[slot.stream] = nil; s.graceUntil[slot.stream] = nil
            s.flight.drop(stream: slot.stream)
        }
        guard slot.subscribers.isEmpty else { return }
        d.slots[key] = nil; syncEncoders(d)
        slot.encoder.invalidate()
        if d.slots.isEmpty && stoppingIdle { stopVideo(d) }
    }

    private func syncEncoders(_ d: DisplayRuntime) {
        d.encodersLock.lock(); d.activeEncoders = d.slots.values.map(\.encoder); d.encodersLock.unlock()
    }

    /// Lower a stream's bitrate while its slowest viewer cannot keep up, and restore it afterwards.
    /// The encoder is shared, so one slow viewer lowers quality for everyone on the same codec.
    private func adaptBitrates(now: UInt64) {
        for d in allDisplays {
            for (key, slot) in d.slots {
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
                // One viewer far slower than the rest should not set the quality for all of them. A
                // recording counts among the rest: it has no path to be slow on, and should not be
                // made worse for one viewer's sake.
                let content = comfortable + (slot.recorded ? 1 : 0)
                if slot.owner == nil, struggling.count == 1, content == slot.subscribers.count - 1, content >= 1 {
                    if slot.laggard != struggling[0] { slot.laggard = struggling[0]; slot.laggardSince = now }
                    else if now - slot.laggardSince >= isolateAfter, let s = sessions[struggling[0]], isolate(s, d, from: slot) { continue }
                } else { slot.laggard = nil }
                if slot.owner != nil, rejoin(d, slot, delay: worstDelay, now: now) { continue }
                let dropped = slot.droppedSinceUpdate; slot.droppedSinceUpdate = false
                if dropped { slot.recentPauses.append(now) }
                slot.recentPauses.removeAll { now > $0 && now - $0 > 8_000_000 }
                // Whether the encoder is really using what the path allows. (While little changes on the screen
                // it is given less, below, and then never comes near that.)
                let loaded = slot.outputRate > Double(slot.bitrate.current) * 0.6
                if let bitrate = slot.bitrate.update(delay: worstDelay, deliveryRate: rate, dropped: dropped, loaded: loaded, nowMicros: now) {
                    if MatrixServer.worthLogging(bitrate: bitrate, last: slot.loggedBitrate, maximum: slot.bitrate.maximum) {
                        slot.loggedBitrate = bitrate
                        log("\(d.label) \(slot.codec.rawValue): bitrate limit now \(bitrate / 1000) kbit/s")
                    }
                }
                // The encoder spends whatever it is given, even when only a cursor blinks. Give it
                // less while little of the picture is changing; the path's limit still applies on top.
                d.encodersLock.lock(); let activity = d.activity; d.encodersLock.unlock()
                let share = activity < 0.07 ? 0.15 : activity < 0.3 ? 0.45 : 1.0
                let wanted = min(slot.bitrate.current, max(slot.bitrate.minimum, Int(Double(slot.bitrate.maximum) * share)))
                if wanted != slot.appliedBitrate { slot.appliedBitrate = wanted; slot.encoder.setBitrate(wanted) }
                let path: ClearClock.Path = worstDelay > slot.bitrate.congestedAbove || dropped ? .congested : worstDelay < slot.bitrate.clearBelow ? .clear : .busy
                if adaptResolution(d, key: key, slot: slot, path: path, now: now) { continue }
                adaptFrameRate(d, slot, path: path, now: now)
            }
        }
    }

    /// The limit moves in small steps, up and down, for as long as someone watches. The log gets
    /// the ones that matter: half or double what it last said, and back at the most there is.
    static func worthLogging(bitrate: Int, last: Int, maximum: Int) -> Bool {
        last == 0 || bitrate * 2 <= last || bitrate >= last * 2 || (bitrate == maximum && last != maximum)
    }

    /// Move a viewer that cannot keep up onto an encoder of its own, and let the shared one return to full quality.
    private func isolate(_ session: Session, _ d: DisplayRuntime, from shared: EncoderSlot) -> Bool {
        guard let source = d.source, d.slots.values.filter({ $0.owner != nil }).count < maxPrivateEncoders else { return false }
        let start = session.flight.deliveryRate(now: hostMicros()).map { Int($0 * 0.7) } ?? shared.bitrate.minimum * 2
        // The private stream starts at the size the shared one had been reduced to, if it had: this is the viewer that needed that.
        guard let enc = try? encoder(shared.codec, shared.quality, step: shared.resolution.step, for: source) else { return false }
        let slot = EncoderSlot(codec: shared.codec, stream: allocateStream(), encoder: enc, quality: shared.quality, owner: session.number, start: start)
        slot.resolution = shared.resolution
        session.isolations += 1
        enc.setBitrate(slot.bitrate.current); slot.appliedBitrate = slot.bitrate.current
        enc.onFrame = { [weak self, weak d, weak slot] frame in
            self?.queue.async { if let self, let d, let slot { self.distribute(d, slot, frame) } }
        }
        shared.subscribers.remove(session.number)
        session.awaitingKeyframe[shared.stream] = nil
        session.flight.drop(stream: shared.stream)
        shared.laggard = nil
        // The viewers left on the shared encoder were fine: give them their quality back at once.
        shared.bitrate = BitrateController(maximum: shared.encoder.config.bitrate, start: max(shared.bitrate.current, shared.encoder.config.bitrate * 6 / 10))
        shared.encoder.frameDivisor = 1
        d.slots[slot.key] = slot
        slot.subscribers.insert(session.number)
        session.awaitingKeyframe[slot.stream] = true
        syncEncoders(d)
        log("\(d.label): \(session.clientId) is much slower than the other viewers; giving it its own \(slot.codec.rawValue) stream")
        session.link.send(.stream(streamInfo(d, slot)))
        applyViewRates(d)
        // And the viewers who were fine get the full-size picture back straight away.
        if shared.resolution.step > 0 {
            shared.resolution = ResolutionController()
            replaceEncoder(d, key: shared.key, slot: shared, source: source)
        }
        return true
    }

    /// The reverse: a viewer whose path has recovered goes back to the encoder the others share. The
    /// more often it has fallen behind there, the longer it must have kept up. True if it moved.
    private func rejoin(_ d: DisplayRuntime, _ slot: EncoderSlot, delay: Double, now: UInt64) -> Bool {
        guard let number = slot.owner, let session = sessions[number], let shared = d.slots[EncoderSlot.key(slot.codec, slot.quality)] else { return false }
        let enough = slot.resolution.step <= shared.resolution.step && Double(slot.bitrate.current) >= Double(shared.bitrate.current) * 0.9
        slot.keepingUp.tick(enough && delay < slot.bitrate.clearBelow ? .clear : delay > slot.bitrate.congestedAbove ? .congested : .busy, now: now)
        guard enough, slot.keepingUp.micros >= rejoinAfter << UInt64(min(max(session.isolations - 1, 0), 4)) else { return false }
        drop(number, from: slot, key: slot.key, of: d, stoppingIdle: false)
        shared.subscribers.insert(number)
        session.awaitingKeyframe[shared.stream] = true
        log("\(d.label): \(session.clientId) keeps up again; it shares the \(slot.codec.rawValue) stream")
        session.link.send(.stream(streamInfo(d, shared)))
        applyViewRates(d)
        requestKeyframe(shared)
        return true
    }

    /// Busy content has a floor below which the encoder cannot go at full frame rate. When the path
    /// is congested and the encoder is producing well over what was asked for, halve the work by
    /// encoding fewer frames; give them back once the path has been clear for a while.
    private func adaptFrameRate(_ d: DisplayRuntime, _ slot: EncoderSlot, path: ClearClock.Path, now: UInt64) {
        if slot.lastRateUpdate == 0 { slot.lastRateUpdate = now; return }
        let elapsed = Double(now - slot.lastRateUpdate) / 1e6
        if elapsed >= 0.2 {
            let instant = Double(slot.bytesSinceUpdate) * 8 / elapsed
            slot.outputRate = slot.outputRate == 0 ? instant : slot.outputRate * 0.6 + instant * 0.4
            slot.bytesSinceUpdate = 0; slot.lastRateUpdate = now
        }
        let divisor = slot.encoder.frameDivisor
        slot.clearForRate.tick(path, now: now)
        guard now - slot.lastDivisorChange >= 1_000_000 else { return }
        if path == .congested && slot.outputRate > Double(max(1, slot.appliedBitrate)) * 1.3 && divisor < 6 {
            slot.encoder.frameDivisor = divisor + 1; slot.lastDivisorChange = now
            log("\(d.label) \(slot.codec.rawValue): encoding every \(divisor + 1)\(divisor + 1 == 2 ? "nd" : divisor + 1 == 3 ? "rd" : "th") frame")
        } else if divisor > 1, slot.clearForRate.micros >= 3_000_000 {
            slot.encoder.frameDivisor = divisor - 1; slot.lastDivisorChange = now; slot.clearForRate.reset()
            log("\(d.label) \(slot.codec.rawValue): encoding every \(divisor - 1 == 1 ? "frame" : "\(divisor - 1) frames")")
        }
    }

    // MARK: frame rate

    /// This Mac is in Low Power Mode: nobody gets more than `ViewRates.lowPower` frames a second.
    /// Replaceable for tests.
    public var lowPowerMode: () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }

    /// Encode each of a display's streams no more often than its viewers want (the most any of
    /// them wants; a recording wants every frame), and where the source can, capture no more often
    /// than its streams need.
    private func applyViewRates(_ d: DisplayRuntime) {
        guard let source = d.source else { return }
        let cap = lowPowerMode() ? ViewRates.lowPower : nil
        var capture = 0.0
        for slot in d.slots.values {
            let wishes = slot.subscribers.compactMap { n -> Double? in
                guard n != EncoderSlot.recorder, let s = sessions[n] else { return nil }
                return s.maxFps[d.target.tid] ?? source.fps
            }
            let wanted = ViewRates.rate(source: source.fps, wishes: slot.recorded ? wishes + [source.fps] : wishes, cap: cap)
            capture = max(capture, wanted)
            let interval: UInt64 = wanted >= source.fps - 0.5 ? 0 : UInt64(1e6 / wanted)
            if slot.encoder.minimumInterval != interval { slot.encoder.minimumInterval = interval }
        }
        if let adjustable = source as? RateAdjustableSource, capture > 0, d.captureRate != capture {
            d.captureRate = capture
            adjustable.setFrameRate(capture)
        }
    }

    /// Run the watchdog at `watchInterval` or `idleWatchInterval`. On the server's queue.
    private func watch(closely: Bool) {
        guard let watchdog, closely != watchingClosely else { return }
        watchingClosely = closely
        let interval = closely ? watchInterval : idleWatchInterval
        // The idle beat need not be punctual: leeway lets macOS fold it in with other wake-ups.
        watchdog.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * (closely ? 50 : 250))))
    }

    /// Something has started that the watchdog keeps an eye on: back to the quick beat at once.
    private func watchClosely() { watch(closely: true) }

    /// Whether anything is going on that needs the quick beat.
    private var needsCloseWatch: Bool {
        allDisplays.contains { !$0.slots.isEmpty || $0.restarting || $0.recorder != nil || !$0.sourceWaiters.isEmpty || $0.modeOwner != nil }
            || targets.contains { t in t.controller.flatMap { sessions[$0] }.map { restricted($0, t) } ?? false }
            || targets.contains { $0.wakingUntil != 0 || !$0.audioListeners.isEmpty || $0.config.record }
    }

    /// Tell viewers when a target that should be producing video goes quiet (cable pulled, source asleep).
    private func checkSignals() {
        defer { watch(closely: needsCloseWatch) }
        let now = hostMicros()
        if adaptiveBitrate { adaptBitrates(now: now) }
        // A viewer waiting for a keyframe normally gets asked for again as frames go by. On a still
        // picture no frames go by, so ask from here too. A recorder waiting for one to begin a file is
        // asked for here alone.
        let recordKeyframeEvery = UInt64((config.recording ?? RecordingConfig()).keyframeSeconds * 1e6)
        for d in allDisplays {
            for slot in d.slots.values {
                // Keyframes are otherwise made only when a viewer needs one. A recording needs them
                // regularly: they are where playback can seek to and where a new file can begin.
                if slot.recorded, now > slot.lastKeyframeRequest, now - slot.lastKeyframeRequest > recordKeyframeEvery,
                   now > slot.lastKeyframeAt, now - slot.lastKeyframeAt > recordKeyframeEvery { requestKeyframe(slot) }
                let waiting = (slot.recorded && slot.recorderWaiting) || slot.subscribers.contains { n in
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
        watchApps(now: now)
        restoreModes(now: now)
        // A display that is to be recorded but had no picture to record (no permission yet, no card) is tried again.
        // (How often the source itself is tried is `withSource`'s business.)
        for d in allDisplays where d.recorder != nil && !d.slots.values.contains(where: \.recorded) {
            if now > d.recordAttachAt && now - d.recordAttachAt > restartInterval { attachRecorder(d) }
        }
        // A recording the configuration asks for that had to stop begins again when it can.
        for t in targets where t.config.record {
            for d in t.displays where d.recorder == nil && !d.recordResuming && now > d.recordStoppedAt {
                let wait = min(3_600_000_000, recordRetryInterval << UInt64(min(max(d.recordStops, 1) - 1, 16)))
                if now - d.recordStoppedAt > wait { resumeRecording(d) }
            }
        }
        for d in allDisplays where !d.slots.isEmpty {
            applyViewRates(d)
            // Judged by frames arriving from the source, not frames sent: an unchanging screen sends nothing.
            d.encodersLock.lock(); let arrived = d.sourceFrameAt; d.encodersLock.unlock()
            // Before the first frame the start time stands in for it. Once the signal has been declared
            // lost, though, only a real frame counts: a source that restarts without a picture is not "back".
            let last = d.signalLost ? arrived : max(arrived, d.startedAt)
            let silent = !d.running || last == 0 || (now > last && now - last > signalTimeout)
            if d.restarting { continue }                    // a start is in progress; judge it when it has finished
            if silent && !d.signalLost {
                d.signalLost = true; d.lastRestart = now
                log("\(d.label): no signal")
                announce(d.target)
            } else if silent && now > d.lastRestart && now - d.lastRestart > restartDelay(d) {
                d.lastRestart = now
                restartSource(d)
            } else if !silent && d.signalLost {
                d.signalLost = false
                log("\(d.label): signal is back")
                announce(d.target)
            }
        }
        for t in targets where t.wakingUntil != 0 {
            // A display that could not be built while it was dark is tried again on the quick
            // schedule, whether or not a viewer happens to ask just then: viewers who were refused
            // are told when it is there (`installRebuiltSource`), and ask again.
            for d in t.displays where d.source == nil && !d.restarting && d.buildFailures > 0 && now >= d.nextBuildAt { restartSource(d) }
            finishWaking(t, now: now)
        }
        // Audio that has gone quiet (card unplugged) is rebuilt the same way.
        for t in targets where !t.audioListeners.isEmpty && !t.audioStarting {
            let last = max(t.audioPacketAt, t.audioStartedAt)
            let quiet = t.audioSource == nil || (now > last && now - last > 3_000_000)
            if quiet && now > t.audioRestartAt && now - t.audioRestartAt > 3_000_000 { t.audioRestartAt = now; startAudio(t) }
        }
    }

    // MARK: recording

    private func record(_ session: Session, _ t: TargetRuntime, _ r: RecordRequest) {
        guard clientsMayRecord else { fail(session, "no_recording", "\(config.name) does not let viewers start or stop recordings"); return }
        var chosen = t.displays
        if let id = r.display {
            guard let d = t.displays.first(where: { $0.id == id }) else {
                fail(session, "no_display", "target \(t.config.id) has no display \(MatrixServer.displayName(id, limit: 40))"); return
            }
            chosen = [d]
        }
        // What the configuration says is always recorded stays recorded: that is the server owner's decision.
        guard r.on || !t.config.record else { fail(session, "no_recording", "\(t.config.id) is always recorded; only the server's configuration can change that"); return }
        let changing = chosen.filter { ($0.recorder != nil) != r.on }
        guard !changing.isEmpty else { return }
        let asker = who(session)
        guard r.on else {
            log("\(asker): recording of \(changing.map(\.label).joined(separator: ", ")) stopped")
            changing.forEach(stopRecording)
            announce(t)             // everyone watching is told, not only whoever asked
            return
        }
        // Not onto a disk that is nearly full. The disk is asked on the recordings' queue, never this one.
        recordings.checkSpace { [weak self, weak session] problem in
            self?.queue.async {
                guard let self, self.listener != nil else { return }
                if let problem {
                    self.log("\(asker): recording of \(changing.map(\.label).joined(separator: ", ")) not started: \(problem)")
                    if let session, self.sessions[session.number] === session { self.fail(session, "no_recording", "\(self.config.name) cannot record now: \(problem)") }
                    return
                }
                let starting = changing.filter { $0.recorder == nil }
                guard !starting.isEmpty else { return }
                self.log("\(asker): recording of \(starting.map(\.label).joined(separator: ", ")) started")
                starting.forEach(self.startRecording)
                self.announce(t)    // everyone watching is told, not only whoever asked
            }
        }
    }

    private func startRecording(_ d: DisplayRuntime) {
        guard d.recorder == nil else { return }
        watchClosely()
        let recorder = StreamRecorder(store: recordings, target: d.target.config.id, display: d.id,
                                      segment: (config.recording ?? RecordingConfig()).segmentMinutes * 60)
        recorder.log = { [weak self] line in self?.log(line) }
        recorder.onNeedKeyframe = { [weak self, weak d] in
            self?.queue.async { if let self, let slot = d?.slots.values.first(where: \.recorded) { slot.recorderWaiting = true; self.requestKeyframe(slot) } }
        }
        recorder.onStopped = { [weak self, weak d, weak recorder] why in
            self?.queue.async { if let self, let d, let recorder { self.recordingStopped(d, recorder, why) } }
        }
        d.recorder = recorder
        d.recordStartedAt = hostMicros()
        attachRecorder(d)
    }

    /// A recorder gave up (the disk is nearly full, or cannot be written). The recording is over,
    /// and everyone who can see the target is told so and why: a recording that has quietly
    /// stopped is worse than none. One the configuration asks for is tried again later.
    private func recordingStopped(_ d: DisplayRuntime, _ recorder: StreamRecorder, _ why: String) {
        guard d.recorder === recorder else { return }
        let now = hostMicros()
        // Stopping soon after starting, again and again, is a disk that is not getting better:
        // the next try waits longer, and viewers are not told each time.
        d.recordStops = now - d.recordStartedAt < recordRetryInterval ? d.recordStops + 1 : 1
        d.recordStoppedAt = now
        stopRecording(d)
        log("\(d.label): recording stopped: \(why)")
        announce(d.target)
        guard d.recordStops == 1 else { return }
        let what = d.target.displays.count > 1 ? "\(d.name) of \(d.target.config.name)" : d.target.config.name
        broadcast(d.target) { _ in .error(ErrorInfo(code: "recording_stopped", message: "the recording of \(what) has stopped: \(why)")) }
    }

    /// Begin a recording the configuration asks for again, if the disk now has room for it.
    private func resumeRecording(_ d: DisplayRuntime) {
        d.recordResuming = true
        recordings.checkSpace { [weak self, weak d] problem in
            self?.queue.async {
                guard let self, let d else { return }
                d.recordResuming = false
                guard self.listener != nil, d.recorder == nil else { return }
                if problem != nil { d.recordStoppedAt = hostMicros(); return }          // still no room: ask again later
                self.log("\(d.label): recording again")
                self.startRecording(d)
                self.announce(d.target)
            }
        }
    }

    /// Give a display's recorder a stream: the one its viewers already share, so that nothing is
    /// encoded twice, or one started for the recorder when nobody is watching.
    private func attachRecorder(_ d: DisplayRuntime) {
        guard d.recorder != nil, listener != nil, !d.slots.values.contains(where: \.recorded) else { return }
        d.recordAttachAt = hostMicros()
        withSource(d) { [weak self, weak d] source in
            // No picture yet: the watchdog tries again.
            guard let self, let d, let source, d.recorder != nil, self.listener != nil, !d.slots.values.contains(where: \.recorded) else { return }
            self.attachRecorder(d, source: source)
        }
    }

    private func attachRecorder(_ d: DisplayRuntime, source: FrameSource) {
        // 4:2:0 for preference, which every player reads.
        var slot = [VideoCodec.hevc, .h264, .hevc422].lazy.compactMap { d.slots[EncoderSlot.key($0)] }.first
        let shared = slot != nil
        if slot == nil { slot = [VideoCodec.hevc, .h264].lazy.compactMap { try? self.makeSlot(d, $0, source: source) }.first }
        guard let slot else { return }
        slot.subscribers.insert(EncoderSlot.recorder)
        d.slots[slot.key] = slot
        syncEncoders(d)
        launchSource(d)             // no-op if it is already running or starting
        // A file begins at a keyframe: a new encoder opens with one, a running one is asked (and asked
        // again by the watchdog, since requests are rate limited).
        if shared { slot.recorderWaiting = true; requestKeyframe(slot) }
    }

    private func stopRecording(_ d: DisplayRuntime) {
        guard let recorder = d.recorder else { return }
        d.recorder = nil
        for (key, slot) in d.slots where slot.recorded { drop(EncoderSlot.recorder, from: slot, key: key, of: d) }
        recorder.finish()
    }

    private func stopVideo(_ d: DisplayRuntime) {
        if d.signalLost { d.signalLost = false; announce(d.target) }
        if d.running, let source = d.source {
            d.running = false
            d.work.async { source.stop() }           // same serial queue as every start, so the order holds
        }
        for slot in d.slots.values { slot.encoder.invalidate() }
        d.slots.removeAll(); syncEncoders(d)
    }

    /// A client asks for a keyframe: it shows nothing until one comes, and may ask only once. So a
    /// request too soon after the last one is put off, not dropped.
    private func keyframeAsked(_ slot: EncoderSlot) {
        let now = hostMicros(), since = now > slot.lastKeyframeRequest ? now - slot.lastKeyframeRequest : 0
        guard since < keyframeMinInterval else { requestKeyframe(slot); return }
        guard !slot.keyframeOwed else { return }
        slot.keyframeOwed = true
        queue.asyncAfter(deadline: .now() + .microseconds(Int(keyframeMinInterval - since) + 1000)) { [weak self, weak slot] in
            guard let self, let slot else { return }
            slot.keyframeOwed = false
            // One made since then will do.
            if slot.lastKeyframeAt <= now { self.requestKeyframe(slot) }
        }
    }

    private func requestKeyframe(_ slot: EncoderSlot) {
        let now = hostMicros()
        guard now - slot.lastKeyframeRequest >= keyframeMinInterval else { return }
        slot.lastKeyframeRequest = now
        slot.encoder.requestKeyframe()
    }

    private func distribute(_ d: DisplayRuntime, _ slot: EncoderSlot, _ frame: EncodedFrame) {
        guard d.slots[slot.key] === slot else { return }
        d.lastFrameAt = hostMicros()
        slot.seq &+= 1
        slot.bytesSinceUpdate += frame.data.count
        if frame.isKeyframe { stats.keyframes += 1; slot.lastKeyframeAt = d.lastFrameAt; slot.recorderWaiting = false }
        // The recorder takes the frame as the viewers get it, and writes it on a queue of its own.
        if slot.recorded { d.recorder?.append(frame, stream: slot.stream, codec: slot.codec) }
        // The same bytes go to every viewer, except that a viewer resuming after a gap gets the discontinuity flag.
        var plain: Data?, resuming: Data?
        let base: UInt8 = frame.isKeyframe ? VideoFrame.flagKeyframe : 0
        func packet(_ flags: UInt8) -> Data {
            VideoFrame(stream: slot.stream, seq: slot.seq, ptsMicros: frame.ptsMicros, flags: flags, payload: frame.data).encode()
        }
        var needKeyframe = false
        let now = d.lastFrameAt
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

/// How many frames a second a stream is encoded at, from what its viewers want.
public enum ViewRates {
    /// The fewest a viewer can ask for.
    public static let lowest = 5.0
    /// The most anyone gets while the server Mac is in Low Power Mode.
    public static let lowPower = 30.0

    /// The most any viewer wants (nobody watching: the source's rate), no more than the source
    /// gives, and no more than `cap`.
    public static func rate(source: Double, wishes: [Double], cap: Double?) -> Double {
        let wanted = min(source, wishes.max() ?? source)
        return max(min(lowest, source), cap.map { min(wanted, $0) } ?? wanted)
    }
}

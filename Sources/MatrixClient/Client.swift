import Foundation
import Network
import MatrixProtocol
import MatrixCrypto
import MatrixTransport

/// A way to reach a server. One server may have several (each address it was seen at, a relay);
/// its pinned key is the same over all of them, so whichever answers is that server or fails the handshake.
public enum Route: Equatable, Sendable {
    /// Straight to the server's own listener. Its TLS certificate, if any, is not checked: the pinned server key is.
    case direct(host: String, port: UInt16, tls: Bool)
    /// Through a relay, which joins this client to a connection the server parked in `room`
    /// (`RelayRoom.name`). A relay is a public server that is not trusted with anything: its
    /// certificate is checked, and a connection through one is only made with the server's key pinned.
    case relay(host: String, port: UInt16, tls: Bool, room: String)

    public var host: String { switch self { case .direct(let h, _, _), .relay(let h, _, _, _): return h } }
    public var isRelay: Bool { if case .relay = self { return true }; return false }
    static let relayPrefix = "/v1/client/"

    /// From the parts a pairing link or a saved server holds: a path under `/v1/client/` means a relay.
    public init(host: String, port: UInt16, tls: Bool, path: String) {
        self = path.hasPrefix(Route.relayPrefix) ? .relay(host: host, port: port, tls: tls, room: String(path.dropFirst(Route.relayPrefix.count)))
                                                 : .direct(host: host, port: port, tls: tls)
    }
}

/// Client side of a Matrix session, shared by the native viewer, the probe and tests.
/// Callbacks run on `queue`.
public final class MatrixClient {
    public struct Options {
        public var host: String
        public var port: UInt16
        public var name: String
        public var kind: String
        public var identity: DeviceIdentity
        /// Server static key to require. Nil accepts any server (only sensible for a first pairing on a trusted network).
        public var pinnedServerKey: Data?
        /// The pinned key came from somewhere trustworthy: a pairing link, or an earlier pairing.
        /// Otherwise (Bonjour, an address typed in) a pairing request asks the server to prove, by
        /// the code on its screen, that it is the Mac the person is looking at, and `welcome` without
        /// that proof ends the session.
        public var trustsServerKey = false
        public var pairToken: String?
        /// Without a token, ask the server to pair (a person at the server approves it).
        public var pairRequest = false
        /// Connect with `wss://`. The certificate is not checked; the pinned server key authenticates the server.
        public var tls: Bool
        /// WebSocket path. "/" for a direct connection; a relay uses `/v1/client/<room>`.
        public var path: String
        /// Check the TLS certificate against the system trust store. Set for relays, which are public
        /// servers; a direct connection relies on the pinned server key alone.
        public var verifyCertificate: Bool
        public init(host: String, port: UInt16, name: String, kind: String, identity: DeviceIdentity, pinnedServerKey: Data? = nil, pairToken: String? = nil,
                    tls: Bool = false, path: String = "/", verifyCertificate: Bool = false) {
            self.host = host; self.port = port; self.name = name; self.kind = kind; self.identity = identity
            self.pinnedServerKey = pinnedServerKey; self.pairToken = pairToken; self.tls = tls
            self.path = path.isEmpty ? "/" : path; self.verifyCertificate = verifyCertificate
        }

        public init(route: Route, name: String, kind: String, identity: DeviceIdentity, pinnedServerKey: Data? = nil, pairToken: String? = nil) {
            switch route {
            case .direct(let host, let port, let tls):
                self.init(host: host, port: port, name: name, kind: kind, identity: identity, pinnedServerKey: pinnedServerKey, pairToken: pairToken, tls: tls)
            case .relay(let host, let port, let tls, let room):
                self.init(host: host, port: port, name: name, kind: kind, identity: identity, pinnedServerKey: pinnedServerKey, pairToken: pairToken, tls: tls,
                          path: Route.relayPrefix + room, verifyCertificate: true)
            }
        }

        /// How these options reach the server.
        public var route: Route { Route(host: host, port: port, tls: tls, path: path) }

        /// Parse a pairing link: `matrix://host:port?pk=<key>&token=<token>[&tls=1]`.
        public init?(link: String, name: String, kind: String, identity: DeviceIdentity) {
            guard let c = URLComponents(string: link), let host = c.host, let port = c.port, UInt16(exactly: port) != nil else { return nil }
            let q = Dictionary((c.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            guard let pk = q["pk"].flatMap({ Data(hex: $0) }), pk.count == DeviceIdentity.keyIDLength else { return nil }
            let relayed = c.path.hasPrefix(Route.relayPrefix)
            self.init(host: host, port: UInt16(port), name: name, kind: kind, identity: identity, pinnedServerKey: pk, pairToken: q["token"],
                      tls: q["tls"] == "1", path: c.path, verifyCertificate: relayed)
            trustsServerKey = true
        }
    }

    public let queue: DispatchQueue
    private let options: Options
    private var link: PeerLink?
    private var attempts = 0
    private var closing = false
    private var prover: Passkey.Prover?
    /// The server proved the code on this connection.
    private var serverProved = false
    /// Codes typed into any client in this process: an honest server never shows the same code
    /// twice, so one typed again is someone in the middle hoping to learn the rest of it.
    private static let spent = SpentCodes()
    public private(set) var welcome: Welcome?
    public private(set) var serverKey: Data?

    /// Acknowledge each video frame on receipt. Tests turn this off to imitate a client on a bad path.
    public var acknowledgesFrames = true
    public var onWelcome: ((Welcome) -> Void)?
    public var onControl: ((ControlMessage) -> Void)?
    public var onVideo: ((VideoFrame) -> Void)?
    public var onAudio: ((AudioPacket) -> Void)?
    public var onClose: ((String) -> Void)?
    /// The encrypted session is up: called with the server's static key, before `hello` is answered.
    /// A client that did not pin a key can show the pairing code from here.
    public var onHandshake: ((Data) -> Void)?

    public init(options: Options, queue: DispatchQueue = DispatchQueue(label: "matrix.client", qos: .userInteractive)) {
        self.options = options; self.queue = queue
    }

    public func connect() {
        queue.async { [self] in
            let host = options.host.contains(":") ? "[\(options.host)]" : options.host
            guard let url = URL(string: "\(options.tls ? "wss" : "ws")://\(host):\(options.port)\(options.path)") else { onClose?("bad address"); return }
            // A relay could answer as any server it liked: never learn a server's key through one.
            guard options.path == "/" || options.pinnedServerKey != nil else { onClose?("a relayed connection needs the server's key"); return }
            let tls = !options.tls ? nil : options.verifyCertificate || options.route.isRelay ? NWProtocolTLS.Options() : TransportTLS.clientOptionsTrustingNoise()
            let params = Transport.parameters(tls: tls)
            let link = PeerLink(connection: NWConnection(to: .url(url), using: params), role: .initiator, identity: options.identity, queue: queue)
            if let pinned = options.pinnedServerKey { link.verifyRemoteKey = { $0 == pinned } }
            link.onReady = { [weak self, weak link] in
                guard let self, let link else { return }
                self.serverKey = link.remoteKeyID
                self.attempts = 0
                if let key = link.remoteKeyID { self.onHandshake?(key) }
                self.serverProved = false
                let prove = self.options.pairRequest && self.options.pairToken == nil && !self.options.trustsServerKey
                link.send(.hello(Hello(name: self.options.name, kind: self.options.kind, pairToken: self.options.pairToken,
                                       pairRequest: self.options.pairRequest ? true : nil, proveServer: prove ? true : nil)))
            }
            link.onMessage = { [weak self] channel, message in self?.handle(channel, message) }
            link.onClose = { [weak self, weak link] reason in
                guard let self else { return }
                self.link = nil
                // A relay may briefly have no parked server connection; try again a few times before giving up.
                if self.options.path != "/", link?.isReady != true, self.attempts < 5, !self.closing, !reason.contains("pinned") {
                    self.attempts += 1
                    self.queue.asyncAfter(deadline: .now() + 0.25 * Double(self.attempts)) { if !self.closing { self.connect() } }
                    return
                }
                self.onClose?(reason)
            }
            self.link = link
            link.start()
        }
    }

    public func close() { queue.async { self.closing = true; self.link?.close("client closed") } }

    /// After `pair.prompt`: prove to the server that the person typed the code on its screen, bound
    /// to this session (see `Passkey`). Each code can be submitted once (`alreadyTried` after); a
    /// second submission while one is running is ignored. The outcome arrives as
    /// `welcome`, or as `error` (`bad_code` from the server, or `code_mismatch` from here when the
    /// server's code differs, which a man in the middle would cause too).
    public enum CodeSubmission: Equatable { case sent, notACode, alreadyTried }

    @discardableResult
    public func submitPairingCode(_ code: String) -> CodeSubmission {
        guard let value = Passkey.value(of: code) else { return .notACode }
        guard MatrixClient.spent.spend(value) else { return .alreadyTried }
        queue.async { [self] in
            guard prover == nil, let link, let h = link.handshakeHash, let server = link.remoteKeyID,
                  let p = Passkey.Prover(code: code, transcript: h, clientKeyID: options.identity.keyID, serverKeyID: server) else { return }
            prover = p
            let c = p.commit()
            link.send(.pairCommit(PairCommit(round: c.round, c: c.commitment.hex)))
        }
        return .sent
    }

    private func pairBit(_ b: PairBit) {
        guard let p = prover, let link else { return }
        do {
            let nonce = try p.receive(round: b.round, bit: b.bit)
            link.send(.pairOpen(PairOpen(round: b.round, n: nonce.hex)))
            if p.finished { prover = nil; serverProved = true; return }
            let c = p.commit()
            link.send(.pairCommit(PairCommit(round: c.round, c: c.commitment.hex)))
        } catch {
            // Say nothing more to this server: opening the commitment would give away a bit of the code.
            prover = nil
            onControl?(.error(ErrorInfo(code: "code_mismatch", message: "the code did not match the one the server holds")))
            link.close("pairing code did not match")
        }
    }

    /// Send a control message. Safe from any thread.
    public func send(_ message: ControlMessage) { queue.async { self.link?.send(message) } }

    /// Send an input event for a target. Safe from any thread.
    public func send(_ event: InputEvent, tid: Int) {
        guard let t = UInt16(exactly: tid) else { return }
        queue.async { self.link?.send(.input, event.encode(tid: t)) }
    }

    private func handle(_ channel: Channel, _ message: Data) {
        switch channel {
        case .video:
            if let frame = try? VideoFrame.decode(message) {
                // Acknowledge on receipt: the server measures how far behind this client is from these.
                if acknowledgesFrames { link?.send(.videoAck(VideoAck(stream: Int(frame.stream), seq: Int(frame.seq)))) }
                onVideo?(frame)
            }
        case .audio:
            if let packet = try? AudioPacket.decode(message) { onAudio?(packet) }
        case .control:
            guard let msg = try? ControlMessage.decodeJSON(message) else { return }
            if case .welcome(let w) = msg {
                prover = nil
                let mustProve = options.pairRequest && options.pairToken == nil && !options.trustsServerKey
                if mustProve && !serverProved {
                    // Let in without showing the code: this is not a server that can prove who it is.
                    onControl?(.error(ErrorInfo(code: "unverified_server", message: "the server did not prove the pairing code")))
                    link?.close("server did not prove the pairing code")
                    return
                }
                welcome = w; onWelcome?(w)
            }
            if case .pairBit(let b) = msg, prover != nil { pairBit(b); return }
            onControl?(msg)
        default: break
        }
    }
}

/// Codes already typed in, kept for half an hour.
final class SpentCodes: @unchecked Sendable {
    private let lock = NSLock()
    private var used = [Int: Date]()
    /// True the first time a code is offered.
    func spend(_ value: Int, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        used = used.filter { now.timeIntervalSince($0.value) < 1800 }
        guard used[value] == nil else { return false }
        used[value] = now; return true
    }
}

/// Loads or creates a client identity key file (see `DeviceIdentity.loadOrCreate`, mode 0600).
public enum ClientIdentity {
    public static func load(path: String) throws -> DeviceIdentity {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        // Not `PrivateFile.prepare`: the key may be kept in a directory that is not ours to close off.
        return try DeviceIdentity.loadOrCreate(at: url) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
}

import Foundation
import Network
import MatrixProtocol
import MatrixCrypto

/// Monotonic host clock in microseconds. Video `ptsMicros` and ping timestamps use this clock.
public func hostMicros() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000 }

public enum Transport {
    /// Bound into the handshake so both ends must speak the same protocol generation (2: post-quantum).
    public static let prologue = Data("matrix/2".utf8)

    /// TCP + WebSocket parameters shared by listener and client. Encryption is done by the session handshake above this (see `Handshake`).
    public static func parameters(tls: NWProtocolTLS.Options? = nil, headers: [(String, String)] = []) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: tls, tcp: tcp)
        let ws = NWProtocolWebSocket.Options()
        if !headers.isEmpty { ws.setAdditionalHeaders(headers.map { (name: $0.0, value: $0.1) }) }
        ws.autoReplyPing = true
        ws.maximumMessageSize = 1 << 20
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        return params
    }
}

/// One authenticated, encrypted, multiplexed session over a WebSocket connection.
/// Each WebSocket binary message is one handshake message or one encrypted record, in that order.
/// All methods and callbacks run on the queue passed to `init`.
public final class PeerLink {
    public enum Role { case initiator, responder }

    private let conn: NWConnection
    private let queue: DispatchQueue
    private let role: Role
    private var handshake: Handshake?
    private var sendCipher: SessionCipher?
    private var recvCipher: SessionCipher?
    private var reassembler: Reassembler
    private var closed = false

    public private(set) var remoteKeyID: Data?
    /// The handshake's transcript hash, the same on both ends of this session and no other. Pairing binds to it.
    public private(set) var handshakeHash: Data?
    public private(set) var isReady = false
    /// Ciphertext bytes handed to the network stack but not yet written to the socket.
    public private(set) var pendingBytes = 0
    public private(set) var bytesSent = 0

    /// Responder only: where the handshake's public-key work runs (about 2 ms a message), so that a
    /// burst of strangers' handshakes does not hold up `queue`, which carries everyone's video.
    /// Nil does it on `queue`. Set before `start`.
    public var cryptoQueue: DispatchQueue?

    /// Initiator only: return false to reject the responder's static key (pinning).
    public var verifyRemoteKey: ((Data) -> Bool)?
    public var onReady: (() -> Void)?
    /// Called once, when the first message of any kind arrives. A responder that dialed out to a
    /// relay uses this to learn that a client has been connected to it.
    public var onFirstMessage: (() -> Void)?
    /// A WebSocket text message. The protocol itself is all binary; text is how a relay talks to the server.
    public var onNotice: ((String) -> Void)?
    public var onMessage: ((Channel, Data) -> Void)?
    public var onClose: ((String) -> Void)?

    public init(connection: NWConnection, role: Role, identity: DeviceIdentity, queue: DispatchQueue) {
        self.conn = connection; self.role = role; self.queue = queue
        // A responder is a server: it never needs to accept large messages or the server-to-client channels.
        reassembler = Reassembler(limits: role == .responder ? Reassembler.serverLimits : [:])
        handshake = Handshake(initiator: role == .initiator, identity: identity, prologue: Transport.prologue)
    }

    public var remoteEndpoint: String { "\(conn.endpoint)" }

    /// Largest handshake message accepted. The three messages are 1665, 8932 and 7267 bytes with
    /// the empty payloads this protocol uses (ML-KEM-1024 keys and ciphertexts, ML-DSA-87 keys and
    /// signatures); the rest is room for a payload in a later version.
    public static let maxHandshakeMessage = 16384

    /// Change the per-channel sizes this side accepts (see `Reassembler.limits`). A server holds a
    /// peer to `Reassembler.unadmittedLimits` until it has been admitted.
    public func setReceiveLimits(_ limits: [Channel: Int]) { reassembler.limits = limits }

    public func start() {
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if self.role == .initiator { self.sendHandshake() }
                self.receiveNext()
            case .failed(let e): self.close("connection failed: \(e)")
            case .waiting(let e): self.close("cannot connect: \(e)")
            case .cancelled: self.close("cancelled")
            default: break
            }
        }
        conn.start(queue: queue)
    }

    public func close(_ reason: String = "closed") {
        guard !closed else { return }
        closed = true
        conn.stateUpdateHandler = nil
        conn.cancel()
        onClose?(reason)
        onReady = nil; onMessage = nil; onClose = nil; verifyRemoteKey = nil; onFirstMessage = nil; onNotice = nil
    }

    /// Send one message on a channel. Large messages are split into records.
    public func send(_ channel: Channel, _ message: Data) {
        guard isReady, !closed else { return }
        for record in Record.fragment(channel: channel, message: message) {
            do { rawSend(try sendCipher!.encrypt(record)) }
            catch { close("encrypt failed: \(error)"); return }
        }
    }

    public func send(_ message: ControlMessage) {
        guard let data = try? message.encodeJSON() else { return }
        send(.control, data)
    }

    private func rawSend(_ data: Data) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "matrix", metadata: [meta])
        pendingBytes += data.count
        let n = data.count
        conn.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.pendingBytes -= n; self.bytesSent += n
            if let error { self.close("send failed: \(error)") }
        })
    }

    private func sendHandshake() {
        guard let hs = handshake else { return }
        do { rawSend(try hs.writeMessage()) } catch { close("handshake write failed: \(error)"); return }
        if hs.isComplete { finishHandshake() }
    }

    private func finishHandshake() {
        guard let hs = handshake, let rs = hs.remoteKeyID, let ciphers = try? hs.split() else { close("handshake incomplete"); return }
        remoteKeyID = rs; handshakeHash = hs.handshakeHash
        sendCipher = ciphers.send; recvCipher = ciphers.receive
        handshake = nil
        isReady = true
        onReady?()
    }

    private func receiveNext() {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self, !self.closed else { return }
            if let error { self.close("receive failed: \(error)"); return }
            if let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
               meta.opcode == .close { self.close("peer closed"); return }
            guard let data, !data.isEmpty else { self.close("peer closed"); return }
            if let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata, meta.opcode == .text {
                if data.count <= 64, let text = String(data: data, encoding: .utf8) { self.onNotice?(text) }
                if !self.closed { self.receiveNext() }
                return
            }
            if self.handshake != nil, self.role == .responder, let cq = self.cryptoQueue {
                self.handshakeOffQueue(data, cq) { if !self.closed { self.receiveNext() } }
                return
            }
            self.handle(data)
            if !self.closed { self.receiveNext() }
        }
    }

    /// A responder's handshake step on `cq`. Nothing else touches the handshake meanwhile: the next
    /// message is not read until this one has been answered.
    private func handshakeOffQueue(_ data: Data, _ cq: DispatchQueue, then next: @escaping () -> Void) {
        guard let hs = handshake else { return }
        if let first = onFirstMessage { onFirstMessage = nil; first() }
        guard data.count <= PeerLink.maxHandshakeMessage else { close("handshake failed: message too large"); return }
        cq.async { [self] in
            var reply: Data?, failure: String?
            do {
                _ = try hs.readMessage(data)
                if !hs.isComplete { reply = try hs.writeMessage() }
            } catch { failure = "handshake failed: \(error)" }
            queue.async { [self] in
                guard !closed else { return }
                if let failure { close(failure); return }
                if let reply { rawSend(reply) }
                if hs.isComplete { finishHandshake() }
                next()
            }
        }
    }

    /// Send a WebSocket ping, to keep an idle connection open through proxies and relays.
    public func keepAlive() {
        guard !closed else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .ping)
        meta.setPongHandler(queue) { _ in }
        conn.send(content: Data(), contentContext: NWConnection.ContentContext(identifier: "ping", metadata: [meta]), isComplete: true, completion: .idempotent)
    }

    private func handle(_ data: Data) {
        if let first = onFirstMessage { onFirstMessage = nil; first() }
        if let hs = handshake {
            guard data.count <= PeerLink.maxHandshakeMessage else { close("handshake failed: message too large"); return }
            do { _ = try hs.readMessage(data) } catch { close("handshake failed: \(error)"); return }
            // Check the pinned key as soon as the server's static key is known, before sending anything
            // more: the third handshake message carries this side's own static key.
            if role == .initiator, let rs = hs.remoteKeyID, let verify = verifyRemoteKey, !verify(rs) {
                close("server key does not match the pinned key"); return
            }
            if hs.isComplete { finishHandshake() } else { sendHandshake() }
            return
        }
        do {
            let record = try recvCipher!.decrypt(data)
            if let (channel, message) = try reassembler.feed(record) { onMessage?(channel, message) }
        } catch { close("bad record: \(error)") }
    }
}

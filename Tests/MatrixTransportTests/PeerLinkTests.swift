import Testing
import Foundation
import Network
import MatrixProtocol
import MatrixCrypto
@testable import MatrixTransport

/// Minimal listener that hands each accepted connection to a responder PeerLink.
final class TestListener {
    let listener: NWListener
    let queue = DispatchQueue(label: "test.server")
    var links = [PeerLink]()
    let key = NoiseKeyPair.generate()
    var onLink: ((PeerLink) -> Void)?

    init() throws {
        listener = try NWListener(using: Transport.parameters(), on: .any)
        listener.newConnectionHandler = { [unowned self] c in
            let link = PeerLink(connection: c, role: .responder, staticKey: self.key, queue: self.queue)
            self.links.append(link); self.onLink?(link); link.start()
        }
    }
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { cont in
            var resumed = false
            listener.stateUpdateHandler = { s in
                if resumed { return }
                if case .ready = s { resumed = true; cont.resume(returning: self.listener.port!.rawValue) }
                if case .failed(let e) = s { resumed = true; cont.resume(throwing: e) }
            }
            listener.start(queue: queue)
        }
    }
}

func connect(port: UInt16, key: NoiseKeyPair, queue: DispatchQueue) -> PeerLink {
    let c = NWConnection(to: .url(URL(string: "ws://127.0.0.1:\(port)/")!), using: Transport.parameters())
    return PeerLink(connection: c, role: .initiator, staticKey: key, queue: queue)
}

@Suite struct PeerLinkTests {
    @Test func handshakeThenLargeMessagesBothWays() async throws {
        let server = try TestListener()
        let big = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        server.onLink = { link in
            link.onMessage = { ch, msg in link.send(ch == .input ? .video : ch, msg) }      // big replies go out on video
        }
        let port = try await server.start()
        let q = DispatchQueue(label: "test.client")
        let clientKey = NoiseKeyPair.generate()
        let client = connect(port: port, key: clientKey, queue: q)
        let got: [Data] = try await withCheckedThrowingContinuation { cont in
            var out = [Data]()
            client.onReady = { client.send(.control, Data("{}".utf8)); client.send(.control, big) }
            client.onMessage = { _, msg in out.append(msg); if out.count == 2 { cont.resume(returning: out) } }
            client.onClose = { reason in if out.count < 2 { cont.resume(throwing: NSError(domain: reason, code: 1)) } }
            q.async { client.start() }
        }
        #expect(got[0] == Data("{}".utf8))
        #expect(got[1] == big)
        let (cRemote, sRemote) = (q.sync { client.remoteStatic }, server.queue.sync { server.links.first?.remoteStatic })
        #expect(cRemote == server.key.publicKey)
        #expect(sRemote == clientKey.publicKey)
        q.sync { client.close() }
    }

    @Test func pinnedKeyMismatchClosesBeforeReady() async throws {
        let server = try TestListener()
        let port = try await server.start()
        let q = DispatchQueue(label: "test.client")
        let client = connect(port: port, key: .generate(), queue: q)
        let reason: String = await withCheckedContinuation { cont in
            client.verifyRemoteStatic = { _ in false }
            client.onReady = { cont.resume(returning: "ready") }
            client.onClose = { cont.resume(returning: $0) }
            q.async { client.start() }
        }
        #expect(reason.contains("pinned"))
    }
}

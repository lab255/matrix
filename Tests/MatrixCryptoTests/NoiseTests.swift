import Testing
import Foundation
import MatrixProtocol
@testable import MatrixCrypto

private struct Vector: Decodable {
    struct Message: Decodable { let payload: String; let ciphertext: String }
    let init_prologue: String, init_static: String, init_ephemeral: String
    let resp_static: String, resp_ephemeral: String
    let messages: [Message]
}

@Suite struct NoiseTests {
    /// Published vector from the snow project (tests/vectors/snow.txt) for Noise_XX_25519_AESGCM_SHA256.
    @Test func matchesPublishedVector() throws {
        let url = try #require(Bundle.module.url(forResource: "noise_xx_vector", withExtension: "json", subdirectory: "Resources"))
        let v = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
        func key(_ h: String) throws -> NoiseKeyPair { try NoiseKeyPair(privateKey: Data(hex: h)!) }
        let prologue = Data(hex: v.init_prologue)!
        let i = NoiseHandshake(initiator: true, staticKey: try key(v.init_static), prologue: prologue, ephemeral: try key(v.init_ephemeral))
        let r = NoiseHandshake(initiator: false, staticKey: try key(v.resp_static), prologue: prologue, ephemeral: try key(v.resp_ephemeral))
        #expect(v.messages.count >= 5)
        for (n, m) in v.messages.prefix(3).enumerated() {
            let (w, rd) = n % 2 == 0 ? (i, r) : (r, i)
            let ct = try w.writeMessage(payload: Data(hex: m.payload)!)
            #expect(ct.hex == m.ciphertext, "handshake message \(n)")
            #expect(try rd.readMessage(ct).hex == m.payload)
        }
        #expect(i.isComplete && r.isComplete)
        #expect(i.handshakeHash == r.handshakeHash)
        #expect(i.remoteStatic == (try key(v.resp_static)).publicKey)
        #expect(r.remoteStatic == (try key(v.init_static)).publicKey)
        var (iSend, iRecv) = try i.split()
        var (rSend, rRecv) = try r.split()
        for (n, m) in v.messages.dropFirst(3).enumerated() {   // transport: responder first, then alternating
            let p = Data(hex: m.payload)!
            if n % 2 == 0 {
                let ct = try rSend.encrypt(p); #expect(ct.hex == m.ciphertext, "transport message \(n)")
                #expect(try iRecv.decrypt(ct) == p)
            } else {
                let ct = try iSend.encrypt(p); #expect(ct.hex == m.ciphertext, "transport message \(n)")
                #expect(try rRecv.decrypt(ct) == p)
            }
        }
    }

    @Test func randomKeysInteroperateAndDetectTampering() throws {
        let i = NoiseHandshake(initiator: true, staticKey: .generate(), prologue: Data("p".utf8))
        let r = NoiseHandshake(initiator: false, staticKey: .generate(), prologue: Data("p".utf8))
        _ = try r.readMessage(try i.writeMessage())
        _ = try i.readMessage(try r.writeMessage())
        #expect(try r.readMessage(try i.writeMessage(payload: Data("hi".utf8))) == Data("hi".utf8))
        var (send, _) = try i.split()
        var (_, recv) = try r.split()
        let a = try send.encrypt(Data("one".utf8)), b = try send.encrypt(Data("two".utf8))
        var bad = a; bad[bad.startIndex] ^= 1
        #expect(throws: NoiseError.decryptFailed) { try recv.decrypt(bad) }
        #expect(throws: NoiseError.decryptFailed) { try recv.decrypt(b) }      // out of order
        #expect(try recv.decrypt(a) == Data("one".utf8))                        // failures do not advance the nonce
        #expect(try recv.decrypt(b) == Data("two".utf8))
    }

    @Test func prologueMismatchFails() throws {
        let i = NoiseHandshake(initiator: true, staticKey: .generate(), prologue: Data("a".utf8))
        let r = NoiseHandshake(initiator: false, staticKey: .generate(), prologue: Data("b".utf8))
        _ = try r.readMessage(try i.writeMessage())
        let m2 = try r.writeMessage()
        #expect(throws: NoiseError.decryptFailed) { try i.readMessage(m2) }
    }

    @Test func enforcesTurnsAndState() throws {
        let i = NoiseHandshake(initiator: true, staticKey: .generate(), prologue: Data())
        let r = NoiseHandshake(initiator: false, staticKey: .generate(), prologue: Data())
        #expect(throws: NoiseError.outOfTurn) { try r.writeMessage() }
        #expect(throws: NoiseError.handshakeNotComplete) { try i.split() }
        let m1 = try i.writeMessage()
        #expect(throws: NoiseError.outOfTurn) { try i.writeMessage() }
        #expect(throws: NoiseError.truncated) { try r.readMessage(m1.prefix(10)) }
    }

    @Test func maxRecordFitsNoiseLimit() throws {
        let i = NoiseHandshake(initiator: true, staticKey: .generate(), prologue: Data())
        let r = NoiseHandshake(initiator: false, staticKey: .generate(), prologue: Data())
        _ = try r.readMessage(try i.writeMessage()); _ = try i.readMessage(try r.writeMessage()); _ = try r.readMessage(try i.writeMessage())
        var (send, _) = try i.split()
        #expect(try send.encrypt(Data(count: Record.maxPlaintext)).count == 65535)
        #expect(throws: NoiseError.messageTooLarge) { try send.encrypt(Data(count: Record.maxPlaintext + 1)) }
    }

    /// A peer that sends a low-order point as its key would otherwise make the shared secret a known constant.
    @Test func refusesAKeyThatGivesAnAllZeroSharedSecret() throws {
        let r = NoiseHandshake(initiator: false, staticKey: .generate(), prologue: Data())
        _ = try r.readMessage(Data(count: 32))                  // "e" is the all-zero point
        #expect(throws: (any Error).self) { try r.writeMessage() }
    }

    @Test func privateFilesAreNeverReadableByOthers() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("matrix-private-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        func mode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        try PrivateFile.prepare(directory: dir)
        #expect(try mode(dir) == 0o700)                         // an existing directory is closed off too
        let file = dir.appendingPathComponent("secret")
        try Data("old".utf8).write(to: file)                    // as an older version left it: 0644
        try PrivateFile.write(Data("new".utf8), to: file)
        #expect(try mode(file) == 0o600)
        #expect(try Data(contentsOf: file) == Data("new".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["secret"])       // no temporary file left behind
        #expect(throws: (any Error).self) { try PrivateFile.write(Data(), to: dir.appendingPathComponent("missing/secret")) }
    }

    @Test func relayRoomIsDerivedFromTheServerKey() {
        let room = RelayRoom.name(serverKey: Data(count: 32))
        #expect(room == "66687aadf862bd776c8fc18b8e9f8e20")    // first 16 bytes of SHA-256 of 32 zero bytes
        #expect(room != RelayRoom.name(serverKey: Data(repeating: 1, count: 32)))
    }
}

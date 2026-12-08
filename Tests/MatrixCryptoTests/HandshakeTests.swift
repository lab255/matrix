import Testing
import Foundation
import CryptoKit
import MatrixProtocol
@testable import MatrixCrypto

@Suite struct HandshakeTests {
    private func pair(_ pi: Data = Data(), _ pr: Data = Data()) -> (Handshake, Handshake, DeviceIdentity, DeviceIdentity) {
        let a = DeviceIdentity.generate(), b = DeviceIdentity.generate()
        return (Handshake(initiator: true, identity: a, prologue: pi), Handshake(initiator: false, identity: b, prologue: pr), a, b)
    }

    @Test func completesAuthenticatesAndEncrypts() throws {
        let (i, r, a, b) = pair()
        let m1 = try i.writeMessage()
        #expect(m1.count == 1568 + 97)                                  // ML-KEM-1024 key, P-384 key, empty payload
        _ = try r.readMessage(m1)
        let m2 = try r.writeMessage()
        #expect(m2.count == 1568 + 97 + (2592 + 16) + (4627 + 16) + 16)
        _ = try i.readMessage(m2)
        #expect(i.remoteKeyID == b.keyID && i.remotePublicKey == b.publicKey)   // known to the initiator before it sends its own identity
        #expect(try r.readMessage(try i.writeMessage(payload: Data("hi".utf8))) == Data("hi".utf8))
        #expect(r.remoteKeyID == a.keyID)
        #expect(i.isComplete && r.isComplete && i.handshakeHash == r.handshakeHash)
        #expect(a.keyID.count == DeviceIdentity.keyIDLength)
        var (send, _) = try i.split()
        var (_, recv) = try r.split()
        let x = try send.encrypt(Data("one".utf8)), y = try send.encrypt(Data("two".utf8))
        var bad = x; bad[bad.startIndex] ^= 1
        #expect(throws: HandshakeError.decryptFailed) { try recv.decrypt(bad) }
        #expect(throws: HandshakeError.decryptFailed) { try recv.decrypt(y) }      // out of order
        #expect(try recv.decrypt(x) == Data("one".utf8))                            // failures do not advance the nonce
        #expect(try recv.decrypt(y) == Data("two".utf8))
        var (rSend, _) = try r.split(); var (_, iRecv) = try i.split()
        #expect(try iRecv.decrypt(try rSend.encrypt(Data("back".utf8))) == Data("back".utf8))
    }

    @Test func prologueMismatchFails() throws {
        let (i, r, _, _) = pair(Data("a".utf8), Data("b".utf8))
        _ = try r.readMessage(try i.writeMessage())
        #expect(throws: HandshakeError.decryptFailed) { try i.readMessage(try r.writeMessage()) }
    }

    /// A man in the middle who swaps in his own ephemeral keys cannot carry the responder's signature
    /// over: it covers the transcript, which differs on each side of him.
    @Test func tamperedTranscriptIsRejected() throws {
        let (i, r, _, _) = pair()
        var m1 = try i.writeMessage()
        // Replace the initiator's P-384 key with another valid one.
        m1.replaceSubrange(m1.startIndex + 1568 ..< m1.startIndex + 1568 + 97, with: P384.KeyAgreement.PrivateKey().publicKey.x963Representation)
        _ = try r.readMessage(m1)
        #expect(throws: HandshakeError.decryptFailed) { try i.readMessage(try r.writeMessage()) }
    }

    /// The signature is checked, not just decrypted: an identity whose signature does not verify
    /// (here, a signature made with a different context) is refused.
    @Test func signatureMustVerify() throws {
        let id = DeviceIdentity.generate()
        let data = Data("transcript".utf8)
        let sig = try id.sign(data, context: Handshake.initiatorContext)
        let pk = try MLDSA87.PublicKey(rawRepresentation: id.publicKey)
        #expect(pk.isValidSignature(sig, for: data, context: Handshake.initiatorContext))
        #expect(!pk.isValidSignature(sig, for: data, context: Handshake.responderContext))     // roles cannot be swapped
    }

    @Test func enforcesTurnsAndState() throws {
        let (i, r, _, _) = pair()
        #expect(throws: HandshakeError.outOfTurn) { try r.writeMessage() }
        #expect(throws: HandshakeError.handshakeNotComplete) { try i.split() }
        let m1 = try i.writeMessage()
        #expect(throws: HandshakeError.outOfTurn) { try i.writeMessage() }
        #expect(throws: HandshakeError.truncated) { try r.readMessage(m1.prefix(10)) }
    }

    @Test func refusesMalformedKeys() throws {
        let r = Handshake(initiator: false, identity: .generate(), prologue: Data())
        // A valid ML-KEM key followed by something that is not a P-384 point.
        let k = try MLKEM1024.PrivateKey().publicKey.rawRepresentation
        #expect(throws: HandshakeError.badKey) { try r.readMessage(k + Data(count: 97)) }
    }

    @Test func maxRecordFitsCipherLimit() throws {
        let (i, r, _, _) = pair()
        _ = try r.readMessage(try i.writeMessage()); _ = try i.readMessage(try r.writeMessage()); _ = try r.readMessage(try i.writeMessage())
        var (send, _) = try i.split()
        #expect(try send.encrypt(Data(count: Record.maxPlaintext)).count == 65535)
        #expect(throws: HandshakeError.messageTooLarge) { try send.encrypt(Data(count: Record.maxPlaintext + 1)) }
    }

    @Test func identityFilesRoundTripAndRefuseOldKeys() throws {
        let id = DeviceIdentity.generate()
        let back = try #require(DeviceIdentity(fileRepresentation: id.fileRepresentation))
        #expect(back.keyID == id.keyID && back.publicKey == id.publicKey)
        #expect(DeviceIdentity(fileRepresentation: Data(count: 32)) == nil)          // a generation-1 X25519 key
        #expect(id.keyID == Data(SHA384.hash(data: id.publicKey)))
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

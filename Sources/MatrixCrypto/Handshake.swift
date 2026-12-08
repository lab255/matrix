import Foundation
import CryptoKit

// The Matrix session handshake, generation 2: post-quantum, at the strength NSA's CNSA 2.0 asks
// for (see docs/protocol.md, "Session").
//
//   Key exchange   ML-KEM-1024 and P-384 ECDH, both ephemeral, combined (a hybrid: the session
//                  stays secret while either holds)
//   Identity       an ML-DSA-87 key per device, signing the handshake transcript
//   Encryption     AES-256-GCM
//   Hash and KDF   SHA-384, HKDF-SHA-384
//
// The shape follows Noise XX (three messages; the responder's identity is sent encrypted in the
// second, the initiator's in the third, and each side signs the transcript up to and including its
// own identity), with Noise's symmetric state (MixHash, MixKey, EncryptAndHash) over SHA-384.
// A device is named by its key ID, the SHA-384 hash of its ML-DSA-87 public key: that is what
// pairing links, Bonjour advertisements and the paired lists hold.

public enum HandshakeError: Error, Equatable {
    case outOfTurn, handshakeNotComplete, handshakeComplete, truncated, decryptFailed, nonceExhausted, messageTooLarge
    case badKey, badSignature
}

/// A device's long-term identity: an ML-DSA-87 signing key.
public struct DeviceIdentity: @unchecked Sendable {
    /// The 32-byte seed the key is derived from (FIPS 204 ξ). This is what is stored (`fileRepresentation`).
    let seed: Data
    let signingKey: MLDSA87.PrivateKey
    /// The ML-DSA-87 public key (2592 bytes), sent in the handshake.
    public let publicKey: Data
    /// SHA-384 of `publicKey`: the name this device is known and pinned by.
    public let keyID: Data

    public static let seedLength = 32
    public static let keyIDLength = 48

    public init(seed: Data) throws {
        guard seed.count == DeviceIdentity.seedLength else { throw HandshakeError.badKey }
        signingKey = try MLDSA87.PrivateKey(seedRepresentation: seed, publicKey: nil)
        self.seed = seed
        publicKey = signingKey.publicKey.rawRepresentation
        keyID = DeviceIdentity.keyID(of: publicKey)
    }

    public static func generate() -> DeviceIdentity {
        var seed = Data(count: seedLength)
        let ok = seed.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, seedLength, $0.baseAddress!) }
        precondition(ok == errSecSuccess, "the system random number generator failed")
        return try! DeviceIdentity(seed: seed)
    }

    public static func keyID(of publicKey: Data) -> Data { Data(SHA384.hash(data: publicKey)) }

    // Stored form: a 4-byte tag, then the seed. The tag tells it apart from the 32-byte X25519 keys
    // that generation 1 kept in the same files, which are of no use any more.
    private static let fileTag = Data("MXI2".utf8)

    public var fileRepresentation: Data { DeviceIdentity.fileTag + seed }

    /// Read an identity file. Nil for anything else, including a generation-1 key.
    public init?(fileRepresentation data: Data) {
        guard data.count == DeviceIdentity.fileTag.count + DeviceIdentity.seedLength, data.prefix(4) == DeviceIdentity.fileTag,
              let me = try? DeviceIdentity(seed: Data(data.dropFirst(4))) else { return nil }
        self = me
    }

    func sign(_ data: Data, context: Data) throws -> Data { try signingKey.signature(for: data, context: context) }
}

/// One direction of an established session. Nonces are implicit counters, so records must be
/// delivered in order with none missing; the transport (WebSocket over TCP) guarantees that.
public struct SessionCipher: Sendable {
    static let tagSize = 16
    var key: SymmetricKey?
    public private(set) var nonce: UInt64 = 0

    init(key: Data? = nil) { self.key = key.map { SymmetricKey(data: $0) } }
    var hasKey: Bool { key != nil }

    private func gcmNonce() throws -> AES.GCM.Nonce {
        var n = Data(count: 4)                       // 32 zero bits, then the counter big-endian
        withUnsafeBytes(of: nonce.bigEndian) { n.append(contentsOf: $0) }
        return try AES.GCM.Nonce(data: n)
    }

    public mutating func encrypt(_ plaintext: Data, ad: Data = Data()) throws -> Data {
        guard let key else { return plaintext }
        guard nonce < UInt64.max else { throw HandshakeError.nonceExhausted }
        guard plaintext.count <= 65535 - SessionCipher.tagSize else { throw HandshakeError.messageTooLarge }
        let box = try AES.GCM.seal(plaintext, using: key, nonce: try gcmNonce(), authenticating: ad)
        nonce += 1
        return box.ciphertext + box.tag
    }

    public mutating func decrypt(_ ciphertext: Data, ad: Data = Data()) throws -> Data {
        guard let key else { return ciphertext }
        guard nonce < UInt64.max else { throw HandshakeError.nonceExhausted }
        guard ciphertext.count >= SessionCipher.tagSize else { throw HandshakeError.truncated }
        let split = ciphertext.endIndex - SessionCipher.tagSize
        do {
            let box = try AES.GCM.SealedBox(nonce: try gcmNonce(), ciphertext: ciphertext[..<split], tag: ciphertext[split...])
            let plain = try AES.GCM.open(box, using: key, authenticating: ad)
            nonce += 1
            return plain
        } catch { throw HandshakeError.decryptFailed }
    }
}

/// Noise's symmetric state, over SHA-384. Cipher keys are the first 32 bytes of each HKDF output
/// (AES-256), as Noise does for hashes longer than 32 bytes.
struct SymmetricState {
    static let hashLength = 48
    var ck: Data
    var h: Data
    var cipher = SessionCipher()

    init(protocolName: String) {
        let name = Data(protocolName.utf8)
        h = name.count <= SymmetricState.hashLength ? name + Data(count: SymmetricState.hashLength - name.count) : Data(SHA384.hash(data: name))
        ck = h
    }

    mutating func mixHash(_ data: Data) { h = Data(SHA384.hash(data: h + data)) }

    static func hkdf2(_ ck: Data, _ ikm: Data) -> (Data, Data) {
        let temp = SymmetricKey(data: Data(HMAC<SHA384>.authenticationCode(for: ikm, using: SymmetricKey(data: ck))))
        let o1 = Data(HMAC<SHA384>.authenticationCode(for: Data([1]), using: temp))
        let o2 = Data(HMAC<SHA384>.authenticationCode(for: o1 + Data([2]), using: temp))
        return (o1, o2)
    }

    mutating func mixKey(_ ikm: Data) {
        let (newCk, k) = SymmetricState.hkdf2(ck, ikm)
        ck = newCk
        cipher = SessionCipher(key: Data(k.prefix(32)))
    }

    mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        let c = try cipher.encrypt(plaintext, ad: h)
        mixHash(c)
        return c
    }

    mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let p = try cipher.decrypt(ciphertext, ad: h)
        mixHash(ciphertext)
        return p
    }

    func split() -> (SessionCipher, SessionCipher) {
        let (k1, k2) = SymmetricState.hkdf2(ck, Data())
        return (SessionCipher(key: Data(k1.prefix(32))), SessionCipher(key: Data(k2.prefix(32))))
    }
}

/// The handshake state machine:
///   -> ekem, eec
///   <- kemct, eec, [kem + ecdh], {id}, {sig}
///   -> {id}, {sig}
/// `ekem` is an ML-KEM-1024 encapsulation key, `kemct` the responder's encapsulation to it, `eec`
/// a P-384 public key (uncompressed, 97 bytes); `[kem + ecdh]` is MixKey of the ML-KEM shared
/// secret followed by the P-384 shared secret. `{id}` is the sender's ML-DSA-87 public key and
/// `{sig}` its signature over the handshake hash after `{id}` was mixed in, with a context string
/// that differs by role; both encrypted. Each message ends with an encrypted payload (empty here).
public final class Handshake {
    public static let protocolName = "Matrix2_XX_MLKEM1024+P384_MLDSA87_AESGCM_SHA384"
    static let kemPublicLength = 1568, kemCiphertextLength = 1568, ecPublicLength = 97
    static let idLength = 2592, signatureLength = 4627
    static let responderContext = Data("matrix handshake: responder".utf8)
    static let initiatorContext = Data("matrix handshake: initiator".utf8)

    public let initiator: Bool
    private var sym: SymmetricState
    private let identity: DeviceIdentity
    private var kem: MLKEM1024.PrivateKey?
    private var ec: P384.KeyAgreement.PrivateKey?
    private var remoteKEM: MLKEM1024.PublicKey?
    private var remoteEC: P384.KeyAgreement.PublicKey?
    /// The peer's key ID, known after message 2 (initiator) or message 3 (responder), once its
    /// signature has been checked.
    public private(set) var remoteKeyID: Data?
    /// The peer's ML-DSA-87 public key, with `remoteKeyID`.
    public private(set) var remotePublicKey: Data?
    private var step = 0
    /// Set by any error: a handshake that has failed once refuses everything after.
    private var failed = false
    /// Tests only: sign with another identity or context, to check that the peer refuses it.
    var signerForTests: DeviceIdentity?, contextForTests: Data?

    public init(initiator: Bool, identity: DeviceIdentity, prologue: Data) {
        self.initiator = initiator
        self.identity = identity
        sym = SymmetricState(protocolName: Handshake.protocolName)
        sym.mixHash(prologue)
    }

    public var isComplete: Bool { step == 3 }
    private var myTurn: Bool { (step % 2 == 0) == initiator }
    /// Channel-binding value, identical on both sides once the handshake completes.
    public var handshakeHash: Data { sym.h }

    public func writeMessage(payload: Data = Data()) throws -> Data {
        try once { try write(payload) }
    }

    public func readMessage(_ message: Data) throws -> Data {
        try once { try read(message) }
    }

    private func once<T>(_ body: () throws -> T) throws -> T {
        guard !failed else { throw HandshakeError.decryptFailed }
        do { return try body() } catch { failed = true; kem = nil; ec = nil; throw error }
    }

    private func write(_ payload: Data) throws -> Data {
        guard !isComplete else { throw HandshakeError.handshakeComplete }
        guard myTurn else { throw HandshakeError.outOfTurn }
        var out = Data()
        switch step {
        case 0:
            let k = try MLKEM1024.PrivateKey(), e = P384.KeyAgreement.PrivateKey()
            kem = k; ec = e
            let kp = k.publicKey.rawRepresentation, ep = e.publicKey.x963Representation
            out += kp; sym.mixHash(kp)
            out += ep; sym.mixHash(ep)
        case 1:
            // CryptoKit checks an encapsulation key fully only here (FIPS 203 modulus check).
            let encapsulated = try key { try remoteKEM!.encapsulate() }
            let e = P384.KeyAgreement.PrivateKey(); ec = e
            let ep = e.publicKey.x963Representation
            out += encapsulated.encapsulated; sym.mixHash(encapsulated.encapsulated)
            out += ep; sym.mixHash(ep)
            sym.mixKey(encapsulated.sharedSecret.withUnsafeBytes { Data($0) } + (try ecdh(e, remoteEC!)))
            out += try authenticate(context: Handshake.responderContext)
        default:
            out += try authenticate(context: Handshake.initiatorContext)
        }
        out += try sym.encryptAndHash(payload)
        step += 1
        return out
    }

    private func read(_ message: Data) throws -> Data {
        guard !isComplete else { throw HandshakeError.handshakeComplete }
        guard !myTurn else { throw HandshakeError.outOfTurn }
        var rest = Data(message)
        func take(_ n: Int) throws -> Data {
            guard rest.count >= n else { throw HandshakeError.truncated }
            defer { rest = Data(rest.dropFirst(n)) }
            return Data(rest.prefix(n))
        }
        switch step {
        case 0:
            let kp = try take(Handshake.kemPublicLength)
            remoteKEM = try key { try MLKEM1024.PublicKey(rawRepresentation: kp) }
            sym.mixHash(kp)
            let ep = try take(Handshake.ecPublicLength)
            remoteEC = try key { try P384.KeyAgreement.PublicKey(x963Representation: ep) }
            sym.mixHash(ep)
        case 1:
            let ct = try take(Handshake.kemCiphertextLength)
            sym.mixHash(ct)
            let ep = try take(Handshake.ecPublicLength)
            let re = try key { try P384.KeyAgreement.PublicKey(x963Representation: ep) }
            sym.mixHash(ep)
            let kemSecret = try key { try kem!.decapsulate(ct) }.withUnsafeBytes { Data($0) }
            sym.mixKey(kemSecret + (try ecdh(ec!, re)))
            kem = nil; ec = nil
            try verify(&rest, context: Handshake.responderContext)
        default:
            try verify(&rest, context: Handshake.initiatorContext)
        }
        let payload = try sym.decryptAndHash(rest)
        step += 1
        return payload
    }

    /// Transport ciphers for the established session.
    public func split() throws -> (send: SessionCipher, receive: SessionCipher) {
        guard isComplete else { throw HandshakeError.handshakeNotComplete }
        let (c1, c2) = sym.split()          // c1: initiator -> responder
        return initiator ? (c1, c2) : (c2, c1)
    }

    // MARK: pieces

    /// `{id}, {sig}`: this side's public key, then its signature over the transcript so far.
    private func authenticate(context: Data) throws -> Data {
        var out = try sym.encryptAndHash(identity.publicKey)
        let signature = try (signerForTests ?? identity).sign(sym.h, context: contextForTests ?? context)
        out += try sym.encryptAndHash(signature)
        return out
    }

    /// Read the peer's `{id}, {sig}` and check the signature.
    private func verify(_ rest: inout Data, context: Data) throws {
        func take(_ n: Int) throws -> Data {
            guard rest.count >= n else { throw HandshakeError.truncated }
            defer { rest = Data(rest.dropFirst(n)) }
            return Data(rest.prefix(n))
        }
        let id = try sym.decryptAndHash(try take(Handshake.idLength + SessionCipher.tagSize))
        let signed = sym.h
        let signature = try sym.decryptAndHash(try take(Handshake.signatureLength + SessionCipher.tagSize))
        let pk = try key { try MLDSA87.PublicKey(rawRepresentation: id) }
        guard pk.isValidSignature(signature, for: signed, context: context) else { throw HandshakeError.badSignature }
        remotePublicKey = id
        remoteKeyID = DeviceIdentity.keyID(of: id)
    }

    private func ecdh(_ mine: P384.KeyAgreement.PrivateKey, _ theirs: P384.KeyAgreement.PublicKey) throws -> Data {
        try mine.sharedSecretFromKeyAgreement(with: theirs).withUnsafeBytes { Data($0) }
    }

    /// Any malformed key or ciphertext from the peer is reported the same way.
    private func key<T>(_ make: () throws -> T) throws -> T {
        do { return try make() } catch { throw HandshakeError.badKey }
    }
}

/// The code a server shows on its own screen when a client asks to pair. It is random, not derived
/// from anything a client can see, so typing it in proves the person can see that screen.
public enum PairingCode {
    public static func random() -> String {
        var rng = SystemRandomNumberGenerator()           // the system CSPRNG
        let s = String(format: "%06u", UInt32.random(in: 0..<1_000_000, using: &rng))
        return s.prefix(3) + " " + s.suffix(3)
    }
}

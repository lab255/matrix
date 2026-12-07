import Foundation
import CryptoKit

// Noise_XX_25519_AESGCM_SHA256, following the Noise Protocol Framework specification (revision 34).
// AES-GCM and SHA-256 are chosen because browsers provide them natively through WebCrypto.

public enum NoiseError: Error, Equatable {
    case outOfTurn, handshakeNotComplete, handshakeComplete, truncated, decryptFailed, nonceExhausted, messageTooLarge
}

public struct NoiseKeyPair: Sendable {
    public let privateKey: Data
    public let publicKey: Data

    public init(privateKey: Data) throws {
        let k = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
        self.privateKey = privateKey
        self.publicKey = k.publicKey.rawRepresentation
    }

    public static func generate() -> NoiseKeyPair {
        let k = Curve25519.KeyAgreement.PrivateKey()
        return try! NoiseKeyPair(privateKey: k.rawRepresentation)
    }

    func dh(_ remotePublic: Data) throws -> Data {
        let k = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
        let pub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remotePublic)
        return try k.sharedSecretFromKeyAgreement(with: pub).withUnsafeBytes { Data($0) }
    }
}

/// One direction of an established session. Nonces are implicit counters, so records must be
/// delivered in order with none missing; the transport (WebSocket over TCP) guarantees that.
public struct NoiseCipher: Sendable {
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
        guard nonce < UInt64.max else { throw NoiseError.nonceExhausted }
        guard plaintext.count <= 65535 - NoiseCipher.tagSize else { throw NoiseError.messageTooLarge }
        let box = try AES.GCM.seal(plaintext, using: key, nonce: try gcmNonce(), authenticating: ad)
        nonce += 1
        return box.ciphertext + box.tag
    }

    public mutating func decrypt(_ ciphertext: Data, ad: Data = Data()) throws -> Data {
        guard let key else { return ciphertext }
        guard nonce < UInt64.max else { throw NoiseError.nonceExhausted }
        guard ciphertext.count >= NoiseCipher.tagSize else { throw NoiseError.truncated }
        let split = ciphertext.endIndex - NoiseCipher.tagSize
        do {
            let box = try AES.GCM.SealedBox(nonce: try gcmNonce(), ciphertext: ciphertext[..<split], tag: ciphertext[split...])
            let plain = try AES.GCM.open(box, using: key, authenticating: ad)
            nonce += 1
            return plain
        } catch { throw NoiseError.decryptFailed }
    }
}

struct SymmetricState {
    var ck: Data
    var h: Data
    var cipher = NoiseCipher()

    init(protocolName: String) {
        let name = Data(protocolName.utf8)
        h = name.count <= 32 ? name + Data(count: 32 - name.count) : Data(SHA256.hash(data: name))
        ck = h
    }

    mutating func mixHash(_ data: Data) { h = Data(SHA256.hash(data: h + data)) }

    static func hkdf2(_ ck: Data, _ ikm: Data) -> (Data, Data) {
        let temp = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: ikm, using: SymmetricKey(data: ck))))
        let o1 = Data(HMAC<SHA256>.authenticationCode(for: Data([1]), using: temp))
        let o2 = Data(HMAC<SHA256>.authenticationCode(for: o1 + Data([2]), using: temp))
        return (o1, o2)
    }

    mutating func mixKey(_ ikm: Data) {
        let (newCk, k) = SymmetricState.hkdf2(ck, ikm)
        ck = newCk
        cipher = NoiseCipher(key: k)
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

    func split() -> (NoiseCipher, NoiseCipher) {
        let (k1, k2) = SymmetricState.hkdf2(ck, Data())
        return (NoiseCipher(key: k1), NoiseCipher(key: k2))
    }
}

/// XX handshake state machine:
///   -> e
///   <- e, ee, s, es
///   -> s, se
public final class NoiseHandshake {
    public static let protocolName = "Noise_XX_25519_AESGCM_SHA256"
    static let dhLen = 32

    public let initiator: Bool
    private var sym: SymmetricState
    private let s: NoiseKeyPair
    private var e: NoiseKeyPair?
    private let fixedEphemeral: NoiseKeyPair?
    private var re: Data?
    /// The peer's static public key, available after message 2 (initiator) or message 3 (responder).
    public private(set) var remoteStatic: Data?
    private var step = 0

    /// - Parameter ephemeral: fixed ephemeral key, for test vectors only.
    public init(initiator: Bool, staticKey: NoiseKeyPair, prologue: Data, ephemeral: NoiseKeyPair? = nil) {
        self.initiator = initiator
        self.s = staticKey
        self.fixedEphemeral = ephemeral
        sym = SymmetricState(protocolName: NoiseHandshake.protocolName)
        sym.mixHash(prologue)
    }

    public var isComplete: Bool { step == 3 }
    private var myTurn: Bool { (step % 2 == 0) == initiator }
    /// Channel-binding value, identical on both sides once the handshake completes.
    public var handshakeHash: Data { sym.h }

    public func writeMessage(payload: Data = Data()) throws -> Data {
        guard !isComplete else { throw NoiseError.handshakeComplete }
        guard myTurn else { throw NoiseError.outOfTurn }
        var out = Data()
        switch step {
        case 0:
            let e = fixedEphemeral ?? NoiseKeyPair.generate(); self.e = e
            out += e.publicKey; sym.mixHash(e.publicKey)
        case 1:
            let e = fixedEphemeral ?? NoiseKeyPair.generate(); self.e = e
            out += e.publicKey; sym.mixHash(e.publicKey)
            sym.mixKey(try e.dh(re!))                         // ee
            out += try sym.encryptAndHash(s.publicKey)        // s
            sym.mixKey(try s.dh(re!))                         // es (responder side)
        default:
            out += try sym.encryptAndHash(s.publicKey)        // s
            sym.mixKey(try s.dh(re!))                         // se (initiator side)
        }
        out += try sym.encryptAndHash(payload)
        step += 1
        return out
    }

    public func readMessage(_ message: Data) throws -> Data {
        guard !isComplete else { throw NoiseError.handshakeComplete }
        guard !myTurn else { throw NoiseError.outOfTurn }
        var rest = Data(message)
        func take(_ n: Int) throws -> Data {
            guard rest.count >= n else { throw NoiseError.truncated }
            defer { rest = Data(rest.dropFirst(n)) }
            return Data(rest.prefix(n))
        }
        switch step {
        case 0:
            let k = try take(NoiseHandshake.dhLen); re = k; sym.mixHash(k)
        case 1:
            let k = try take(NoiseHandshake.dhLen); re = k; sym.mixHash(k)
            sym.mixKey(try e!.dh(k))                                                          // ee
            let rs = try sym.decryptAndHash(try take(NoiseHandshake.dhLen + NoiseCipher.tagSize))  // s
            remoteStatic = rs
            sym.mixKey(try e!.dh(rs))                                                         // es (initiator side)
        default:
            let rs = try sym.decryptAndHash(try take(NoiseHandshake.dhLen + NoiseCipher.tagSize))  // s
            remoteStatic = rs
            sym.mixKey(try e!.dh(rs))                                                         // se (responder side)
        }
        let payload = try sym.decryptAndHash(rest)
        step += 1
        return payload
    }

    /// Transport ciphers for the established session.
    public func split() throws -> (send: NoiseCipher, receive: NoiseCipher) {
        guard isComplete else { throw NoiseError.handshakeNotComplete }
        let (c1, c2) = sym.split()          // c1: initiator -> responder
        return initiator ? (c1, c2) : (c2, c1)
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

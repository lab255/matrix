import Foundation
import CryptoKit
import Security

/// Pairing by a code shown on the server, bound to the session it is typed into.
///
/// The server's screen shows a random 6-digit code (below 2^20). The client proves it holds the same
/// code one bit at a time, in 20 rounds, the way Bluetooth's passkey entry does:
///
///     client -> server   pair.commit  c_i = SHA-384(domain ‖ h ‖ clientKeyID ‖ serverKeyID ‖ i ‖ bit_i ‖ n_i)
///     server -> client   pair.bit     the server's bit i
///     client -> server   pair.open    n_i        (only if the server's bit matched its own)
///
/// `h` is the hash of the post-quantum handshake that set up this session. A man in the middle runs
/// two sessions with different `h`, so he cannot pass the client's commitments on to the server: he
/// has to commit to each bit himself before the server reveals it. A wrong guess ends the attempt on
/// the server, which takes the code down (a new request gets a new one) and counts the failure
/// towards its back-off. Surviving all rounds by guessing has a chance of 2^-20. The client never
/// opens a commitment after a mismatch, so a fake server learns nothing it did not already know.
/// Only SHA-384 is used, so this holds against a quantum computer too; no classical PAKE would.
public enum Passkey {
    public static let rounds = 20
    public static let nonceLength = 32
    public static let commitmentLength = 48
    static let domain = Data("matrix pair passkey v1".utf8)

    /// The code's value, from the digits the person typed ("123 456" and "123456" are the same).
    public static func value(of code: String) -> Int? {
        let digits = code.filter(\.isASCII).filter(\.isNumber)
        guard digits.count == 6, let v = Int(digits), v < 1 << rounds else { return nil }
        return v
    }

    public static func bit(_ value: Int, _ round: Int) -> Int { (value >> round) & 1 }

    static func commitment(transcript: Data, clientKeyID: Data, serverKeyID: Data, round: Int, bit: Int, nonce: Data) -> Data {
        var h = SHA384()
        h.update(data: domain); h.update(data: transcript); h.update(data: clientKeyID); h.update(data: serverKeyID)
        h.update(data: Data([UInt8(round), UInt8(bit)])); h.update(data: nonce)
        return Data(h.finalize())
    }

    public enum Failure: Error, Equatable {
        /// Not a code (the client) or not the code (the server).
        case wrongCode
        /// A message out of order, or malformed.
        case protocolError
    }

    /// The client's side. Feed it the server's bits; it answers with openings and the next commitment.
    public final class Prover {
        private let value: Int
        private let transcript: Data, clientKeyID: Data, serverKeyID: Data
        private var nonce = Data()
        public private(set) var round = 0
        public private(set) var finished = false

        public init?(code: String, transcript: Data, clientKeyID: Data, serverKeyID: Data) {
            guard let v = Passkey.value(of: code) else { return nil }
            value = v; self.transcript = transcript; self.clientKeyID = clientKeyID; self.serverKeyID = serverKeyID
        }

        /// The commitment for the current round.
        public func commit() -> (round: Int, commitment: Data) {
            nonce = Passkey.randomNonce()
            return (round, Passkey.commitment(transcript: transcript, clientKeyID: clientKeyID, serverKeyID: serverKeyID,
                                              round: round, bit: Passkey.bit(value, round), nonce: nonce))
        }

        /// The server's bit for the current round: the nonce to open the commitment with, or
        /// `wrongCode` if the server's code differs (then nothing is sent).
        public func receive(round r: Int, bit: Int) throws -> Data {
            guard !finished, r == round, bit == 0 || bit == 1, nonce.count == Passkey.nonceLength else { throw Failure.protocolError }
            guard bit == Passkey.bit(value, round) else { finished = true; nonce = Data(); throw Failure.wrongCode }
            let n = nonce; nonce = Data()
            round += 1; finished = round == Passkey.rounds
            return n
        }
    }

    /// The server's side. Each failure is final: a new attempt needs a new code.
    public final class Verifier {
        private let value: Int
        private let transcript: Data, clientKeyID: Data, serverKeyID: Data
        private var pending: Data?
        public private(set) var round = 0
        private var failed = false
        /// The server has revealed at least one bit of the code, so this code must not be used again with anyone else.
        /// Stays true after a failure (a wrong opening in the first round still followed a revealed bit).
        public private(set) var started = false
        public var succeeded: Bool { round == Passkey.rounds && !failed }

        public init?(code: String, transcript: Data, clientKeyID: Data, serverKeyID: Data) {
            guard let v = Passkey.value(of: code) else { return nil }
            value = v; self.transcript = transcript; self.clientKeyID = clientKeyID; self.serverKeyID = serverKeyID
        }

        /// The client's commitment for this round: the server's bit to send back.
        public func commit(round r: Int, commitment: Data) throws -> Int {
            guard !failed, r == round, round < Passkey.rounds, pending == nil, commitment.count == Passkey.commitmentLength else { failed = true; throw Failure.protocolError }
            pending = commitment; started = true
            return Passkey.bit(value, round)
        }

        /// The client's opening. True once every round has passed.
        public func open(round r: Int, nonce: Data) throws -> Bool {
            guard !failed, r == round, let c = pending, nonce.count == Passkey.nonceLength else { failed = true; throw Failure.protocolError }
            pending = nil
            let expected = Passkey.commitment(transcript: transcript, clientKeyID: clientKeyID, serverKeyID: serverKeyID,
                                              round: round, bit: Passkey.bit(value, round), nonce: nonce)
            guard constantTime(expected, c) else { failed = true; throw Failure.wrongCode }
            round += 1
            return succeeded
        }
    }

    static func randomNonce() -> Data {
        var b = [UInt8](repeating: 0, count: nonceLength)
        guard SecRandomCopyBytes(kSecRandomDefault, b.count, &b) == errSecSuccess else { fatalError("no system randomness") }
        return Data(b)
    }

    static func constantTime(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

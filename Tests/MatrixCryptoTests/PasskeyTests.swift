import Testing
import Foundation
@testable import MatrixCrypto

@Suite struct PasskeyTests {
    let h = Data(repeating: 7, count: 48), ck = Data(repeating: 1, count: 48), sk = Data(repeating: 2, count: 48)

    /// Runs the rounds; returns how far they got and whether the server is satisfied.
    private func run(_ p: Passkey.Prover, _ v: Passkey.Verifier) -> (rounds: Int, paired: Bool, failure: Passkey.Failure?) {
        while !p.finished {
            let c = p.commit()
            let bit: Int
            do { bit = try v.commit(round: c.round, commitment: c.commitment) } catch { return (c.round, false, error as? Passkey.Failure) }
            let n: Data
            do { n = try p.receive(round: c.round, bit: bit) } catch { return (c.round, false, error as? Passkey.Failure) }
            do { if try v.open(round: c.round, nonce: n) { return (c.round + 1, true, nil) } } catch { return (c.round, false, error as? Passkey.Failure) }
        }
        return (p.round, v.succeeded, nil)
    }

    @Test func sameCodeSameSessionPairs() throws {
        let p = try #require(Passkey.Prover(code: "123 456", transcript: h, clientKeyID: ck, serverKeyID: sk))
        let v = try #require(Passkey.Verifier(code: "123456", transcript: h, clientKeyID: ck, serverKeyID: sk))
        let r = run(p, v)
        #expect(r.paired && r.rounds == Passkey.rounds && v.succeeded)
    }

    @Test func aDifferentCodeStopsAtTheFirstDifferentBit() throws {
        // 123456 and 123457 differ in bit 0; 123456 and 123458 first differ in bit 1.
        let p = try #require(Passkey.Prover(code: "123458", transcript: h, clientKeyID: ck, serverKeyID: sk))
        let v = try #require(Passkey.Verifier(code: "123456", transcript: h, clientKeyID: ck, serverKeyID: sk))
        let r = run(p, v)
        #expect(!r.paired && r.rounds == 1 && r.failure == .wrongCode)     // the client noticed and opened nothing
    }

    /// A man in the middle passing the client's messages on unchanged: the client committed over
    /// its own session with him, so the server (in another session) refuses the first opening.
    @Test func relayedCommitmentsDoNotVerifyInAnotherSession() throws {
        let mitmKey = Data(repeating: 9, count: 48), mitmServerKey = Data(repeating: 8, count: 48)
        let p = try #require(Passkey.Prover(code: "654321", transcript: Data(repeating: 3, count: 48), clientKeyID: ck, serverKeyID: mitmServerKey))
        let v = try #require(Passkey.Verifier(code: "654321", transcript: h, clientKeyID: mitmKey, serverKeyID: sk))
        let r = run(p, v)
        #expect(!r.paired && r.rounds == 0 && r.failure == .wrongCode)
        #expect(throws: Passkey.Failure.protocolError) { try v.commit(round: 1, commitment: Data(count: 48)) }    // failure is final
    }

    /// Someone guessing has to commit before the server reveals each bit, and the first wrong guess ends it.
    @Test func guessingFailsAndIsFinal() throws {
        let v = try #require(Passkey.Verifier(code: "000000", transcript: h, clientKeyID: ck, serverKeyID: sk))
        let n = Passkey.randomNonce()
        let c = Passkey.commitment(transcript: h, clientKeyID: ck, serverKeyID: sk, round: 0, bit: 1, nonce: n)
        #expect(try v.commit(round: 0, commitment: c) == 0)
        #expect(v.started)
        #expect(throws: Passkey.Failure.wrongCode) { try v.open(round: 0, nonce: n) }
        #expect(throws: Passkey.Failure.protocolError) { try v.commit(round: 0, commitment: c) }
    }

    @Test func outOfOrderMessagesAreRefused() throws {
        let v = try #require(Passkey.Verifier(code: "000001", transcript: h, clientKeyID: ck, serverKeyID: sk))
        #expect(throws: Passkey.Failure.protocolError) { try v.open(round: 0, nonce: Data(count: 32)) }        // nothing committed
        let v2 = try #require(Passkey.Verifier(code: "000001", transcript: h, clientKeyID: ck, serverKeyID: sk))
        #expect(throws: Passkey.Failure.protocolError) { try v2.commit(round: 1, commitment: Data(count: 48)) } // a round ahead
        let v3 = try #require(Passkey.Verifier(code: "000001", transcript: h, clientKeyID: ck, serverKeyID: sk))
        _ = try v3.commit(round: 0, commitment: Data(count: 48))
        #expect(throws: Passkey.Failure.protocolError) { try v3.commit(round: 0, commitment: Data(count: 48)) } // two commitments, one bit
        let p = try #require(Passkey.Prover(code: "000001", transcript: h, clientKeyID: ck, serverKeyID: sk))
        _ = p.commit()
        #expect(throws: Passkey.Failure.protocolError) { try p.receive(round: 1, bit: 0) }
    }

    @Test func codesAreSixDigitsBelowTwoToTheTwenty() {
        #expect(Passkey.value(of: "999 999") == 999_999)
        #expect(Passkey.value(of: "12345") == nil && Passkey.value(of: "1234567") == nil && Passkey.value(of: "١٢٣٤٥٦") == nil)
        #expect(999_999 < 1 << Passkey.rounds)
    }
}

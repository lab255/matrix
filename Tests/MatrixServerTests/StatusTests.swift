import Foundation
import Testing
@testable import MatrixServerCore

@Suite struct StatusTests {
    private func status(at: Date, controlled: Bool = true) -> ServerStatus {
        ServerStatus(name: "Mini", pid: 1, port: 7341, httpPort: 0, host: "mini.local", advertised: true, startedAt: Date(timeIntervalSince1970: 1), updatedAt: at,
                     targets: [.init(id: "screen", name: "Mini", source: "screen", input: true, inputReady: true, controller: controlled ? "Book" : nil, recording: false, layout: "us", layoutSource: "detected")],
                     viewers: [.init(id: "c1", name: "Book", kind: "native", address: "10.0.0.2", since: Date(timeIntervalSince1970: 2), viewing: ["screen"], controlling: controlled ? ["screen"] : [])],
                     pairingPending: false, pairedClients: 1, failedPairings: 0, version: "0.1.3", build: "14")
    }

    /// The sharing window draws itself again when this changes, so it must not change by itself.
    @Test func theFingerprintChangesOnlyWithTheStatus() throws {
        let first = status(at: Date(timeIntervalSince1970: 100)).fingerprint
        var junk = [[UInt8]]()                      // moves the encoder's dictionaries about in memory, which is what their order hangs on
        for i in 0..<500 {
            junk.append([UInt8](repeating: 0, count: 16 + i * 37 % 2000)); if junk.count > 20 { junk.remove(at: i % 20) }
            #expect(status(at: Date(timeIntervalSince1970: 100 + Double(i))).fingerprint == first)
        }
        #expect(status(at: Date(timeIntervalSince1970: 100), controlled: false).fingerprint != first)
    }

    /// An unchanged status is written every `rewriteEvery`, seen up to a second (and some leeway) late, and in whole seconds.
    @Test func aHealthyServerNeverLooksDown() throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let written = Date(timeIntervalSince1970: 1000.99)
        let read = try dec.decode(ServerStatus.self, from: enc.encode(status(at: written)))
        #expect(read.isFresh(now: written.addingTimeInterval(ServerStatus.rewriteEvery + 1.2)))
        #expect(!read.isFresh(now: written.addingTimeInterval(ServerStatus.staleAfter)))
    }
}

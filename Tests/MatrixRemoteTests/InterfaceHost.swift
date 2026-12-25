import Testing
import Foundation
import MatrixHID
@testable import MatrixServerCore

/// What the app's interface tests (ios/UITests) are run against: servers, one for each folder in
/// the one given, that tell them their pairing code and what their simulated keyboard and pointer were sent, in files. Not a test by
/// itself: `scripts/ios test` starts it, with the folder to use, and ends each by making `stop` in its folder.
@MainActor @Suite struct InterfaceHost {
    nonisolated static let folder = ProcessInfo.processInfo.environment["MATRIX_UI_HOST"].map { URL(fileURLWithPath: $0) }

    @Test(.enabled(if: folder != nil)) func serve() async throws {
        let all = try FileManager.default.contentsOfDirectory(at: try #require(Self.folder), includingPropertiesForKeys: nil).filter(\.hasDirectoryPath)
        try await withThrowingTaskGroup(of: Void.self) { g in
            for dir in all { g.addTask { try await Self.serve(dir) } }
            try await g.waitForAll()
        }
    }

    /// One server for one simulator: only one viewer can be in control of a screen.
    static func serve(_ dir: URL) async throws {
        let h = try SessionTests.Host(); defer { h.stop() }
        let sim = try #require(h.server.simulatedBridge(target: "t1"))
        func write(_ s: String, _ name: String) throws { try s.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        try write("127.0.0.1:\(h.port)", "address")
        let end = Date().addingTimeInterval(400)
        var told = ("", "")
        while Date() < end, !FileManager.default.fileExists(atPath: dir.appendingPathComponent("stop").path) {
            if let c = h.codes.last, c != told.0 { told.0 = c; try write(c, "code") }
            // One line per report: its type, then its bytes.
            let seen = "typed \(sim.typedText())\n" + sim.deliveredSnapshot().map { "\($0.type) " + $0.payload.map { String(format: "%02x", $0) }.joined() }.joined(separator: "\n")
            if seen != told.1 { told.1 = seen; try write(seen, "seen") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

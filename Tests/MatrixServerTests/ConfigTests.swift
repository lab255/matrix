import Testing
import Foundation
@testable import MatrixServerCore
import MatrixHID

@Suite struct ConfigTests {
    static let examples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("examples")

    /// The example files are what people copy; they must keep matching what the server reads.
    @Test func exampleConfigurationsDecode() throws {
        let files = try FileManager.default.contentsOfDirectory(at: ConfigTests.examples, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        #expect(files.count >= 2)
        for file in files {
            let config = try JSONDecoder().decode(ServerConfig.self, from: Data(contentsOf: file))
            #expect(!config.targets.isEmpty, "\(file.lastPathComponent)")
            #expect(Set(config.targets.map(\.id)).count == config.targets.count, "\(file.lastPathComponent): duplicate target ids")
            for t in config.targets {
                #expect(["uvc", "test", "file"].contains(t.source.kind), "\(file.lastPathComponent): source kind \(t.source.kind)")
                #expect((try? KeyboardLayout.load(t.layout)) != nil, "\(file.lastPathComponent): layout \(t.layout)")
                if let a = t.audio { #expect(["capture", "tone"].contains(a.kind)) }
            }
        }
        let full = try JSONDecoder().decode(ServerConfig.self, from: Data(contentsOf: ConfigTests.examples.appendingPathComponent("full.json")))
        #expect(full.tls != nil && full.relay?.url.hasPrefix("wss://") == true)
        #expect(full.targets.map(\.tenant) == ["default", "default", "lab"])
        #expect(full.targets[0].power && !full.targets[1].power)
    }

    @Test func defaultsApplyToAMinimalConfiguration() throws {
        let json = #"{"targets":[{"id":"a","source":{"kind":"test"}}]}"#
        let c = try JSONDecoder().decode(ServerConfig.self, from: Data(json.utf8))
        #expect(c.port == ServerConfig.defaultPort && c.bitrate == 20_000_000 && c.tls == nil && c.relay == nil && c.webDir == nil)
        let t = c.targets[0]
        #expect(t.name == "a" && t.tenant == "default" && t.layout == "us" && t.serial == nil && t.audio == nil && !t.power)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ServerConfig.self, from: Data(#"{"name":"x"}"#.utf8)) }
    }

    @Test func storeKeepsIdentityAndPairingsAcrossRestarts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("matrix-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try ServerStore(directory: dir)
        let key = Data((0..<32).map { UInt8($0) })
        try first.pair(key: key, name: "laptop", tenant: "lab")
        let second = try ServerStore(directory: dir)
        #expect(second.identity.publicKey == first.identity.publicKey)
        #expect(second.client(forKey: key)?.name == "laptop" && second.client(forKey: key)?.tenant == "lab")
        let mode = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("identity.key").path)[.posixPermissions] as? Int
        #expect(mode == 0o600)                                  // the identity key is private to the user
        try second.unpair(key: key.map { String(format: "%02x", $0) }.joined())
        #expect(try ServerStore(directory: dir).allClients.isEmpty)
        // A pairing that cannot be saved is not kept in memory either.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        #expect(throws: (any Error).self) { try second.pair(key: key, name: "x", tenant: "default") }
        #expect(second.client(forKey: key) == nil)
    }
}

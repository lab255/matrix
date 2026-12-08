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
        #expect(full.targets[0].wakeMAC?.description == "00:11:22:33:44:55" && full.targets[1].wakeMAC == nil)
        #expect(full.targets.map(\.record) == [false, true, false] && full.recording?.maxGB == 50 && full.recording?.enabled == true)
        #expect(full.targets.map(\.sources.count) == [1, 1, 2] && full.targets[2].displayName(1) == "Right monitor")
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
        let key = Data((0..<48).map { UInt8($0) })
        try first.pair(key: key, name: "laptop", tenant: "lab")
        try first.pair(key: Data(count: 32), name: "old", tenant: "lab")      // paired under generation 1 (X25519)
        let second = try ServerStore(directory: dir)
        #expect(second.identity.keyID == first.identity.keyID)
        #expect(second.client(forKey: key)?.name == "laptop" && second.client(forKey: key)?.tenant == "lab")
        #expect(second.client(forKey: Data(count: 32)) == nil && second.allClients.count == 1)   // pre-post-quantum pairings are dropped
        let mode = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("identity.key").path)[.posixPermissions] as? Int
        #expect(mode == 0o600)                                  // the identity key is private to the user
        // So is the list of who may control this machine, and the directory, even one that was left open.
        func perms(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        #expect(try perms(dir.appendingPathComponent("clients.json")) == 0o600 && perms(dir) == 0o700)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dir.appendingPathComponent("clients.json").path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dir.appendingPathComponent("identity.key").path)
        _ = try ServerStore(directory: dir)
        #expect(try perms(dir) == 0o700 && perms(dir.appendingPathComponent("clients.json")) == 0o600 && perms(dir.appendingPathComponent("identity.key")) == 0o600)
        try second.unpair(key: key.map { String(format: "%02x", $0) }.joined())
        #expect(try ServerStore(directory: dir).allClients.isEmpty)
        // A pairing that cannot be saved is not kept in memory either.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        #expect(throws: (any Error).self) { try second.pair(key: key, name: "x", tenant: "default") }
        #expect(second.client(forKey: key) == nil)
    }

    @Test func viewOnlyClientsMayNotControl() throws {
        let target = TargetConfig(id: "a", name: "a", source: SourceConfig(kind: "test"))
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        // Records written before `access` existed have none, and keep the control that pairing gave them.
        let old = try dec.decode(ClientRecord.self, from: Data(#"{"key":"00","name":"n","tenant":"default","pairedAt":"2026-01-01T00:00:00Z"}"#.utf8))
        #expect(old.access == nil && Authorizer.can(old, .view, target) && Authorizer.can(old, .control, target))
        var viewer = old; viewer.access = .view
        #expect(Authorizer.can(viewer, .view, target) && !Authorizer.can(viewer, .control, target))
        var other = old; other.tenant = "lab"
        #expect(!Authorizer.can(other, .view, target) && !Authorizer.can(other, .control, target))
    }
}

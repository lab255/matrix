import Testing
import Foundation
import CryptoKit
@testable import MatrixUpdate

/// The shared vectors (written by the Rust side, `update/vectors/v1.json`): both implementations
/// must reach the same result, version and rollback flag for every case.
@Suite struct VectorTests {
    struct File: Decodable {
        struct Entry: Decodable { var name: String; var manifest: String; var signature: String }
        struct Expect: Decodable { var result: String; var version: String?; var rollback: Bool?; var reason: String? }
        struct Case: Decodable {
            var name: String, manifest: String, platform: String, channel: String, installed: String, installId: String
            var manual: Bool, lastSequence: UInt64, now: String, system: String?, expect: Expect
        }
        var publicKey: String; var context: String; var manifests: [Entry]; var cases: [Case]
    }

    static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../update/vectors/v1.json").standardizedFileURL

    @Test(.enabled(if: FileManager.default.fileExists(atPath: VectorTests.url.path), "update/vectors/v1.json is not there yet"))
    func sharedVectors() throws {
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: VectorTests.url))
        #expect(file.context == "matrix-update/1" && Data(file.context.utf8) == UpdateSignature.context)
        let key = try #require(UpdateSignature.publicKey(base64: file.publicKey))
        let manifests = Dictionary(uniqueKeysWithValues: file.manifests.map { ($0.name, $0) })
        #expect(file.cases.count >= 33)
        print("shared vectors: \(file.manifests.count) manifests, \(file.cases.count) cases")
        for c in file.cases {
            let entry = try #require(manifests[c.manifest], "case \(c.name) names a missing manifest")
            let bytes = try #require(Data(base64Encoded: entry.manifest))
            let sig = try #require(UpdateSignature.decode(sigFile: Data(entry.signature.utf8)), "case \(c.name): signature")
            let now = try #require(UpdatePolicy.parseRFC3339(c.now))
            let ctx = DecisionContext(platform: c.platform, channel: c.channel, installed: c.installed, installId: c.installId,
                                      manual: c.manual, lastSequence: c.lastSequence, now: now, system: c.system)
            let got: (result: String, version: String?, rollback: Bool, reason: String)
            do {
                switch try UpdatePolicy.decide(manifest: bytes, signature: sig, key: key, context: ctx).1 {
                case .update(let r, let rollback): got = ("update", r.version, rollback, "")
                case .none(let reason): got = ("none", nil, false, reason)
                }
            } catch {
                got = ("error", nil, false, "\(error)")
            }
            #expect(got.result == c.expect.result, "\(c.name): \(got.reason)")
            #expect(got.version == c.expect.version, "\(c.name)")
            #expect(got.rollback == (c.expect.rollback ?? false), "\(c.name)")
        }
    }
}

/// A manifest signed here with a fresh key, for the cases the vectors do not cover.
struct Signed {
    let key = try! MLDSA87.PrivateKey()
    var pub: MLDSA87.PublicKey { key.publicKey }
    func sign(_ d: Data) -> Data { try! key.signature(for: d, context: UpdateSignature.context) }

    static func manifest(version: String = "1.2.3", build: String = "7", sequence: UInt64 = 100, rollout: Int = 100, size: UInt64 = 10,
                         sha384: String = String(repeating: "ab", count: 48), url: String = "https://example.invalid/m.zip",
                         expires: String = "null", published: String = #""published":"2026-12-12T10:00:00Z","#) -> Data {
        Data("""
        {"format":1,"product":"matrix","platform":"macos","channel":"stable","sequence":\(sequence),\(published)"expires":\(expires),
         "release":{"version":"\(version)","build":\(build),"url":"\(url)","size":\(size),
                    "sha384":"\(sha384)","minimumSystem":"26.0","rollout":\(rollout),"critical":false},
         "previous":null,"revoked":[]}
        """.utf8)
    }
}

func ctx(installed: String = "1.2.2", manual: Bool = false, last: UInt64 = 0, id: String = "00112233445566778899aabbccddeeff",
         system: String? = "26.1") -> DecisionContext {
    DecisionContext(installed: installed, installId: id, manual: manual, lastSequence: last, now: Date(), system: system)
}

@Suite struct PolicyTests {
    @Test func tamperedManifestIsRejected() throws {
        let s = Signed()
        let m = Signed.manifest()
        let sig = s.sign(m)
        #expect(throws: Never.self) { try UpdatePolicy.decide(manifest: m, signature: sig, key: s.pub, context: ctx()) }
        var tampered = m
        let i = try #require(tampered.firstRange(of: Data("1.2.3".utf8))).lowerBound
        tampered[i] = UInt8(ascii: "9")                                 // 9.2.3: a "newer" version
        #expect(throws: ManifestRejection("bad signature")) { try UpdatePolicy.decide(manifest: tampered, signature: sig, key: s.pub, context: ctx()) }
        // Whitespace counts too: the signature is over the exact bytes.
        #expect(throws: ManifestRejection("bad signature")) { try UpdatePolicy.decide(manifest: m + Data(" ".utf8), signature: sig, key: s.pub, context: ctx()) }
        // Another key, and a signature made without the context string.
        #expect(throws: ManifestRejection("bad signature")) { try UpdatePolicy.decide(manifest: m, signature: sig, key: Signed().pub, context: ctx()) }
        let noContext = try s.key.signature(for: m)
        #expect(throws: ManifestRejection("bad signature")) { try UpdatePolicy.decide(manifest: m, signature: noContext, key: s.pub, context: ctx()) }
    }

    @Test func signatureFileFormat() throws {
        let s = Signed(), sig = s.sign(Signed.manifest())
        #expect(UpdateSignature.decode(sigFile: Data((sig.base64EncodedString() + "\n").utf8)) == sig)
        #expect(UpdateSignature.decode(sigFile: Data(sig.base64EncodedString().utf8)) == sig)
        #expect(UpdateSignature.decode(sigFile: Data(sig.prefix(100).base64EncodedString().utf8)) == nil)
        #expect(UpdateSignature.decode(sigFile: Data("not base64".utf8)) == nil)
    }

    @Test func sequence() throws {
        let s = Signed(), m = Signed.manifest(sequence: 500), sig = s.sign(m)
        #expect(throws: Never.self) { try UpdatePolicy.decide(manifest: m, signature: sig, key: s.pub, context: ctx(last: 500)) }
        #expect(throws: Never.self) { try UpdatePolicy.decide(manifest: m, signature: sig, key: s.pub, context: ctx(last: 499)) }
        #expect(throws: ManifestRejection.self) { try UpdatePolicy.decide(manifest: m, signature: sig, key: s.pub, context: ctx(last: 501)) }
        // A replayed older manifest, validly signed, is refused once a newer one was seen.
        let old = Signed.manifest(version: "1.2.4", sequence: 400)
        #expect(throws: ManifestRejection.self) { try UpdatePolicy.decide(manifest: old, signature: s.sign(old), key: s.pub, context: ctx(last: 500)) }
    }

    @Test func versions() {
        #expect(Version("1.10.0")! > Version("1.9.9")!)
        #expect(Version("1.2")! == Version("1.2.0")!)
        #expect(Version("2")! > Version("1.99.99")!)
        #expect(Version("1.2.3.4")! > Version("1.2.3")! && Version("1.2.3.0")! == Version("1.2.3")!)
        #expect(Version("1.x") == nil && Version("") == nil && Version("1..2") == nil && Version("-1") == nil)
        // No trimming: surrounding spaces make a version malformed.
        #expect(Version(" 1.2.3") == nil && Version("1.2.3 ") == nil && Version("+1") == nil)
    }

    @Test func rolloutBucketIsStableAndSpread() {
        #expect(UpdatePolicy.bucket(installId: "94c76f2c8a7f5e5159e68d78b94b8013", version: "1.2.3")
                == UpdatePolicy.bucket(installId: "94c76f2c8a7f5e5159e68d78b94b8013", version: "1.2.3"))
        var input = Data("abc".utf8); input.append(0); input.append(contentsOf: Data("1.0.0".utf8))
        let n = Array(SHA384.hash(data: input)).prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        #expect(UpdatePolicy.bucket(installId: "abc", version: "1.0.0") == n % 100)
        let buckets = (0..<400).map { _ in UpdatePolicy.bucket(installId: UpdateState.newInstallId(), version: "1.0.0") }
        #expect(buckets.allSatisfy { $0 < 100 } && Set(buckets).count > 50)
    }

    @Test func rolloutZeroHaltsButManualStillUpdates() throws {
        let s = Signed(), m = Signed.manifest(rollout: 0), sig = s.sign(m)
        #expect(try UpdatePolicy.decide(manifest: m, signature: sig, key: s.pub, context: ctx()).1 == .none(reason: "not in this rollout yet"))
        guard case .update(let r, false) = try UpdatePolicy.decide(manifest: m, signature: sig, key: s.pub, context: ctx(manual: true)).1 else {
            Issue.record("manual check should update"); return
        }
        #expect(r.version == "1.2.3")
    }

    @Test func systemVersion() throws {
        let s = Signed(), m = Signed.manifest(), sig = s.sign(m)
        // Absent: no check. Malformed: an error. Older than the minimum: no update.
        guard case .update = try UpdatePolicy.decide(manifest: m, signature: sig, key: s.pub, context: ctx(system: nil)).1 else { Issue.record("should update"); return }
        #expect(throws: ManifestRejection.self) { try UpdatePolicy.decide(manifest: m, signature: sig, key: s.pub, context: ctx(system: "26.x")) }
        #expect(throws: ManifestRejection.self) { try UpdatePolicy.decide(manifest: m, signature: sig, key: s.pub, context: ctx(system: "26.1 ")) }
        #expect(try UpdatePolicy.decide(manifest: m, signature: sig, key: s.pub, context: ctx(system: "25.9")).1 == .none(reason: "system too old"))
    }

    @Test func expiryAtFullPrecision() throws {
        let s = Signed(), m = Signed.manifest(expires: #""2026-12-12T12:00:00Z""#), sig = s.sign(m)
        var c = ctx()
        c.now = try #require(UpdatePolicy.parseRFC3339("2026-12-12T12:00:00Z"))
        #expect(throws: Never.self) { try UpdatePolicy.decide(manifest: m, signature: sig, key: s.pub, context: c) }
        c.now = try #require(UpdatePolicy.parseRFC3339("2026-12-12T12:00:00.5Z"))
        #expect(throws: ManifestRejection.self) { try UpdatePolicy.decide(manifest: m, signature: sig, key: s.pub, context: c) }
    }

    @Test func requiredFieldsAndMalformedValuesAreRejected() {
        let s = Signed()
        let ok = Signed.manifest()
        let bad: [Data] = [
            Data("[]".utf8), Data(#"{"format":1}"#.utf8),
            Signed.manifest(published: ""),                                       // no `published`
            Data(String(decoding: ok, as: UTF8.self).replacingOccurrences(of: #""build":7,"#, with: "").utf8),   // no `build`
            Signed.manifest(version: "1.two"), Signed.manifest(version: " 1.2.3"), Signed.manifest(size: 0),
            Signed.manifest(sha384: String(repeating: "zz", count: 48)), Signed.manifest(sha384: "abcd"),
            Signed.manifest(rollout: 101), Signed.manifest(build: "-1"),
        ]
        for m in bad {
            #expect(throws: ManifestRejection.self, "\(String(decoding: m, as: UTF8.self))") {
                try UpdatePolicy.decide(manifest: m, signature: s.sign(m), key: s.pub, context: ctx())
            }
        }
        #expect(throws: ManifestRejection("invalid install id")) { try UpdatePolicy.decide(manifest: ok, signature: s.sign(ok), key: s.pub, context: ctx(id: "XYZ")) }
        #expect(throws: ManifestRejection.self) { try UpdatePolicy.decide(manifest: ok, signature: s.sign(ok), key: s.pub, context: ctx(installed: " 1.2.2")) }
    }
}

@Suite struct ConfigTests {
    let key = Signed().pub.rawRepresentation.base64EncodedString()

    private func defaults(_ feed: String?) -> UserDefaults {
        let d = UserDefaults(suiteName: "matrix-update-tests-\(UUID().uuidString)")!
        if let feed { d.set(feed, forKey: "UpdateFeedURL") }
        return d
    }

    @Test func absentKeysMeanOff() {
        guard case .failure(.notConfigured) = UpdateConfig.load(info: [:], defaults: defaults(nil)) else { Issue.record("should be off"); return }
        guard case .failure(.notConfigured) = UpdateConfig.load(info: ["MatrixUpdateFeedURL": "https://x/y.json"], defaults: defaults(nil)) else { Issue.record("should be off"); return }
    }

    @Test func overrideOnlyForDevelopmentKey() throws {
        let base: [String: Any] = ["MatrixUpdateFeedURL": "https://github.com/o/r/releases/latest/download/update-macos.json", "MatrixUpdatePublicKey": key]
        var info = base; info["MatrixUpdateKeyKind"] = "development"
        let dev = try UpdateConfig.load(info: info, defaults: defaults("http://127.0.0.1:9/update-macos.json")).get()
        #expect(dev.feedURL.absoluteString == "http://127.0.0.1:9/update-macos.json")
        #expect(dev.signatureURL.absoluteString == "http://127.0.0.1:9/update-macos.json.sig")
        info["MatrixUpdateKeyKind"] = "release"
        let rel = try UpdateConfig.load(info: info, defaults: defaults("http://127.0.0.1:9/update-macos.json")).get()
        #expect(rel.feedURL.absoluteString == base["MatrixUpdateFeedURL"] as? String)
        info["MatrixUpdateFeedURL"] = "http://example.com/update-macos.json"
        guard case .failure(.invalid) = UpdateConfig.load(info: info, defaults: defaults(nil)) else { Issue.record("http feed accepted"); return }
        info["MatrixUpdatePublicKey"] = "AAAA"
        guard case .failure(.invalid) = UpdateConfig.load(info: info, defaults: defaults(nil)) else { Issue.record("bad key accepted"); return }
    }
}

/// A private temporary directory, removed afterwards.
final class TempDir: @unchecked Sendable {
    let url: URL
    init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("matrix-update-\(UUID().uuidString)").resolvingSymlinksInPath()
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { _ = Installer.capture("/bin/chmod", ["-R", "u+w", url.path]); try? FileManager.default.removeItem(at: url) }
    func sub(_ name: String) -> URL { url.appendingPathComponent(name) }
}

@Suite struct StateTests {
    @Test func persistsPrivately() throws {
        let tmp = TempDir(), store = UpdateStore(paths: UpdatePaths(root: tmp.sub("Updates")))
        let pending = PendingInstall(version: "1.2.5", build: 9, from: "1.2.3", fromBuild: "8", appPath: "/Applications/Matrix.app",
                                     at: Date(timeIntervalSince1970: 1_800_000_100), requirement: #"identifier "online.able.matrix.mac""#, relaunch: true)
        let saved = try store.update { s -> UpdateState in
            s.accept(sequence: 1797000000, feed: "https://a/update-macos.json")
            s.lastCheck = Date(timeIntervalSince1970: 1_800_000_000)
            s.failedVersions = ["1.2.4"]; s.automatic = false; s.pending = pending
            return s
        }
        #expect(try store.read() == saved)
        let paths = store.paths
        #expect(try FileManager.default.attributesOfItem(atPath: paths.state.path)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: paths.root.path)[.posixPermissions] as? Int == 0o700)
    }

    @Test func sequenceOnlyGoesUpAcrossWriters() throws {
        let tmp = TempDir(), paths = UpdatePaths(root: tmp.sub("Updates"))
        let feed = "https://a/update-macos.json"
        // Many writers (as separate viewer and menu bar processes would be), each with its own store.
        DispatchQueue.concurrentPerform(iterations: 64) { i in
            _ = try? UpdateStore(paths: paths).update { s in
                s.accept(sequence: UInt64(1000 + (i * 37) % 64), feed: feed)
                if i % 3 == 0 { s.automatic.toggle() }             // unrelated changes do not undo it
            }
        }
        #expect(try UpdateStore(paths: paths).read().lastSequence[feed] == 1063)
        var s = try UpdateStore(paths: paths).read()
        s.accept(sequence: 5, feed: feed)
        #expect(s.lastSequence[feed] == 1063)
    }

    @Test func unreadableStateIsAnErrorNotAReset() throws {
        let tmp = TempDir(), store = UpdateStore(paths: UpdatePaths(root: tmp.sub("Updates")))
        try store.update { $0.accept(sequence: 900, feed: "f") }
        try Data("{ not json".utf8).write(to: store.paths.state)
        #expect(throws: StateError.self) { try store.read() }
        #expect(throws: StateError.self) { try store.update { $0.accept(sequence: 1, feed: "f") } }
        try Data(#"{"installId":"00112233445566778899aabbccddeeff","lastSequence":{"f":"lots"}}"#.utf8).write(to: store.paths.state)
        #expect(throws: StateError.self) { try store.read() }
        // Only a missing file is a first run.
        try FileManager.default.removeItem(at: store.paths.state)
        #expect(try store.read().lastSequence.isEmpty)
    }

    @Test func savingFailureIsAnError() throws {
        let tmp = TempDir(), store = UpdateStore(paths: UpdatePaths(root: tmp.sub("Updates")))
        try store.update { $0.accept(sequence: 900, feed: "f") }
        // An immutable directory: nothing in it can be replaced.
        try Installer.run("/usr/bin/chflags", ["uchg", store.paths.root.path])
        defer { _ = try? Installer.run("/usr/bin/chflags", ["nouchg", store.paths.root.path]) }
        #expect(throws: StateError.self) { try store.update { $0.accept(sequence: 901, feed: "f") } }
        try Installer.run("/usr/bin/chflags", ["nouchg", store.paths.root.path])
        #expect(try store.read().lastSequence["f"] == 900)
    }

    @Test func helperFailuresAreMerged() throws {
        let tmp = TempDir(), store = UpdateStore(paths: UpdatePaths(root: tmp.sub("Updates")))
        try store.update { $0.pending = PendingInstall(version: "2.0.0", build: 2, from: "1.0.0", fromBuild: "1", appPath: "/x", at: Date(), requirement: "", relaunch: true) }
        try Data("2.0.0\n".utf8).write(to: store.paths.failedList)
        try store.update { _ in }
        let s = try store.read()
        #expect(s.failedVersions == ["2.0.0"] && s.pending == nil)
        #expect(!FileManager.default.fileExists(atPath: store.paths.failedList.path))
    }
}

@Suite struct DownloadTests {
    @Test func checksSizeAndHashWhileStreaming() async throws {
        let tmp = TempDir()
        let body = Data((0..<200_000).map { UInt8($0 % 251) })
        let src = tmp.sub("source.bin"); try body.write(to: src)
        let hash = Data(SHA384.hash(data: body)).hexString
        let dest = tmp.sub("out.zip")
        let f = Fetcher()
        try await f.download(src, to: dest, size: Int64(body.count), sha384: hash)
        #expect(try Data(contentsOf: dest) == body)
        #expect(try FileManager.default.attributesOfItem(atPath: dest.path)[.posixPermissions] as? Int == 0o600)
        var wrong = Array(hash); wrong[0] = wrong[0] == "0" ? "1" : "0"
        await #expect(throws: DownloadError.hashMismatch) { try await f.download(src, to: dest, size: Int64(body.count), sha384: String(wrong)) }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
        await #expect(throws: DownloadError.self) { try await f.download(src, to: dest, size: Int64(body.count - 1), sha384: hash) }
        await #expect(throws: DownloadError.sizeMismatch(expected: Int64(body.count + 1), got: Int64(body.count))) {
            try await f.download(src, to: dest, size: Int64(body.count + 1), sha384: hash)
        }
    }

    @Test func manifestFetchIsCapped() async throws {
        let tmp = TempDir()
        let src = tmp.sub("m.json"); try Data(repeating: 0x20, count: 3000).write(to: src)
        let f = Fetcher()
        #expect(try await f.fetch(src, limit: 3000).count == 3000)
        await #expect(throws: DownloadError.self) { try await f.fetch(src, limit: 2999) }
        #expect(try f.fetchBlocking(src).count == 3000)
    }
}

/// Fake app bundles: an Info.plist and a shell script (or a copy of /usr/bin/true, signed ad hoc).
enum FakeApp {
    static func make(at app: URL, version: String, build: String = "1", identifier: String = "online.able.matrix.mac", script: String = "#!/bin/sh\nexit 0\n") throws {
        let fm = FileManager.default
        try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": version, "CFBundleVersion": build,
                                   "CFBundleExecutable": "Matrix", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let exe = app.appendingPathComponent("Contents/MacOS/Matrix")
        try? fm.removeItem(at: exe)
        try Data(script.utf8).write(to: exe)
        chmod(exe.path, 0o755)
    }
    /// A real (ad hoc) code signature with identifier `online.able.matrix.mac`.
    static func signed(at app: URL, version: String, build: String = "1") throws {
        try make(at: app, version: version, build: build)
        let exe = app.appendingPathComponent("Contents/MacOS/Matrix")
        try FileManager.default.removeItem(at: exe)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: exe)
        try Installer.run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", "online.able.matrix.mac", app.path])
    }
    static func version(_ app: URL) -> String? {
        (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any])?["CFBundleShortVersionString"] as? String
    }
    static func zip(_ app: URL, to zip: URL) throws -> (size: UInt64, sha384: String) {
        try Installer.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path])
        let d = try Data(contentsOf: zip)
        return (UInt64(d.count), Data(SHA384.hash(data: d)).hexString)
    }
    static func versionOnly(_ v: String, _ b: String? = nil) -> (URL) throws -> Void {
        { try CodeCheck.checkBundle(app: $0, identifier: "online.able.matrix.mac", version: v, build: b) }
    }
}

/// A zip made by hand (stored entries, central directory only meaningful): for layouts `ditto`
/// would never write.
enum HandZip {
    struct E { var name: String; var data: Data = Data(); var mode: UInt32 = 0o100644; var declared: UInt32? }
    static func make(_ entries: [E]) -> Data {
        func le16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
        func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var out = Data(), central = Data()
        for e in entries {
            let name = Data(e.name.utf8), offset = UInt32(out.count)
            out += le32(0x0403_4b50) + le16(10) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0)
            out += le32(UInt32(e.data.count)) + le32(UInt32(e.data.count)) + le16(name.count) + le16(0) + name + e.data
            central += le32(0x0201_4b50) + le16(0x031e) + le16(10) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0)
            central += le32(UInt32(e.data.count)) + le32(e.declared ?? UInt32(e.data.count)) + le16(name.count) + le16(0) + le16(0)
            central += le16(0) + le16(0) + le32(e.mode << 16) + le32(offset) + name
        }
        let cdOffset = UInt32(out.count)
        out += central
        out += le32(0x0605_4b50) + le16(0) + le16(0) + le16(entries.count) + le16(entries.count) + le32(UInt32(central.count)) + le32(cdOffset) + le16(0)
        return out
    }
}

@Suite struct ArchiveTests {
    let dir = HandZip.E(name: "Matrix.app/", mode: 0o040755)

    @Test func dittoArchivesPass() throws {
        let tmp = TempDir()
        try FakeApp.make(at: tmp.sub("src/Matrix.app"), version: "3.0.0")
        let z = try FakeApp.zip(tmp.sub("src/Matrix.app"), to: tmp.sub("u.zip"))
        try UpdateArchive.checkBeforeExpanding(Data(contentsOf: tmp.sub("u.zip")))
        let staging = try Installer.privateDirectory(in: tmp.url, prefix: ".s-")
        #expect(try FileManager.default.attributesOfItem(atPath: staging.path)[.posixPermissions] as? Int == 0o700)
        let app = try Installer.expandVerified(tmp.sub("u.zip"), size: z.size, sha384: z.sha384, into: staging)
        #expect(FakeApp.version(app) == "3.0.0")
    }

    @Test func badLayoutsAreRefusedBeforeExpanding() {
        let cases: [(String, [HandZip.E])] = [
            ("other top-level entry", [dir, .init(name: "Other.app/x")]),
            ("sibling", [dir, .init(name: "__MACOSX/._Matrix.app")]),
            ("Matrix.app is a symlink", [.init(name: "Matrix.app", data: Data("/Applications/Evil.app".utf8), mode: 0o120755)]),
            ("no root directory", [.init(name: "Matrix.app/Contents/Info.plist")]),
            ("dot-dot", [dir, .init(name: "Matrix.app/../../escape")]),
            ("absolute", [.init(name: "/Matrix.app/x")]),
            ("written through a link", [dir, .init(name: "Matrix.app/x", data: Data("/tmp".utf8), mode: 0o120755), .init(name: "Matrix.app/x/evil")]),
            ("expands too far", [dir, .init(name: "Matrix.app/big", declared: 250_000_000)]),
        ]
        for (what, entries) in cases {
            #expect(throws: ArchiveError.self, "\(what)") { try UpdateArchive.checkBeforeExpanding(HandZip.make(entries)) }
        }
        #expect(throws: Never.self) { try UpdateArchive.checkBeforeExpanding(HandZip.make([dir, .init(name: "Matrix.app/a")])) }
        #expect(UpdateArchive.expansionLimit(archiveSize: 50_000_000) == 1_000_000_000)
        #expect(UpdateArchive.expansionLimit(archiveSize: 1000) == 200_000_000)
    }

    @Test func expandedTreeIsChecked() throws {
        let tmp = TempDir()
        // A link inside the bundle is fine; one that leaves it is not.
        let good = tmp.sub("good"); try FakeApp.make(at: good.appendingPathComponent("Matrix.app"), version: "1.0.0")
        try FileManager.default.createSymbolicLink(atPath: good.appendingPathComponent("Matrix.app/Contents/Current").path, withDestinationPath: "MacOS")
        #expect(throws: Never.self) { try UpdateArchive.checkExpanded(good, archiveSize: 1000) }
        let out = tmp.sub("out"); try FakeApp.make(at: out.appendingPathComponent("Matrix.app"), version: "1.0.0")
        try FileManager.default.createSymbolicLink(atPath: out.appendingPathComponent("Matrix.app/Contents/x").path, withDestinationPath: "../../..")
        #expect(throws: ArchiveError.self) { try UpdateArchive.checkExpanded(out, archiveSize: 1000) }
        let abs = tmp.sub("abs"); try FakeApp.make(at: abs.appendingPathComponent("Matrix.app"), version: "1.0.0")
        try FileManager.default.createSymbolicLink(atPath: abs.appendingPathComponent("Matrix.app/Contents/x").path, withDestinationPath: "/etc")
        #expect(throws: ArchiveError.self) { try UpdateArchive.checkExpanded(abs, archiveSize: 1000) }
        let link = tmp.sub("link"); try FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.appendingPathComponent("Matrix.app").path, withDestinationPath: good.appendingPathComponent("Matrix.app").path)
        #expect(throws: ArchiveError.self) { try UpdateArchive.checkExpanded(link, archiveSize: 1000) }
        let two = tmp.sub("two"); try FakeApp.make(at: two.appendingPathComponent("Matrix.app"), version: "1.0.0")
        try Data().write(to: two.appendingPathComponent("extra"))
        #expect(throws: ArchiveError.self) { try UpdateArchive.checkExpanded(two, archiveSize: 1000) }
    }
}

@Suite(.serialized) struct InstallTests {
    @Test func installsFromTheVerifiedArchiveOnly() throws {
        let tmp = TempDir(), paths = UpdatePaths(root: tmp.sub("Updates"))
        let apps = tmp.sub("Applications"), app = apps.appendingPathComponent("Matrix.app")
        try FakeApp.make(at: app, version: "1.0.0")
        try FakeApp.make(at: tmp.sub("new/Matrix.app"), version: "2.0.0", build: "20")
        let z = try FakeApp.zip(tmp.sub("new/Matrix.app"), to: tmp.sub("u.zip"))

        // The archive changed since it was checked: refused, nothing changed, nothing left behind.
        try FakeApp.make(at: tmp.sub("other/Matrix.app"), version: "2.0.0", build: "21")
        _ = try FakeApp.zip(tmp.sub("other/Matrix.app"), to: tmp.sub("swapped.zip"))
        #expect(throws: DownloadError.self) {
            try Installer.installArchive(tmp.sub("swapped.zip"), size: z.size, sha384: z.sha384, over: app, verify: FakeApp.versionOnly("2.0.0", "20"))
        }
        // The right archive, but the app inside is another build than promised.
        #expect(throws: CodeCheckError.self) {
            try Installer.installArchive(tmp.sub("u.zip"), size: z.size, sha384: z.sha384, over: app, verify: FakeApp.versionOnly("2.0.0", "19"))
        }
        #expect(FakeApp.version(app) == "1.0.0")
        #expect(try FileManager.default.contentsOfDirectory(atPath: apps.path) == ["Matrix.app"])

        try Installer.backup(app: app, paths: paths, verify: FakeApp.versionOnly("1.0.0"))
        try Installer.installArchive(tmp.sub("u.zip"), size: z.size, sha384: z.sha384, over: app, verify: FakeApp.versionOnly("2.0.0", "20"))
        #expect(FakeApp.version(app) == "2.0.0")
        #expect(FakeApp.version(paths.previousApp) == "1.0.0")
        #expect(try FileManager.default.contentsOfDirectory(atPath: apps.path) == ["Matrix.app"])
    }

    @Test func backupMustSucceedAndReplacesTheOldOneOnlyWhenGood() throws {
        let tmp = TempDir(), paths = UpdatePaths(root: tmp.sub("Updates"))
        let app = tmp.sub("Applications/Matrix.app")
        try FakeApp.make(at: app, version: "1.0.0")
        try FakeApp.make(at: paths.previousApp, version: "0.9.0")
        struct No: Error {}
        #expect(throws: No.self) { try Installer.backup(app: app, paths: paths) { _ in throw No() } }
        #expect(FakeApp.version(paths.previousApp) == "0.9.0")
        #expect(try FileManager.default.contentsOfDirectory(atPath: paths.root.path).filter { $0.hasPrefix(".previous") }.isEmpty)
        try Installer.backup(app: app, paths: paths, verify: FakeApp.versionOnly("1.0.0"))
        #expect(FakeApp.version(paths.previousApp) == "1.0.0")
    }

    @Test func restoreIsCheckedAndAtomic() throws {
        let tmp = TempDir()
        let app = tmp.sub("Applications/Matrix.app"), backup = tmp.sub("previous/Matrix.app")
        try FakeApp.make(at: app, version: "2.0.0")
        try FakeApp.make(at: backup, version: "1.0.0")
        #expect(throws: CodeCheckError.self) { try Installer.restore(backup: backup, over: app, verify: FakeApp.versionOnly("1.0.1")) }
        #expect(FakeApp.version(app) == "2.0.0")
        try Installer.restore(backup: backup, over: app, verify: FakeApp.versionOnly("1.0.0"))
        #expect(FakeApp.version(app) == "1.0.0")
        #expect(try FileManager.default.contentsOfDirectory(atPath: app.deletingLastPathComponent().path) == ["Matrix.app"])
    }

    @Test func refusesPlacesItCannotWrite() throws {
        let tmp = TempDir()
        let locked = tmp.sub("locked"), app = locked.appendingPathComponent("Matrix.app")
        try FakeApp.make(at: app, version: "1.0.0")
        chmod(locked.path, 0o555); defer { chmod(locked.path, 0o755) }
        #expect(throws: InstallError.self) { try Installer.checkLocation(app) }
        #expect(throws: InstallError.self) { try Installer.checkLocation(URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/ABC/d/Matrix.app")) }
        #expect(throws: InstallError.self) { try Installer.checkLocation(URL(fileURLWithPath: "/System/Applications/Matrix.app")) }
    }
}

/// The helper's logic, run in-process against fake bundles (`.exec` and `.selftest` start the
/// fake executable as a child), with short timeouts.
@Suite(.serialized) struct HelperTests {
    struct Setup { let tmp: TempDir; let paths: UpdatePaths; let app: URL; let store: UpdateStore }

    /// 1.0.0 backed up and replaced by 2.0.0, whose executable is `script`; a pending record.
    private func setup(_ script: String, relaunch: Bool = true) throws -> Setup {
        let tmp = TempDir(), paths = UpdatePaths(root: tmp.sub("Updates")), store = UpdateStore(paths: paths)
        let app = tmp.sub("Applications/Matrix.app")
        try FakeApp.make(at: app, version: "1.0.0")
        try Installer.backup(app: app, paths: paths, verify: FakeApp.versionOnly("1.0.0"))
        try FakeApp.make(at: tmp.sub("new/Matrix.app"), version: "2.0.0", build: "2", script: script)
        let z = try FakeApp.zip(tmp.sub("new/Matrix.app"), to: tmp.sub("u.zip"))
        try Installer.installArchive(tmp.sub("u.zip"), size: z.size, sha384: z.sha384, over: app, verify: FakeApp.versionOnly("2.0.0", "2"))
        try store.update { $0.pending = PendingInstall(version: "2.0.0", build: 2, from: "1.0.0", fromBuild: "1", appPath: app.path, at: Date(),
                                                       requirement: "", relaunch: relaunch) }
        return Setup(tmp: tmp, paths: paths, app: app, store: store)
    }

    private func run(_ s: Setup, _ mode: RelaunchMode, timeout: Double, verify: @escaping (URL, PendingInstall) throws -> Void = { app, p in
        try CodeCheck.checkBundle(app: app, identifier: "online.able.matrix.mac", version: p.from, build: p.fromBuild)
    }) throws -> UpdateHelper.Outcome {
        // The "old process": quits a moment after the helper starts.
        let old = Process(); old.executableURL = URL(fileURLWithPath: "/bin/sleep"); old.arguments = ["0.3"]
        try old.run()
        let o = UpdateHelper.Options(pid: old.processIdentifier, app: s.app.path, version: "2.0.0", stateRoot: s.paths.root.path, relaunch: mode,
                                     timeout: timeout, grace: 2, arguments: mode == .exec ? [s.paths.healthyMarker(version: "2.0.0").path] : [])
        DispatchQueue.global().async { old.waitUntilExit() }
        return UpdateHelper.run(o, verifyBackup: verify)
    }

    @Test func keepsAHealthyUpdate() throws {
        let s = try setup("#!/bin/sh\nsleep 1\ntouch \"$1\"\nsleep 2\n")
        #expect(try run(s, .exec, timeout: 8) == .healthy)
        #expect(FakeApp.version(s.app) == "2.0.0")
        #expect(try s.store.read().pending == nil && s.store.read().failedVersions.isEmpty)
    }

    @Test func restoresWhenTheNewVersionExitsAtLaunch() throws {
        let s = try setup("#!/bin/sh\nexit 1\n")
        #expect(try run(s, .exec, timeout: 8) == .restored)
        #expect(FakeApp.version(s.app) == "1.0.0")
        let state = try s.store.read()
        #expect(state.failedVersions == ["2.0.0"] && state.pending == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.app.deletingLastPathComponent().path) == ["Matrix.app"])
    }

    @Test func restoresWhenNoHealthyMarkerArrives() throws {
        let s = try setup("#!/bin/sh\nsleep 6\n")
        #expect(try run(s, .exec, timeout: 3) == .restored)
        #expect(FakeApp.version(s.app) == "1.0.0")
    }

    @Test func doesNotRestoreABackupThatFailsItsChecks() throws {
        let s = try setup("#!/bin/sh\nexit 1\n")
        // The backup was changed after it was made: another version than the pending record names.
        try FakeApp.make(at: s.paths.previousApp, version: "0.5.0")
        guard case .notRestored = try run(s, .exec, timeout: 5) else { Issue.record("restored an unchecked backup"); return }
        #expect(FakeApp.version(s.app) == "2.0.0")
        let state = try s.store.read()
        #expect(state.failedVersions == ["2.0.0"] && state.problem != nil)
    }

    @Test func installAtQuitSelfTestPassesOrRestores() throws {
        // Install at quit: the self-test (`--update-selftest <marker>`) writes the marker.
        let good = try setup("#!/bin/sh\n[ \"$1\" = --update-selftest ] && touch \"$2\"\n", relaunch: false)
        #expect(try run(good, .selftest, timeout: 8) == .healthy)
        #expect(FakeApp.version(good.app) == "2.0.0")
        // A version that crashes at start is put back at once, without waiting for the next launch.
        let bad = try setup("#!/bin/sh\nkill -SEGV $$\n", relaunch: false)
        #expect(try run(bad, .selftest, timeout: 8) == .restored)
        #expect(FakeApp.version(bad.app) == "1.0.0")
        #expect(try bad.store.read().failedVersions == ["2.0.0"])
    }
}

/// The install transaction (`InstallJob`) with real ad-hoc signatures and an in-memory feed: the
/// feed is checked again just before the swap, and the app on disk must still be this version.
@Suite(.serialized) struct InstallJobTests {
    struct World {
        let tmp = TempDir()
        let signer = Signed()
        var paths: UpdatePaths { UpdatePaths(root: tmp.sub("Updates")) }
        var app: URL { tmp.sub("Applications/Matrix.app") }
        var feed: URL { URL(string: "https://example.invalid/update-macos.json")! }
        let archive: (size: UInt64, sha384: String)
        let release: ReleaseInfo

        init() throws {
            try FakeApp.signed(at: tmp.sub("Applications/Matrix.app"), version: "1.0.0", build: "1")
            try FakeApp.signed(at: tmp.sub("new/Matrix.app"), version: "2.0.0", build: "2")
            try FileManager.default.createDirectory(at: tmp.sub("Updates/download"), withIntermediateDirectories: true)
            archive = try FakeApp.zip(tmp.sub("new/Matrix.app"), to: tmp.sub("Updates/download/Matrix-2.0.0-macos.zip"))
            release = ReleaseInfo(version: "2.0.0", build: 2, url: "https://example.invalid/Matrix-2.0.0-macos.zip", size: archive.size,
                                  sha384: archive.sha384, minimumSystem: "26.0", rollout: 100, critical: false)
        }

        func job() throws -> InstallJob {
            InstallJob(config: UpdateConfig(feedURL: feed, publicKey: signer.pub, keyKind: .development),
                       requirement: try CodeCheck.requirement(#"identifier "online.able.matrix.mac""#), store: UpdateStore(paths: paths), appURL: app,
                       bundleIdentifier: "online.able.matrix.mac", version: "1.0.0", build: "1", fetcher: Fetcher())
        }
        var prepared: PreparedUpdate { PreparedUpdate(release: release, rollback: false, manual: false, archive: tmp.sub("Updates/download/Matrix-2.0.0-macos.zip")) }

        /// A feed offering 2.0.0 (or what `edit` makes of it).
        func serve(rollout: Int = 100, expires: String = "null", sequence: UInt64 = 100) -> (URL) throws -> Data {
            let m = Signed.manifest(version: "2.0.0", build: "2", sequence: sequence, rollout: rollout, size: archive.size, sha384: archive.sha384,
                                    url: release.url, expires: expires)
            let sig = Data(signer.sign(m).base64EncodedString().utf8)
            return { $0.absoluteString.hasSuffix(".sig") ? sig : m }
        }
    }

    @Test func installsWhenTheFeedStillOffersIt() throws {
        let w = try World()
        let note = try w.job().install(w.prepared, mode: .selftest, arguments: [], fetch: w.serve())
        #expect(note == nil)
        #expect(FakeApp.version(w.app) == "2.0.0")
        #expect(FakeApp.version(w.paths.previousApp) == "1.0.0")
        let s = try UpdateStore(paths: w.paths).read()
        #expect(s.pending?.version == "2.0.0" && s.pending?.requirement == #"identifier "online.able.matrix.mac""# && s.lastSequence[w.feed.absoluteString] == 100)
    }

    @Test func dropsAHaltedWithdrawnOrExpiredUpdate() throws {
        let w = try World()
        // Halted (rollout 0, and this was not a manual check).
        #expect(throws: InstallError.self) { try w.job().install(w.prepared, mode: .selftest, arguments: [], fetch: w.serve(rollout: 0, sequence: 200)) }
        #expect(throws: ManifestRejection.self) {
            try w.job().install(w.prepared, mode: .selftest, arguments: [], fetch: w.serve(expires: #""2020-01-01T00:00:00Z""#, sequence: 300))
        }
        // A feed that cannot be reached: not installed.
        #expect(throws: DownloadError.self) { try w.job().install(w.prepared, mode: .selftest, arguments: [], fetch: { _ in throw DownloadError.failed("offline") }) }
        // A replayed older manifest after a newer one was accepted.
        #expect(throws: ManifestRejection.self) { try w.job().install(w.prepared, mode: .selftest, arguments: [], fetch: w.serve(sequence: 150)) }
        #expect(FakeApp.version(w.app) == "1.0.0")
        #expect(!FileManager.default.fileExists(atPath: w.paths.previousApp.path))
    }

    @Test func oneInstallAtATime() throws {
        let w = try World()
        try UpdateStore(paths: w.paths).update {
            $0.pending = PendingInstall(version: "0.9.0", build: 9, from: "0.8.0", fromBuild: "8", appPath: w.app.path, at: Date(), requirement: "", relaunch: true)
        }
        #expect(throws: InstallError.self) { try w.job().install(w.prepared, mode: .selftest, arguments: [], fetch: w.serve()) }
        #expect(FakeApp.version(w.app) == "1.0.0")
    }

    @Test func dropsItWhenMatrixWasReplacedMeanwhile() throws {
        let w = try World()
        try FakeApp.signed(at: w.app, version: "3.0.0", build: "3")
        #expect(throws: InstallError.dropped("Matrix on disk is no longer version 1.0.0 (1)")) {
            try w.job().install(w.prepared, mode: .selftest, arguments: [], fetch: w.serve())
        }
        #expect(FakeApp.version(w.app) == "3.0.0")
    }

    @Test func stopsWhenTheSequenceCannotBeRecorded() throws {
        let w = try World()
        try UpdateStore(paths: w.paths).update { $0.accept(sequence: 1, feed: "x") }
        try Installer.run("/usr/bin/chflags", ["uchg", w.paths.root.path])
        defer { _ = try? Installer.run("/usr/bin/chflags", ["nouchg", w.paths.root.path]) }
        #expect(throws: StateError.self) { try w.job().install(w.prepared, mode: .selftest, arguments: [], fetch: w.serve()) }
        try Installer.run("/usr/bin/chflags", ["nouchg", w.paths.root.path])
        #expect(FakeApp.version(w.app) == "1.0.0")
    }
}

/// Real code signatures, made ad hoc on a fake app whose executable is a copy of /usr/bin/true.
@Suite struct CodeSignatureTests {
    @Test func requirementAndTampering() throws {
        let tmp = TempDir()
        let app = tmp.sub("Signed.app")
        try FakeApp.signed(at: app, version: "1.0.0")
        try CodeCheck.validate(app: app, requirement: try CodeCheck.requirement(#"identifier "online.able.matrix.mac""#))
        #expect(throws: CodeCheckError.self) { try CodeCheck.validate(app: app, requirement: try CodeCheck.requirement(#"identifier "dev.other""#)) }
        #expect(throws: CodeCheckError.self) {
            try CodeCheck.validate(app: app, requirement: try CodeCheck.requirement(#"identifier "online.able.matrix.mac" and anchor apple generic"#))
        }
        try Data("changed".utf8).write(to: app.appendingPathComponent("Contents/Resources-added"))
        #expect(throws: CodeCheckError.self) { try CodeCheck.validate(app: app, requirement: try CodeCheck.requirement(#"identifier "online.able.matrix.mac""#)) }
    }

    @Test func bundleIdentityMustMatch() throws {
        let tmp = TempDir()
        let app = tmp.sub("A.app")
        try FakeApp.make(at: app, version: "1.2.3", build: "45")
        try CodeCheck.checkBundle(app: app, identifier: "online.able.matrix.mac", version: "1.2.3", build: "45")
        #expect(throws: CodeCheckError.self) { try CodeCheck.checkBundle(app: app, identifier: "online.able.matrix.mac", version: "1.2.4", build: "45") }
        #expect(throws: CodeCheckError.self) { try CodeCheck.checkBundle(app: app, identifier: "online.able.matrix.mac", version: "1.2.3", build: "46") }
        #expect(throws: CodeCheckError.self) { try CodeCheck.checkBundle(app: app, identifier: "dev.other", version: "1.2.3", build: "45") }
    }
}

@Suite struct ServiceCopyTests {
    static func copy(_ path: String, _ v: String, _ b: UInt64 = 1) -> AppCopy { AppCopy(path: path, version: Version(v)!, build: b) }
    static let main = "/Applications/Matrix.app"
    static let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Matrix.app").path
    func act(_ mine: AppCopy, _ path: String, _ there: AppCopy?, _ running: (String, String)? = nil, alive: Bool = true) -> ServiceCopy.Action {
        ServiceCopy.action(mine: mine, service: (path, there), running: running.map { (version: $0.0, build: $0.1) }, alive: alive)
    }

    @Test func theServiceIsKnownByItsArguments() throws {
        func windowless(_ args: [String]) throws -> (Bool, [String]) {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "read x", "Matrix"] + args; p.standardInput = Pipe()
            try p.run(); defer { p.terminate() }
            usleep(100_000)
            return (MatrixProcess.windowless(p.processIdentifier), MatrixProcess.arguments(of: p.processIdentifier))
        }
        let (service, all) = try windowless(["--serve", "", "--host", "a b"])
        #expect(service && Array(all.suffix(4)) == ["--serve", "", "--host", "a b"], "\(all)")
        #expect(try windowless([UpdateHelper.flag, "{}"]).0)
        #expect(try !windowless(["--tray"]).0 && !windowless([]).0)
        #expect(MatrixProcess.arguments(of: 99_999_999).isEmpty)
    }

    @Test func aNewerCopyTakesTheServiceOver() {
        // Matrix 0.1.0 dragged to /Applications, with the service on 0.1 in ~/Applications.
        #expect(act(Self.copy(Self.main, "0.1.0", 8), Self.home, Self.copy(Self.home, "0.1", 1)) == .takeOver)
        #expect(act(Self.copy(Self.main, "0.2.0"), Self.home, nil) == .takeOver)                    // its copy is gone
        #expect(act(Self.copy(Self.home, "0.1.0", 8), Self.main, Self.copy(Self.main, "0.2.0", 9)) == .handOver(Self.main))
        #expect(act(Self.copy(Self.main, "0.2.0"), Self.home, Self.copy(Self.home, "0.2.0")) == .nothing)
    }
    @Test func aServiceFromBeforeTheAppWasReplacedIsRestarted() {
        let mine = Self.copy(Self.main, "0.2.0", 9)
        #expect(act(mine, Self.main, mine, ("0.1.0", "8")) == .restart)
        #expect(act(mine, Self.main, mine, nil) == .restart)                                        // too old to say
        #expect(act(mine, Self.main, mine, ("0.2.0", "9")) == .nothing)
        #expect(act(mine, Self.main, mine, nil, alive: false) == .nothing)
    }
    @Test func aBuildBeingTriedOutLeavesTheServiceAlone() {
        #expect(act(Self.copy("/tmp/dist/Matrix.app", "9.0"), Self.home, Self.copy(Self.home, "0.1")) == .nothing)
        #expect(act(Self.copy("/Volumes/Matrix/Matrix.app", "9.0"), Self.home, nil) == .nothing)
    }
    @Test func onlyAWholeReplacementCounts() {
        let old = Self.copy(Self.main, "0.1.0", 8), new = Self.copy(Self.main, "0.2.0", 9)
        var r = ReplacedApp(started: old)
        #expect(!r.look(now: old) { true })
        #expect(!r.look(now: new) { true })                 // it may still be being copied
        #expect(!r.look(now: new) { false })                // and is not whole
        #expect(r.look(now: new) { true })
        #expect(!r.look(now: nil) { true })                 // removed: carry on
        #expect(!r.look(now: new) { true })
    }
    @Test func anAgentIsPointedElsewhereAndOtherwiseKept() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".plist")
        defer { try? FileManager.default.removeItem(at: f) }
        let before: [String: Any] = ["Label": "x", "KeepAlive": true, "ProgramArguments": [Self.home + "/Contents/MacOS/Matrix", "--serve", "--host", "a.local"]]
        try PropertyListSerialization.data(fromPropertyList: before, format: .xml, options: 0).write(to: f)
        #expect(ServiceCopy.app(ofAgent: f) == Self.home)
        try ServiceCopy.point(agent: f, at: Self.copy(Self.main, "1.0"))
        let after = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: f), format: nil) as? [String: Any])
        #expect(after["ProgramArguments"] as? [String] == [Self.main + "/Contents/MacOS/Matrix", "--serve", "--host", "a.local"])
        #expect(after["KeepAlive"] as? Bool == true && after["Label"] as? String == "x")
    }
}

/// Moving from `dev.matrix` (0.1.4 and before).
@Suite struct EarlierIdentifierTests {
    private func folder() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("jobs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); return d
    }
    private func set(_ d: [String: Any], _ f: URL) throws { try PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0).write(to: f) }
    private func get(_ f: URL) throws -> [String: Any]? { try PropertyListSerialization.propertyList(from: Data(contentsOf: f), format: nil) as? [String: Any] }

    @Test func bothAreMatrixAndNothingElseIs() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        for (id, known) in [("dev.matrix", true), ("online.able.matrix.mac", true), ("online.able.matrix", false), ("dev.matrix.spike", false)] {
            let app = dir.appendingPathComponent(id + ".app"); try FakeApp.make(at: app, version: "0.1.4", identifier: id)
            #expect((AppCopy(at: app) != nil) == known, "\(id)")
        }
    }

    @Test func aJobMovesToItsNewLabel() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let job = MatrixJob("server", folder: dir, pause: 100), old = dir.appendingPathComponent("dev.matrix.server.plist")
        #expect(!job.isOld && job.current == "online.able.matrix.mac.server")                  // not set up at all
        try set(["Label": "dev.matrix.server", "KeepAlive": true, "ProgramArguments": ["/a", "--serve"]], old)
        #expect(job.isOld && job.current == "dev.matrix.server" && job.agent.lastPathComponent == old.lastPathComponent)
        var ran = [[String]]()
        #expect(try job.move { ran.append($0); return true })
        #expect(ran.map { $0[0] } == ["bootout", "bootstrap"] && ran[0][1].hasSuffix("/dev.matrix.server") && ran[1][2].hasSuffix("/online.able.matrix.mac.server.plist"))
        #expect(!job.isOld && !FileManager.default.fileExists(atPath: old.path))
        let now = try #require(try get(job.agent))
        #expect(now["Label"] as? String == job.label && now["KeepAlive"] as? Bool == true && now["ProgramArguments"] as? [String] == ["/a", "--serve"])
        #expect(try job.move { _ in Issue.record("moved twice"); return false })
    }

    @Test func aJobThatCannotStartUnderItsNewLabelIsPutBack() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let job = MatrixJob("server", folder: dir, pause: 100), old = dir.appendingPathComponent("dev.matrix.server.plist")
        try set(["Label": "dev.matrix.server", "ProgramArguments": ["/a"]], old)
        var last = [String]()
        #expect(try !job.move { last = $0; return $0[0] == "bootstrap" && $0[2].hasSuffix("dev.matrix.server.plist") })
        #expect(last[2].hasSuffix("/dev.matrix.server.plist") && job.isOld)
        #expect(try get(old)?["Label"] as? String == "dev.matrix.server")
    }

    @Test func theMenuBarJobRenamesItselfWithoutBeingStopped() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let job = MatrixJob("tray", folder: dir)
        try set(["Label": "dev.matrix.tray", "ProgramArguments": ["/a", "--tray"]], dir.appendingPathComponent("dev.matrix.tray.plist"))
        #expect(try job.move(launchctl: nil) && !job.isOld && job.agent.lastPathComponent == "online.able.matrix.mac.tray.plist")
    }

    @Test func turnedOffItStaysOffUntilTurnedOn() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let agents = dir.appendingPathComponent("agents"); try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        for label in ["online.able.matrix.mac.server", "dev.matrix.server"] {
            let job = MatrixJob("server", folder: agents, state: dir, pause: 100)
            try set(["Label": label, "KeepAlive": true, "ProgramArguments": ["/old/Matrix.app/Contents/MacOS/Matrix", "--serve", "--host", "a b"]], agents.appendingPathComponent(label + ".plist"))
            var loaded: Set = [label]               // the second time with the file of the first still there
            func launchctl(_ a: [String]) -> Bool {
                switch a[0] {
                case "bootout": return loaded.remove(String(a[1].split(separator: "/").last!)) != nil
                case "print": return loaded.contains(String(a[1].split(separator: "/").last!))
                default: loaded.insert(URL(fileURLWithPath: a[2]).deletingPathExtension().lastPathComponent); return true
                }
            }
            #expect(!job.isOff)
            #expect(try job.turnOff(launchctl: launchctl) && job.isOff && loaded.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: agents.path).isEmpty)          // nothing for launchd at login
            #expect(ServiceCopy.app(ofAgent: job.agent) == nil && !job.isOld)                           // nor for a Matrix that is opened
            #expect(try job.turnOff { _ in Issue.record("turned off twice"); return false })
            #expect(try job.turnOn(running: AppCopy(path: "/Applications/Matrix.app", version: Version("1.0")!, build: 1), launchctl: launchctl))
            #expect(!job.isOff && loaded == ["online.able.matrix.mac.server"] && !FileManager.default.fileExists(atPath: job.parked.path))
            let now = try #require(try get(job.agent))
            #expect(now["ProgramArguments"] as? [String] == ["/Applications/Matrix.app/Contents/MacOS/Matrix", "--serve", "--host", "a b"])
            #expect(now["Label"] as? String == job.label && now["KeepAlive"] as? Bool == true)
        }
    }

    @Test func whatCannotBeSwitchedIsLeftAsItWas() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let agents = dir.appendingPathComponent("agents"); try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let job = MatrixJob("server", folder: agents, state: dir, pause: 100)
        try set(["Label": job.label, "ProgramArguments": ["/a"]], job.agent)
        #expect(try !job.turnOff { $0[0] == "print" } && !job.isOff && FileManager.default.fileExists(atPath: job.agent.path))
        #expect(try job.turnOff { _ in false } && job.isOff)                                              // it was not running
        #expect(try !job.turnOn(running: nil) { _ in false } && job.isOff)
    }

    @Test func settingsComeAlongOnce() {
        let name = "matrix-adopt-\(UUID().uuidString)", d = UserDefaults(suiteName: name)!; defer { d.removePersistentDomain(forName: name) }
        d.set("mine", forKey: "Kept")
        MatrixID.adoptPreferences(into: d, from: ["Frame": "1 2 3 4", "Kept": "old"])
        #expect(d.string(forKey: "Frame") == "1 2 3 4" && d.string(forKey: "Kept") == "mine")
        d.removeObject(forKey: "Frame")
        MatrixID.adoptPreferences(into: d, from: ["Frame": "again"])
        #expect(d.string(forKey: "Frame") == nil)
    }
}

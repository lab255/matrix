import Foundation
import CryptoKit

/// A release version, `X.Y.Z` (one or more numeric parts), compared part by part as numbers
/// (`1.10.0 > 1.9.9`). A missing part counts as 0, so `1.2 == 1.2.0`. OS versions compare the same way.
public struct Version: Comparable, CustomStringConvertible, Sendable {
    public let parts: [UInt64]
    public let text: String

    /// One or more dot-separated decimal numbers, nothing else: no signs, suffixes or surrounding spaces.
    public init?(_ text: String) {
        let t = text
        let pieces = t.split(separator: ".", omittingEmptySubsequences: false)
        guard !pieces.isEmpty else { return nil }
        var parts = [UInt64]()
        for p in pieces {
            guard !p.isEmpty, p.allSatisfy({ $0.isASCII && $0.isNumber }), let n = UInt64(p) else { return nil }
            parts.append(n)
        }
        self.parts = parts; self.text = t
    }

    public var description: String { text }
    private static func padded(_ a: Version, _ b: Version) -> ([UInt64], [UInt64]) {
        let n = max(a.parts.count, b.parts.count)
        return (a.parts + Array(repeating: 0, count: n - a.parts.count), b.parts + Array(repeating: 0, count: n - b.parts.count))
    }
    public static func == (a: Version, b: Version) -> Bool { let (x, y) = padded(a, b); return x == y }
    public static func < (a: Version, b: Version) -> Bool { let (x, y) = padded(a, b); return x.lexicographicallyPrecedes(y) }
}

/// One release a manifest offers: `release`, or `previous` (where a staged rollout has not reached
/// this installation yet).
public struct ReleaseInfo: Codable, Equatable, Sendable {
    public var version: String
    public var build: UInt64
    public var url: String
    public var size: UInt64
    public var sha384: String
    public var minimumSystem: String?
    public var notes: String?
    /// Percentage of installations offered this release, 0…100. Absent means 100.
    public var rollout: Int?
    public var critical: Bool?

    public init(version: String, build: UInt64, url: String, size: UInt64, sha384: String, minimumSystem: String? = nil,
                notes: String? = nil, rollout: Int? = nil, critical: Bool? = nil) {
        self.version = version; self.build = build; self.url = url; self.size = size; self.sha384 = sha384
        self.minimumSystem = minimumSystem; self.notes = notes; self.rollout = rollout; self.critical = critical
    }

    public var isCritical: Bool { critical ?? false }
}

/// The signed update manifest, format 1 (see the release specification). Unknown fields are ignored.
/// Required: `format`, `product`, `platform`, `channel`, `sequence`, `published`, `release`; in a
/// release `version`, `build`, `url`, `size` (> 0) and `sha384`. The rest may be absent or null.
public struct Manifest: Codable, Equatable, Sendable {
    public var format: Int
    public var product: String
    public var platform: String
    public var channel: String
    public var sequence: UInt64
    public var published: String
    public var expires: String?
    public var release: ReleaseInfo
    public var previous: ReleaseInfo?
    public var revoked: [String]?
}

/// Why a manifest was not accepted. Every case is an error, not "no update".
public struct ManifestRejection: Error, Equatable, CustomStringConvertible, Sendable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
    public var description: String { reason }
}

/// The outcome of the decision procedure for an accepted manifest.
public enum UpdateDecision: Equatable, Sendable {
    /// Install `release`. `rollback`: it is lower than the installed version, which the feed revoked.
    case update(ReleaseInfo, rollback: Bool)
    case none(reason: String)
}

public enum UpdateSignature {
    /// The FIPS 204 context string every manifest signature is made with.
    public static let context = Data("matrix-update/1".utf8)
    public static let signatureLength = 4627
    public static let publicKeyLength = 2592

    /// A `.sig` file: base64 of the signature, optionally followed by a newline.
    public static func decode(sigFile: Data) -> Data? {
        guard let text = String(data: sigFile, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sig = Data(base64Encoded: trimmed), sig.count == signatureLength else { return nil }
        return sig
    }

    /// A public key as kept in Info.plist and the key files: base64 of the 2592-byte encoding.
    public static func publicKey(base64: String) -> MLDSA87.PublicKey? {
        guard let raw = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)), raw.count == publicKeyLength else { return nil }
        return try? MLDSA87.PublicKey(rawRepresentation: raw)
    }

    public static func isValid(_ signature: Data, for manifest: Data, key: MLDSA87.PublicKey) -> Bool {
        key.isValidSignature(signature, for: manifest, context: context)
    }
}

/// Everything the decision depends on besides the manifest itself.
public struct DecisionContext: Sendable {
    public var platform: String
    public var channel: String
    public var installed: String
    /// 16 random bytes per installation, as 32 lowercase hex characters.
    public var installId: String
    /// The person asked: the rollout percentage does not apply.
    public var manual: Bool
    public var lastSequence: UInt64
    public var now: Date
    /// The running OS version; nil skips the `minimumSystem` check. A malformed one is an error.
    public var system: String?

    public init(platform: String = "macos", channel: String = "stable", installed: String, installId: String, manual: Bool,
                lastSequence: UInt64, now: Date = Date(), system: String?) {
        self.platform = platform; self.channel = channel; self.installed = installed; self.installId = installId
        self.manual = manual; self.lastSequence = lastSequence; self.now = now; self.system = system
    }
}

/// The decision procedure of the release specification, as a pure function. Shared vectors
/// (`update/vectors/v1.json`) check that it agrees with the Rust implementation.
public enum UpdatePolicy {
    /// Step 1: the signature, then the fields every client checks. Returns the parsed manifest.
    public static func accept(manifest bytes: Data, signature: Data, key: MLDSA87.PublicKey, context c: DecisionContext) throws -> Manifest {
        guard UpdateSignature.isValid(signature, for: bytes, key: key) else { throw ManifestRejection("bad signature") }
        // The format first: a later format may not have the shape below at all.
        struct Head: Decodable { var format: Int? }
        guard let head = try? JSONDecoder().decode(Head.self, from: bytes) else { throw ManifestRejection("not a JSON object") }
        guard head.format == 1 else { throw ManifestRejection("unsupported format \(head.format.map(String.init) ?? "missing")") }
        let m: Manifest
        do { m = try JSONDecoder().decode(Manifest.self, from: bytes) } catch { throw ManifestRejection("malformed manifest: \(error)") }
        guard m.product == "matrix" else { throw ManifestRejection("product is \(m.product)") }
        guard m.platform == c.platform else { throw ManifestRejection("platform is \(m.platform), not \(c.platform)") }
        guard m.channel == c.channel else { throw ManifestRejection("channel is \(m.channel), not \(c.channel)") }
        guard m.sequence >= c.lastSequence else { throw ManifestRejection("stale manifest (sequence \(m.sequence) < \(c.lastSequence))") }
        if let e = m.expires {
            guard let date = parseRFC3339(e) else { throw ManifestRejection("unreadable expiry \(e)") }
            guard c.now <= date else { throw ManifestRejection("expired at \(e)") }
        }
        for r in [m.release] + (m.previous.map { [$0] } ?? []) {
            guard Version(r.version) != nil else { throw ManifestRejection("unreadable version \(r.version)") }
            guard r.sha384.count == 96, r.sha384.allSatisfy(\.isHexDigit), r.sha384.allSatisfy(\.isASCII) else { throw ManifestRejection("bad sha384 for \(r.version)") }
            guard r.size > 0 else { throw ManifestRejection("bad size for \(r.version)") }
            if let rollout = r.rollout, !(0...100).contains(rollout) { throw ManifestRejection("bad rollout \(rollout) for \(r.version)") }
            if let min = r.minimumSystem, Version(min) == nil { throw ManifestRejection("unreadable minimumSystem \(min)") }
        }
        for v in m.revoked ?? [] where Version(v) == nil { throw ManifestRejection("unreadable revoked version \(v)") }
        return m
    }

    /// Steps 2 to 5, for a manifest that `accept` let through.
    public static func choose(_ m: Manifest, context c: DecisionContext) throws -> UpdateDecision {
        guard UpdateState.isValidInstallId(c.installId) else { throw ManifestRejection("invalid install id") }
        guard let installed = Version(c.installed) else { throw ManifestRejection("unreadable installed version \(c.installed)") }
        var system: Version?
        if let s = c.system {
            guard let v = Version(s) else { throw ManifestRejection("unreadable system version \(s)") }
            system = v
        }
        var candidate: ReleaseInfo? = m.release
        let rollout = m.release.rollout ?? 100
        if rollout < 100 && !c.manual && bucket(installId: c.installId, version: m.release.version) >= UInt64(max(0, rollout)) {
            candidate = m.previous
        }
        guard let candidate, let version = Version(candidate.version) else { return .none(reason: "not in this rollout yet") }
        // No minimum, or no OS version given: no check.
        if let min = candidate.minimumSystem.flatMap(Version.init), let system, min > system {
            return .none(reason: "system too old")
        }
        if version > installed { return .update(candidate, rollback: false) }
        let revoked = (m.revoked ?? []).compactMap(Version.init)
        if revoked.contains(installed) && version != installed { return .update(candidate, rollback: true) }
        return .none(reason: "up to date")
    }

    /// The whole procedure: accept, then choose.
    public static func decide(manifest bytes: Data, signature: Data, key: MLDSA87.PublicKey, context c: DecisionContext) throws -> (Manifest, UpdateDecision) {
        let m = try accept(manifest: bytes, signature: signature, key: key, context: c)
        return (m, try choose(m, context: c))
    }

    /// The installation's place in a staged rollout of `version`, 0…99:
    /// first 8 bytes (big-endian) of SHA-384(installId ‖ 0x00 ‖ version), mod 100.
    public static func bucket(installId: String, version: String) -> UInt64 {
        var input = Data(installId.utf8); input.append(0); input.append(contentsOf: Data(version.utf8))
        let digest = Array(SHA384.hash(data: input))
        let n = digest.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return n % 100
    }

    static func parseRFC3339(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }
}

extension Data {
    init?(hexString hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data(capacity: hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(b); i = j
        }
        self = out
    }
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

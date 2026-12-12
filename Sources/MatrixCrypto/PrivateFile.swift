import Foundation
import CryptoKit

/// Files that hold keys or say who is trusted (identity keys, paired clients, saved servers, logs
/// with pairing links): readable by their owner alone from the moment they exist.
public enum PrivateFile {
    /// Create `directory` if needed, for its owner only. One that already exists is tightened to the same.
    public static func prepare(directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    /// Replace `url` with `data`, atomically and with mode 0600. Unlike writing and then changing
    /// the mode, the data is never on disk under wider permissions.
    public static func write(_ data: Data, to url: URL) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(tmp.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            unlink(tmp.path)
            throw error
        }
    }

    /// Make an existing file private (for one written by an older version). Missing files are fine.
    public static func tighten(_ url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// A relay names each server's room after its public key, so a client that knows the key can find
/// the server and the relay learns nothing it could use to impersonate it.
public enum RelayRoom {
    public static func name(serverKey: Data) -> String {
        SHA256.hash(data: serverKey).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

extension RelayRoom {
    /// What a server sends with each connection it parks at a relay, to prove that it holds the key
    /// its room is named after (relay/host-proof.mjs checks it): headers for the WebSocket upgrade.
    /// `relayHost` is the relay's host name as in the address the server dials; the proof is only
    /// good for that relay and room, and for ten minutes either side of `time`.
    public static func hostProofHeaders(identity: DeviceIdentity, relayHost: String, time: Date = Date()) throws -> [(String, String)] {
        let seconds = String(Int(time.timeIntervalSince1970))
        let host = bareHost(relayHost)
        let room = name(serverKey: identity.keyID)
        let signed = Data("matrix-relay-host-v1\n\(host)\n\(room)\n\(seconds)".utf8)
        let signature = try identity.sign(signed, context: hostProofContext)
        return [("Matrix-Host-Key", identity.publicKey.base64EncodedString()),
                ("Matrix-Host-Proof", "\(seconds).\(signature.base64EncodedString())")]
    }

    static let hostProofContext = Data("Matrix relay host".utf8)

    /// A host name without IPv6 brackets, lower case, as both sides sign it.
    static func bareHost(_ host: String) -> String {
        var h = host.lowercased()
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        return h
    }
}

extension DeviceIdentity {
    public enum LoadError: Error, CustomStringConvertible {
        case unreadable(String, Error)
        case unrecognised(String)
        public var description: String {
            switch self {
            case .unreadable(let p, let e): return "cannot read the identity key \(p): \(e.localizedDescription)"
            case .unrecognised(let p): return "\(p) is not a Matrix identity key; move it aside to make a new one (every paired device then pairs again)"
            }
        }
    }

    /// Reads the identity kept at `url`, or makes one if there is none. A generation-1 key (32 raw
    /// bytes, X25519) is kept beside it as `<name>.gen1` and replaced. Anything else that cannot be
    /// read is an error, never a reason to quietly become a different device: that would unpair it
    /// from everything, and could hide a disk or permission fault.
    public static func loadOrCreate(at url: URL, prepare: () throws -> Void = {}) throws -> DeviceIdentity {
        let raw: Data
        do { raw = try Data(contentsOf: url) } catch let e as CocoaError where e.code == .fileReadNoSuchFile {
            try prepare()
            let id = DeviceIdentity.generate()
            try PrivateFile.write(id.fileRepresentation, to: url)
            return id
        } catch { throw LoadError.unreadable(url.path, error) }
        if let id = DeviceIdentity(fileRepresentation: raw) { PrivateFile.tighten(url); return id }
        guard raw.count == 32 else { throw LoadError.unrecognised(url.path) }
        try PrivateFile.write(raw, to: url.appendingPathExtension("gen1"))
        let id = DeviceIdentity.generate()
        try PrivateFile.write(id.fileRepresentation, to: url)
        return id
    }
}

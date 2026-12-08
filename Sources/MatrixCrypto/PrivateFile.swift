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

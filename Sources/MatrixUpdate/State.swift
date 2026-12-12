import Foundation
import Security

/// Where the updater keeps its things: `~/Library/Application Support/Matrix/Updates`, for this
/// user only. The downloaded archive, the previous bundle (`previous/Matrix.app`), the helper's log,
/// the markers it waits for, `state.json` and its lock.
public struct UpdatePaths: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }
    public static var standard: UpdatePaths {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return UpdatePaths(root: support.appendingPathComponent("Matrix/Updates"))
    }
    public var state: URL { root.appendingPathComponent("state.json") }
    public var lock: URL { root.appendingPathComponent("state.lock") }
    public var downloads: URL { root.appendingPathComponent("download") }
    public var previous: URL { root.appendingPathComponent("previous") }
    public var previousApp: URL { previous.appendingPathComponent("Matrix.app") }
    public var helperLog: URL { root.appendingPathComponent("helper.log") }
    /// One line per version the helper had to roll back; merged into the state under the lock.
    public var failedList: URL { root.appendingPathComponent("failed-versions") }
    public func healthyMarker(version: String) -> URL { root.appendingPathComponent("healthy-\(version)") }

    /// Create the directory (0700), and tighten it if it exists.
    public func prepare() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    }
}

/// An install that has been swapped in and not yet confirmed by the new version. The helper (the
/// previous version's own code) watches for that confirmation and restores the previous bundle
/// if it does not come.
public struct PendingInstall: Codable, Equatable, Sendable {
    public var version: String
    public var build: UInt64
    /// The version (and build) that was replaced, kept in `previous/Matrix.app`.
    public var from: String
    public var fromBuild: String
    public var appPath: String
    public var at: Date
    public var rollback: Bool?
    /// The designated requirement of the replaced bundle, recorded when it was backed up: a
    /// restore checks the backup against it.
    public var requirement: String
    /// The new version is started by the helper now (`relaunch`), or by the person later (`quit`).
    public var relaunch: Bool
}

public enum StateError: Error, CustomStringConvertible, Equatable {
    case unreadable(String)
    case unsaved(String)
    public var description: String {
        switch self {
        case .unreadable(let why): return "the update state cannot be read (\(why)); fix or remove it to update again"
        case .unsaved(let why): return "the update state cannot be saved (\(why))"
        }
    }
}

/// What the updater remembers between launches (`state.json`, mode 0600).
public struct UpdateState: Codable, Equatable, Sendable {
    /// 16 random bytes, lowercase hex: this installation's place in staged rollouts.
    public var installId: String
    /// The highest manifest sequence accepted, per feed URL. Only ever raised.
    public var lastSequence: [String: UInt64] = [:]
    public var lastCheck: Date?
    /// Versions that failed to start (or to install) here: not tried again automatically.
    public var failedVersions: [String] = []
    public var pending: PendingInstall?
    /// Settings > Updates: check and download by themselves.
    public var automatic: Bool = true
    /// Something the helper could not do (a backup that failed its checks), for the person.
    public var problem: String?

    public init(installId: String = UpdateState.newInstallId()) { self.installId = installId }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // What protects against replays is strict: a damaged sequence record is an error, never a reset.
        installId = try c.decode(String.self, forKey: .installId)
        guard UpdateState.isValidInstallId(installId) else {
            throw DecodingError.dataCorruptedError(forKey: .installId, in: c, debugDescription: "not 32 lowercase hex characters")
        }
        lastSequence = try c.decodeIfPresent([String: UInt64].self, forKey: .lastSequence) ?? [:]
        lastCheck = (try? c.decodeIfPresent(Date.self, forKey: .lastCheck)) ?? nil
        failedVersions = ((try? c.decodeIfPresent([String].self, forKey: .failedVersions)) ?? nil) ?? []
        pending = (try? c.decodeIfPresent(PendingInstall.self, forKey: .pending)) ?? nil
        automatic = ((try? c.decodeIfPresent(Bool.self, forKey: .automatic)) ?? nil) ?? true
        problem = (try? c.decodeIfPresent(String.self, forKey: .problem)) ?? nil
    }

    public static func newInstallId() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            var g = SystemRandomNumberGenerator()
            bytes = bytes.map { _ in UInt8.random(in: 0...255, using: &g) }
        }
        return Data(bytes).hexString
    }
    static func isValidInstallId(_ s: String) -> Bool {
        s.count == 32 && s.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// Raise (never lower) the accepted sequence for `feed`.
    public mutating func accept(sequence: UInt64, feed: String) {
        lastSequence[feed] = max(lastSequence[feed] ?? 0, sequence)
    }

    /// The saved state; a fresh one (new install id) only if there is no file yet. A file that
    /// exists but cannot be read or decoded is an error. Versions the helper rolled back are merged in.
    public static func load(_ paths: UpdatePaths) throws -> UpdateState {
        var s: UpdateState
        if FileManager.default.fileExists(atPath: paths.state.path) {
            let data: Data
            do { data = try Data(contentsOf: paths.state) } catch { throw StateError.unreadable("\(paths.state.path): \(error.localizedDescription)") }
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            do { s = try dec.decode(UpdateState.self, from: data) } catch { throw StateError.unreadable("\(paths.state.path): \(error)") }
        } else {
            s = UpdateState()
        }
        if let text = try? String(contentsOf: paths.failedList, encoding: .utf8) {
            for v in text.split(whereSeparator: \.isNewline).map(String.init) where Version(v) != nil {
                if !s.failedVersions.contains(v) { s.failedVersions.append(v) }
                if s.pending?.version == v { s.pending = nil }
            }
        }
        return s
    }

    func save(_ paths: UpdatePaths) throws {
        do {
            try paths.prepare()
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try writePrivately(try enc.encode(self), to: paths.state)
        } catch {
            throw StateError.unsaved("\(error)")
        }
        // Merged above; the list is only a hand-over from the helper.
        try? FileManager.default.removeItem(at: paths.failedList)
    }
}

/// The state file, shared by every Matrix process of this user (viewer, menu bar, helper). Each
/// change reads the file afresh and saves it under an exclusive lock, so no process can save an
/// older snapshot over a newer one, and the accepted sequence can only go up.
public struct UpdateStore: Sendable {
    public let paths: UpdatePaths
    public init(paths: UpdatePaths) { self.paths = paths }

    /// Run `body` on the current state and save what it leaves, all under the lock. A failure to
    /// read or save is thrown; then nothing was saved.
    @discardableResult
    public func update<T>(_ body: (inout UpdateState) throws -> T) throws -> T {
        try locked {
            var s = try UpdateState.load(paths)
            let result = try body(&s)
            try s.save(paths)
            return result
        }
    }

    /// The current state (read under the lock).
    public func read() throws -> UpdateState { try locked { try UpdateState.load(paths) } }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        do { try paths.prepare() } catch { throw StateError.unsaved("\(error)") }
        let fd = open(paths.lock.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StateError.unsaved("cannot open \(paths.lock.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw StateError.unsaved("cannot lock \(paths.lock.path): \(String(cString: strerror(errno)))") }
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}

/// Replace `url` with `data` atomically, never on disk with wider permissions than 0600, and
/// flushed before the rename.
func writePrivately(_ data: Data, to url: URL) throws {
    let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    do {
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(tmp.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    } catch {
        unlink(tmp.path)
        throw error
    }
}

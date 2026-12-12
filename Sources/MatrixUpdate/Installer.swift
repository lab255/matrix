import Foundation

public enum InstallError: Error, CustomStringConvertible, Equatable {
    /// Matrix cannot replace itself where it is; the reason, for the person.
    case cannotReplace(String)
    /// The prepared update is no longer the one to install (withdrawn, expired, superseded, or
    /// Matrix itself was replaced meanwhile). It has been dropped.
    case dropped(String)
    case failed(String)

    public var description: String {
        switch self {
        case .cannotReplace(let why):
            return "Matrix cannot update itself where it is: \(why). Download the installer and install this version from it."
        case .dropped(let why): return "the update was not installed: \(why)"
        case .failed(let why): return why
        }
    }
}

/// How the app comes back after the swap.
public enum RelaunchMode: String, Codable, Sendable {
    /// `open` the app, as the Finder would.
    case open
    /// Start the menu bar job again (`launchctl kickstart`), for the login item that updated itself.
    case tray
    /// Run the executable directly. For tests: a bundle that is not an app LaunchServices knows.
    case exec
    /// Installed at quit: run the new version's self-test (`--update-selftest`) as a child, then
    /// leave it for the person to open.
    case selftest
}

/// Replacing the app bundle. Every bundle that is put in place (the update, or the previous
/// version on a restore) is first assembled in a private directory made next to the app (same
/// volume, created exclusively, mode 0700), checked there, and then exchanged with the installed
/// one in a single `renamex_np(RENAME_SWAP)`: at every moment the app's path holds a complete app.
public enum Installer {
    public static let serverLabel = "dev.matrix.server"
    public static let trayLabel = "dev.matrix.tray"

    /// Refuse places where replacing the bundle cannot work without a privileged helper (which
    /// this version does not have): a translocated copy, a read-only volume, a folder we cannot write.
    public static func checkLocation(_ app: URL) throws {
        let path = app.standardizedFileURL.path
        if path.contains("/AppTranslocation/") {
            throw InstallError.cannotReplace("macOS is running it from a temporary read-only location (move Matrix to Applications first)")
        }
        let values = try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey])
        if values?.volumeIsReadOnly == true { throw InstallError.cannotReplace("it is on a read-only volume") }
        let parent = app.deletingLastPathComponent()
        if access(parent.path, W_OK) != 0 { throw InstallError.cannotReplace("this user cannot write to \(parent.path)") }
    }

    /// A new directory `parent/<prefix>XXXXXX`, created exclusively with mode 0700 (mkdtemp).
    public static func privateDirectory(in parent: URL, prefix: String) throws -> URL {
        var template = Array(parent.appendingPathComponent(prefix + "XXXXXX").path.utf8CString)
        guard let made = mkdtemp(&template) else {
            throw InstallError.failed("cannot create a private directory in \(parent.path): \(String(cString: strerror(errno)))")
        }
        let url = URL(fileURLWithPath: String(cString: made))
        chmod(url.path, 0o700)
        return url
    }

    /// Exchange `replacement` (a complete, checked bundle) with `app`, atomically. Afterwards
    /// `replacement`'s path holds what was at `app`.
    static func exchange(_ replacement: URL, with app: URL) throws {
        guard renamex_np(replacement.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            throw InstallError.failed("could not put the new bundle in place: \(String(cString: strerror(errno)))")
        }
    }

    /// Keep a verified copy of the installed app as `paths.previousApp`. The copy is made and
    /// checked in a private directory first; only then does it replace an older backup. Throws
    /// (and leaves any older backup) if anything fails: the caller must not swap then.
    public static func backup(app: URL, paths: UpdatePaths, verify: (URL) throws -> Void) throws {
        try paths.prepare()
        let fm = FileManager.default
        let dir = try privateDirectory(in: paths.root, prefix: ".previous-")
        do {
            let copy = dir.appendingPathComponent("Matrix.app")
            try run("/usr/bin/ditto", [app.path, copy.path])
            try verify(copy)
            if fm.fileExists(atPath: paths.previous.path) {
                try exchange(dir, with: paths.previous)              // dir now holds the older backup
                try? fm.removeItem(at: dir)
            } else {
                guard rename(dir.path, paths.previous.path) == 0 else { throw InstallError.failed("cannot keep the previous version: \(String(cString: strerror(errno)))") }
            }
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    /// Put the app from a verified update archive in place of `app`. `archive` is copied into a
    /// private directory next to the app through one descriptor and its size and SHA-384 checked
    /// on the way; that copy is what is inspected, expanded and checked with `verify`. Nothing at
    /// `app` changes unless every step passed.
    public static func installArchive(_ archive: URL, size: UInt64, sha384: String, over app: URL, verify: (URL) throws -> Void) throws {
        try checkLocation(app)
        let staging = try privateDirectory(in: app.deletingLastPathComponent(), prefix: ".Matrix-update-")
        defer { try? FileManager.default.removeItem(at: staging) }
        let candidate = try expandVerified(archive, size: size, sha384: sha384, into: staging)
        try verify(candidate)
        try exchange(candidate, with: app)
    }

    /// Copy `archive` into `staging` while checking it, inspect it, expand it there and check the
    /// expanded tree. Returns the expanded `Matrix.app`.
    public static func expandVerified(_ archive: URL, size: UInt64, sha384: String, into staging: URL) throws -> URL {
        let copy = staging.appendingPathComponent("update.zip")
        let bytes = try UpdateArchive.copyVerified(from: archive, to: copy, size: size, sha384: sha384)
        try UpdateArchive.checkBeforeExpanding(bytes)
        let out = staging.appendingPathComponent("expanded")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try run("/usr/bin/ditto", ["-x", "-k", copy.path, out.path])
        try? FileManager.default.removeItem(at: copy)
        return try UpdateArchive.checkExpanded(out, archiveSize: size)
    }

    /// Put `backup` back in place of `app`: copied next to the app, checked with `verify`, then
    /// exchanged atomically. If the check fails nothing changes.
    public static func restore(backup: URL, over app: URL, verify: (URL) throws -> Void) throws {
        let staging = try privateDirectory(in: app.deletingLastPathComponent(), prefix: ".Matrix-restore-")
        defer { try? FileManager.default.removeItem(at: staging) }
        let copy = staging.appendingPathComponent("Matrix.app")
        try run("/usr/bin/ditto", [backup.path, copy.path])
        try verify(copy)
        try exchange(copy, with: app)
    }

    /// The launchd job `label` in this login session runs the executable of `app`.
    public static func job(_ label: String, runs app: URL) -> Bool {
        let (status, out) = capture("/bin/launchctl", ["print", "gui/\(getuid())/\(label)"])
        guard status == 0 else { return false }
        let exe = app.appendingPathComponent("Contents/MacOS/Matrix").path
        return out.contains("program = \(exe)") || out.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == exe }
    }

    // MARK: processes

    @discardableResult
    static func run(_ tool: String, _ args: [String]) throws -> String {
        let (status, out) = capture(tool, args)
        guard status == 0 else { throw InstallError.failed("\((tool as NSString).lastPathComponent) failed: \(out.trimmingCharacters(in: .whitespacesAndNewlines))") }
        return out
    }

    static func capture(_ tool: String, _ args: [String]) -> (Int32, String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Start `executable` with `arguments`, detached (its own session), output appended to `log`.
    static func spawnDetached(_ executable: String, _ arguments: [String], log: URL) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var pid: pid_t = 0
        let all = [executable] + arguments
        let argv: [UnsafeMutablePointer<CChar>?] = all.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let envText: [String] = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=" + NSHomeDirectory()]
        let env: [UnsafeMutablePointer<CChar>?] = envText.map { strdup($0) } + [nil]
        defer { env.forEach { free($0) } }
        let status = posix_spawn(&pid, executable, &actions, &attr, argv, env)
        guard status == 0 else { throw InstallError.failed("could not start \(executable): \(String(cString: strerror(status)))") }
        return pid
    }
}

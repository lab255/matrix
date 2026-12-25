import Foundation
import Security

/// The update helper: a hidden mode of Matrix's own executable (`Matrix --update-helper <json>`),
/// run from the verified backup of the version being replaced (`Updates/previous/Matrix.app`).
/// So the code that watches the new version, and puts the old one back, is signed code of the
/// version that was known to work, never a script on disk and never the new version itself
/// (which may be the broken one).
///
/// It waits for the updating process to quit, starts the new version (after an install at quit:
/// runs its self-test, `Matrix --update-selftest <marker>`, directly as a child process), and waits
/// for its "healthy" marker. With the marker
/// it restarts the host server if this bundle runs it. Without it (the new version exited, or
/// did not report in time) it checks the backup exactly like a download, puts it back with an
/// atomic swap, records the version as failed, and starts the old version again.
public enum UpdateHelper {
    public static let flag = "--update-helper"
    /// The new version's self-test after an install at quit: starts, writes the marker, quits.
    public static let selfTestFlag = "--update-selftest"

    public struct Options: Codable, Sendable {
        public var pid: Int32
        public var app: String
        public var version: String
        public var stateRoot: String
        public var relaunch: RelaunchMode
        public var serverLabel: String?
        public var serverStatus: String?
        public var timeout: Double = 45
        /// How long a new version may take to appear as a process before it counts as gone.
        public var grace: Double = 10
        public var arguments: [String] = []

        public init(pid: Int32, app: String, version: String, stateRoot: String, relaunch: RelaunchMode, serverLabel: String? = nil,
                    serverStatus: String? = nil, timeout: Double = 45, grace: Double = 10, arguments: [String] = []) {
            self.pid = pid; self.app = app; self.version = version; self.stateRoot = stateRoot; self.relaunch = relaunch
            self.serverLabel = serverLabel; self.serverStatus = serverStatus; self.timeout = timeout; self.grace = grace
            self.arguments = arguments
        }

        public func encoded() -> String { String(decoding: try! JSONEncoder().encode(self), as: UTF8.self) }
    }

    public enum Outcome: Equatable, Sendable {
        case healthy
        case restored
        /// The new version failed, but the backup did not pass its checks: left as it is.
        case notRestored(String)
        /// Nothing to watch any more (another install or a restore happened meanwhile).
        case abandoned(String)
    }

    /// Entry point for `Matrix --update-helper <json>`. Never returns.
    public static func main(_ arguments: [String]) -> Never {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count,
              let o = try? JSONDecoder().decode(Options.self, from: Data(arguments[i + 1].utf8)) else {
            print("update helper: bad arguments"); exit(64)
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        let outcome = run(o, verifyBackup: productionVerify)
        switch outcome {
        case .healthy: exit(0)
        case .restored: exit(2)
        case .notRestored, .abandoned: exit(3)
        }
    }

    /// The backup must pass what a download passes: a strict signature check against the
    /// requirement recorded when it was backed up and against this helper's own designated
    /// requirement (it is that version), the bundle identifier, and the version and build in
    /// the pending record.
    static func productionVerify(_ app: URL, _ pending: PendingInstall) throws {
        try CodeCheck.validate(app: app, requirement: try CodeCheck.requirement(pending.requirement))
        try CodeCheck.validate(app: app, requirement: try CodeCheck.runningRequirement())
        try CodeCheck.checkBundle(app: app, identifier: Bundle.main.bundleIdentifier ?? MatrixID.app, version: pending.from, build: pending.fromBuild)
    }

    static func log(_ o: Options, _ text: String) {
        let f = ISO8601DateFormatter(); f.timeZone = .current
        print("\(f.string(from: Date())) [\(o.version)] \(text)")
    }

    /// The helper's work, callable directly (tests use fake bundles and `.exec`).
    public static func run(_ o: Options, verifyBackup: (URL, PendingInstall) throws -> Void) -> Outcome {
        let paths = UpdatePaths(root: URL(fileURLWithPath: o.stateRoot))
        let store = UpdateStore(paths: paths)
        let app = URL(fileURLWithPath: o.app)
        let marker = paths.healthyMarker(version: o.version)
        var child: pid_t = 0

        // 1. The updating process quits.
        if o.pid > 0 {
            let until = Date().addingTimeInterval(60)
            while kill(o.pid, 0) == 0 || errno == EPERM {
                if Date() > until { log(o, "process \(o.pid) did not quit; not relaunching"); return .abandoned("the old process did not quit") }
                usleep(100_000)
            }
            log(o, "process \(o.pid) quit")
        }

        func stillPending() -> PendingInstall? {
            guard let p = try? store.read().pending, p.version == o.version, p.appPath == o.app else { return nil }
            return p
        }
        func alive() -> Bool {
            if o.relaunch == .exec || o.relaunch == .selftest { return child > 0 && !reaped(child) }
            return !appProcesses(app).isEmpty
        }

        // 2. The new version starts (its self-test, after an install at quit).
        child = launch(o, app, marker: marker)
        log(o, "launched (\(o.relaunch.rawValue)); waiting up to \(Int(o.timeout))s for it to report healthy")

        // 3. It reports healthy, or it does not.
        let started = Date()
        var healthy = false
        while Date().timeIntervalSince(started) < o.timeout {
            if FileManager.default.fileExists(atPath: marker.path) { healthy = true; break }
            if Date().timeIntervalSince(started) >= min(o.grace, o.timeout) && !alive() {
                usleep(500_000)
                healthy = FileManager.default.fileExists(atPath: marker.path)
                break
            }
            usleep(100_000)
        }
        if healthy {
            log(o, "healthy")
            _ = try? store.update { s in if s.pending?.version == o.version { s.pending = nil } }
            restartServer(o)
            return .healthy
        }

        // 4. Put the previous version back, if it is what it should be.
        log(o, "did not start properly; restoring the previous version")
        if child > 0 { kill(child, SIGTERM); usleep(200_000); _ = reaped(child) }
        for p in appProcesses(app) { kill(p, SIGTERM) }
        usleep(1_000_000)
        for p in appProcesses(app) { kill(p, SIGKILL) }
        guard let pending = stillPending() else {
            // Another install (or a restore) has happened since: this watch is over.
            log(o, "no install of \(o.version) is pending any more; nothing to restore")
            return .abandoned("no pending record for \(o.version)")
        }
        do {
            try Installer.restore(backup: paths.previousApp, over: app) { try verifyBackup($0, pending) }
        } catch {
            let why = "\(o.version) did not start, and the previous version could not be put back: \(error)"
            log(o, why)
            recordFailure(store, o.version, problem: why)
            return .notRestored("\(error)")
        }
        recordFailure(store, o.version, problem: nil)
        log(o, "restored \(pending.from)")
        // After an install at quit the person had quit: the old version is not started again.
        if o.relaunch != .selftest { child = launch(o, app, marker: marker) }
        restartServer(o)
        return .restored
    }

    private static func recordFailure(_ store: UpdateStore, _ version: String, problem: String?) {
        do {
            try store.update { s in
                if !s.failedVersions.contains(version) { s.failedVersions.append(version) }
                if s.pending?.version == version { s.pending = nil }
                s.problem = problem
            }
        } catch {
            // The state cannot be saved: leave the hand-over file for the next launch.
            let fd = open(store.paths.failedList.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
            if fd >= 0 { _ = (version + "\n").withCString { write(fd, $0, strlen($0)) }; close(fd) }
        }
    }

    /// True once `pid` (a child) has exited. Remembers it: a pid is reaped only once.
    nonisolated(unsafe) private static var exited = Set<pid_t>()
    private static func reaped(_ pid: pid_t) -> Bool {
        if exited.contains(pid) { return true }
        var status: Int32 = 0
        let r = waitpid(pid, &status, WNOHANG)
        if r == pid || (r < 0 && errno == ECHILD) { exited.insert(pid); return true }
        return false
    }

    @discardableResult
    private static func launch(_ o: Options, _ app: URL, marker: URL) -> pid_t {
        let exe = app.appendingPathComponent("Contents/MacOS/Matrix")
        switch o.relaunch {
        case .open:
            _ = Installer.capture("/usr/bin/open", [app.path] + (o.arguments.isEmpty ? [] : ["--args"] + o.arguments))
        case .tray:
            _ = MatrixJob.launchctl(["kickstart", "gui/\(getuid())/\(MatrixJob.tray.loaded(running: app) ?? MatrixJob.tray.current)"])
        case .exec, .selftest:
            let args = o.relaunch == .selftest ? [selfTestFlag, marker.path] + o.arguments : o.arguments
            var pid: pid_t = 0
            let argv: [UnsafeMutablePointer<CChar>?] = ([exe.path] + args).map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
            if posix_spawn(&pid, exe.path, &actions, nil, argv, environ) == 0 { return pid }
        }
        return 0
    }

    /// The app's own processes (viewer or menu bar) running from `app`, never the server.
    static func appProcesses(_ app: URL) -> [pid_t] {
        let exe = app.appendingPathComponent("Contents/MacOS/Matrix").path
        let special = Set("[]\\.*^$+?(){}|")
        let pattern = "^" + exe.map { special.contains($0) ? "\\\($0)" : String($0) }.joined() + "( |$)"
        let (_, out) = Installer.capture("/usr/bin/pgrep", ["-lf", pattern])
        return out.split(separator: "\n").compactMap { line -> pid_t? in
            guard !line.contains(" --serve"), !line.contains(" \(flag)") else { return nil }
            return line.split(separator: " ").first.flatMap { pid_t($0) }
        }
    }

    /// The server is restarted onto the new version, but not while someone is connected to it:
    /// it waits (up to a day) until its status file shows no viewer.
    private static func restartServer(_ o: Options) {
        guard let label = o.serverLabel else { return }
        if let path = o.serverStatus {
            struct Status: Decodable { var viewers: [AnyDecodable] }
            struct AnyDecodable: Decodable { init(from decoder: Decoder) throws {} }
            var waited = 0
            while waited < 2880 {
                let url = URL(fileURLWithPath: path)
                guard let mtime = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                      Date().timeIntervalSince(mtime) < 10,
                      let s = try? JSONDecoder().decode(Status.self, from: Data(contentsOf: url)), !s.viewers.isEmpty else { break }
                if waited == 0 { log(o, "waiting for viewers to disconnect before restarting \(label)") }
                sleep(30); waited += 1
            }
        }
        let (status, _) = Installer.capture("/bin/launchctl", ["kickstart", "-k", "gui/\(getuid())/\(label)"])
        log(o, status == 0 ? "restarted \(label)" : "could not restart \(label)")
    }
}

import Foundation

/// A copy of Matrix.app: where it is, and the version it had when looked at.
public struct AppCopy: Equatable, Sendable {
    public var path: String
    public var version: Version
    public var build: UInt64

    public init(path: String, version: Version, build: UInt64) { self.path = path; self.version = version; self.build = build }

    /// What is on the disk now; nil if there is no such app, or it is not Matrix.
    public init?(at app: URL, identifier: String = "dev.matrix") {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == identifier,
              let v = (info["CFBundleShortVersionString"] as? String).flatMap(Version.init) else { return nil }
        self.init(path: app.standardizedFileURL.path, version: v, build: (info["CFBundleVersion"] as? String).flatMap(UInt64.init) ?? 0)
    }

    public var executable: String { path + "/Contents/MacOS/Matrix" }
    public func sameRelease(as o: AppCopy) -> Bool { version == o.version && build == o.build }
    public func newer(than o: AppCopy) -> Bool { version == o.version ? build > o.build : version > o.version }

    /// Where Matrix is installed, as opposed to a build folder, a disk image or a temporary copy.
    public static var folders: [URL] { [URL(fileURLWithPath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")] }
    public var installed: Bool { Self.folders.contains { $0.appendingPathComponent("Matrix.app").path == path } }
}

/// The window and the sharing service are one app, and have to be the same copy of it. Two arise
/// easily: Matrix dragged to Applications while the service still runs an earlier one from
/// somewhere else, or replaced while it runs. macOS then grants its permissions to one and refuses
/// the other, and may take a click on the new one to be meant for the old.
public enum ServiceCopy {
    public enum Action: Equatable, Sendable {
        case nothing
        /// The service is to run this copy from now on.
        case takeOver
        /// It runs this copy, but as it was before it was replaced.
        case restart
        /// The service's copy is newer than this one: that is the one to open.
        case handOver(String)
    }

    /// - Parameters:
    ///   - mine: the copy that has just been opened.
    ///   - service: the path the service is set to run, and what is there now.
    ///   - running: the release the running service says it is; nil when it does not say (0.1.0 and before) or is not running.
    ///   - alive: it is running.
    public static func action(mine: AppCopy, service: (path: String, copy: AppCopy?), running: (version: String, build: String)?, alive: Bool) -> Action {
        guard mine.installed else { return .nothing }       // a build being tried out is nobody's service
        if service.path != mine.path {
            guard let other = service.copy else { return .takeOver }
            if mine.newer(than: other) { return .takeOver }
            return other.newer(than: mine) ? .handOver(other.path) : .nothing
        }
        guard alive else { return .nothing }
        guard let running, let v = Version(running.version) else { return .restart }
        return v == mine.version && UInt64(running.build) ?? 0 == mine.build ? .nothing : .restart
    }

    /// The app a LaunchAgent runs: the bundle its first argument is in.
    public static func app(ofAgent plist: URL) -> String? {
        guard let data = try? Data(contentsOf: plist),
              let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let exe = (d["ProgramArguments"] as? [String])?.first, let r = exe.range(of: "/Contents/MacOS/", options: .backwards) else { return nil }
        return String(exe[..<r.lowerBound])
    }

    /// Have a LaunchAgent run another copy; everything else in it stays.
    public static func point(agent plist: URL, at copy: AppCopy) throws {
        guard var d = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any],
              var args = d["ProgramArguments"] as? [String], !args.isEmpty else { throw InstallError.failed("\(plist.lastPathComponent) is not a LaunchAgent") }
        args[0] = copy.executable
        d["ProgramArguments"] = args
        try PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0).write(to: plist, options: .atomic)
    }

    /// Start a job again from its changed file. launchd takes a moment to let go of the old one.
    @discardableResult
    public static func reload(_ label: String, agent plist: URL) -> Bool {
        let domain = "gui/\(getuid())"
        _ = Installer.capture("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
        for _ in 0..<20 {
            if Installer.capture("/bin/launchctl", ["bootstrap", domain, plist.path]).0 == 0 { return true }
            usleep(500_000)
        }
        return false
    }
}

/// Matrix's processes all look like the same app to macOS. What each one is for is in its arguments.
public enum MatrixProcess {
    /// Posted by a Matrix that was opened while another runs, for that one to show its window.
    public static let open = Notification.Name("dev.matrix.open")

    /// The sharing service or an update helper: it has no windows. Not judged by its activation
    /// policy: macOS makes a menu bar app of the service whenever somebody opens Matrix.
    public static func windowless(_ pid: pid_t) -> Bool {
        let a = arguments(of: pid)
        return a.contains("--serve") || a.contains(UpdateHelper.flag)
    }

    /// The arguments a process of this user was started with; empty if it has gone.
    public static func arguments(of pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        // The number of arguments, the path of the executable, padding, then the arguments (and the environment).
        let count = buf.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        let path = buf[4..<size].prefix { $0 != 0 }
        let rest = buf[path.endIndex..<size].drop { $0 == 0 }
        return rest.split(separator: 0, maxSplits: max(count, 1), omittingEmptySubsequences: false).prefix(count).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Lets a running process notice that the app it was started from has been replaced.
public struct ReplacedApp: Sendable {
    public let started: AppCopy
    private var seen: AppCopy?

    public init(started: AppCopy) { self.started = started }

    /// - Parameters:
    ///   - now: what is on the disk; nil while there is nothing (it was removed, or is being copied).
    ///   - valid: its signature is whole, so that it is not half copied. Only asked when it matters.
    /// - Returns: true once another release has been there, whole, for two looks in a row.
    public mutating func look(now: AppCopy?, valid: () -> Bool) -> Bool {
        guard let now, !now.sameRelease(as: started) else { seen = nil; return false }
        defer { seen = now }
        return seen == now && valid()
    }
}

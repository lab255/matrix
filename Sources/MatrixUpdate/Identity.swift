import Foundation

/// What the Mac app is called by macOS. It was `dev.matrix` up to 0.1.4: a Mac may still have that
/// one installed, running, or set up as its sharing service, and it has to be known as Matrix.
public enum MatrixID {
    public static let app = "online.able.matrix.mac"
    public static let before = "dev.matrix"
    public static let all = [app, before]

    /// Take over the settings kept under the earlier identifier (where windows were, the toolbar),
    /// once. Whatever has been set since stays.
    public static func adoptPreferences(into new: UserDefaults = .standard, from old: [String: Any]? = UserDefaults.standard.persistentDomain(forName: before)) {
        let done = "AdoptedEarlierPreferences"
        guard !new.bool(forKey: done) else { return }
        for (k, v) in old ?? [:] where new.object(forKey: k) == nil { new.set(v, forKey: k) }
        new.set(true, forKey: done)
    }
}

/// One of Matrix's launchd jobs: the sharing service, or the menu bar icon at login.
public struct MatrixJob: Sendable {
    public let label: String, before: String
    let folder: URL

    public static let server = MatrixJob("server"), tray = MatrixJob("tray")

    init(_ name: String, folder: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")) {
        label = "\(MatrixID.app).\(name)"; before = "\(MatrixID.before).\(name)"; self.folder = folder
    }

    private func file(_ label: String) -> URL { folder.appendingPathComponent("\(label).plist") }
    private func exists(_ label: String) -> Bool { FileManager.default.fileExists(atPath: file(label).path) }

    /// It is still set up under its earlier label.
    public var isOld: Bool { !exists(label) && exists(before) }
    /// The label it is set up under on this Mac now, and its file.
    public var current: String { isOld ? before : label }
    public var agent: URL { file(current) }

    /// The label under which it runs `app` in this login session; nil if it does not. A job whose
    /// file has moved keeps its earlier label until the next login.
    public func loaded(running app: URL) -> String? { [label, before].first { Installer.job($0, runs: app) } }

    /// Set it up under its new label, everything else as it was. If it cannot be started that way
    /// it is put back as it was.
    /// - Parameter launchctl: runs launchctl; false if that failed. Nil leaves the running job
    ///   alone, so that the new label counts from the next login: for a process that is that job.
    @discardableResult
    public func move(launchctl: (([String]) -> Bool)?) throws -> Bool {
        guard isOld else { return true }
        let from = file(before), to = file(label)
        guard var d = try PropertyListSerialization.propertyList(from: Data(contentsOf: from), format: nil) as? [String: Any] else {
            throw InstallError.failed("\(from.lastPathComponent) is not a LaunchAgent")
        }
        d["Label"] = label
        try PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0).write(to: to, options: .atomic)
        if let launchctl {
            let domain = "gui/\(getuid())"
            func start(_ f: URL) -> Bool {
                // launchd takes a moment to let go of the job that was stopped.
                for i in 0..<20 { if i > 0 { usleep(250_000) }; if launchctl(["bootstrap", domain, f.path]) { return true } }
                return false
            }
            _ = launchctl(["bootout", "\(domain)/\(before)"])
            guard start(to) else {
                try? FileManager.default.removeItem(at: to)
                _ = start(from)
                return false
            }
        }
        try FileManager.default.removeItem(at: from)
        return true
    }

    /// This process is the job itself, under its earlier label.
    public var isThisProcess: Bool { ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == before }

    public static func launchctl(_ args: [String]) -> Bool { Installer.capture("/bin/launchctl", args).0 == 0 }
}

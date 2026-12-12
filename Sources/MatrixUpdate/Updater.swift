import Foundation
import CryptoKit
import Security

/// Where updates come from and whom to trust, from Info.plist (`scripts/bundle` writes it).
public struct UpdateConfig: Sendable {
    public enum KeyKind: String, Sendable { case release, development }
    public var feedURL: URL
    public var publicKey: MLDSA87.PublicKey
    public var keyKind: KeyKind
    public var platform = "macos"
    public var channel = "stable"

    public var signatureURL: URL { URL(string: feedURL.absoluteString + ".sig") ?? feedURL.appendingPathExtension("sig") }

    /// The settings, or why updating is off. Absent keys mean off. `UpdateFeedURL` in the user
    /// defaults (or `-UpdateFeedURL <url>` on the command line) replaces the feed, for tests, and
    /// only in builds that trust the development key.
    public static func load(info: [String: Any], defaults: UserDefaults = .standard) -> Result<UpdateConfig, UpdateOff> {
        guard let feed = info["MatrixUpdateFeedURL"] as? String, let key = info["MatrixUpdatePublicKey"] as? String,
              let kindText = info["MatrixUpdateKeyKind"] as? String else { return .failure(.notConfigured) }
        guard let kind = KeyKind(rawValue: kindText) else { return .failure(.invalid("unknown key kind \(kindText)")) }
        guard let pk = UpdateSignature.publicKey(base64: key) else { return .failure(.invalid("the update key in Info.plist is not an ML-DSA-87 public key")) }
        var feedText = feed
        if kind == .development, let override = defaults.string(forKey: "UpdateFeedURL"), !override.isEmpty { feedText = override }
        guard let url = URL(string: feedText), let scheme = url.scheme?.lowercased(),
              scheme == "https" || (kind == .development && scheme == "http") else { return .failure(.invalid("the feed address \(feedText) is not usable")) }
        return .success(UpdateConfig(feedURL: url, publicKey: pk, keyKind: kind))
    }

    func usable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https" || (keyKind == .development && scheme == "http")
    }
}

/// Why this copy does not update itself.
public enum UpdateOff: Error, Equatable, CustomStringConvertible, Sendable {
    case notConfigured
    case invalid(String)
    case signature(String)
    case state(String)

    public var description: String {
        switch self {
        case .notConfigured: return "This build was made without an update feed."
        case .invalid(let why): return "Updates are off: \(why)."
        case .signature(let why), .state(let why): return why.prefix(1).uppercased() + why.dropFirst() + "."
        }
    }
}

/// A verified update archive, downloaded and checked (its app expanded and checked once, then
/// thrown away: the install expands the archive again, from a fresh check of its hash).
public struct PreparedUpdate: Equatable, Sendable {
    public var release: ReleaseInfo
    public var rollback: Bool
    /// Found by a check the person asked for: the rollout percentage did not apply.
    public var manual: Bool
    public var archive: URL
}

/// Everything an install needs, usable off the main thread (an install at quit runs on it,
/// blocking, so that it is finished before the process ends).
struct InstallJob: @unchecked Sendable {
    let config: UpdateConfig
    let requirement: SecRequirement
    let store: UpdateStore
    let appURL: URL
    let bundleIdentifier: String
    let version: String
    let build: String
    let fetcher: Fetcher

    var paths: UpdatePaths { store.paths }

    func os() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// Fetch the manifest and its signature, then decide and record the accepted sequence, all
    /// under the state lock. A failure to record is an error: nothing is installed then.
    func checkFeed(manual: Bool, fetch: (URL) throws -> Data) throws -> (ReleaseInfo, Bool)? {
        let bytes = try fetch(config.feedURL)
        let sigFile = try fetch(config.signatureURL)
        guard let sig = UpdateSignature.decode(sigFile: sigFile) else { throw ManifestRejection("unreadable signature file") }
        let feed = config.feedURL.absoluteString
        return try store.update { s -> (ReleaseInfo, Bool)? in
            s.lastCheck = Date()
            let c = DecisionContext(platform: config.platform, channel: config.channel, installed: version, installId: s.installId,
                                    manual: manual, lastSequence: s.lastSequence[feed] ?? 0, now: Date(), system: os())
            let (m, decision) = try UpdatePolicy.decide(manifest: bytes, signature: sig, key: config.publicKey, context: c)
            s.accept(sequence: m.sequence, feed: feed)
            guard case .update(let r, let rollback) = decision else { return nil }
            if s.failedVersions.contains(r.version) && !manual { return nil }
            return (r, rollback)
        }
    }

    /// The bundle at `app` is a valid successor of this app, of exactly this version and build.
    func verify(_ app: URL, version v: String, build b: String) throws {
        try CodeCheck.validate(app: app, requirement: requirement)
        try CodeCheck.checkBundle(app: app, identifier: bundleIdentifier, version: v, build: b)
    }

    /// Install `p`: re-check the feed (it must still offer exactly this release), check that the
    /// app on disk is still this version, keep a verified backup, then put the archive's app in
    /// place and start the helper from the backup. Blocks.
    /// - Returns: nil, or a problem that arose after the new version was put in place (the
    ///   install stands; only the watch over it could not be started).
    func install(_ p: PreparedUpdate, mode: RelaunchMode, arguments: [String], fetch: (URL) throws -> Data) throws -> String? {
        try Installer.checkLocation(appURL)
        // One install at a time: the helper of the last one may still be watching it start.
        if let last = try store.read().pending, Date().timeIntervalSince(last.at) < 120 {
            throw InstallError.failed("Matrix \(last.version) was installed moments ago and is still being checked; try again in a few minutes")
        }
        // Matrix may have been replaced since this process started (another install, a manual copy).
        let onDisk = NSDictionary(contentsOf: appURL.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        guard onDisk?["CFBundleShortVersionString"] as? String == version, onDisk?["CFBundleVersion"] as? String == build else {
            throw InstallError.dropped("Matrix on disk is no longer version \(version) (\(build))")
        }
        // The feed must still offer this very release: not halted, withdrawn, expired or superseded.
        guard let (current, _) = try checkFeed(manual: p.manual, fetch: fetch) else {
            throw InstallError.dropped("the update feed no longer offers \(p.release.version)")
        }
        guard current == p.release else { throw InstallError.dropped("the update feed now offers \(current.version) (\(current.build)) instead") }

        // A verified copy of this app first: without it there is no way back, so no install.
        try Installer.backup(app: appURL, paths: paths) { try verify($0, version: version, build: build) }
        let r = p.release
        let pending = PendingInstall(version: r.version, build: r.build, from: version, fromBuild: build, appPath: appURL.path, at: Date(),
                                     rollback: p.rollback ? true : nil, requirement: CodeCheck.describe(requirement), relaunch: mode != .selftest)
        try store.update { s in s.pending = pending; s.problem = nil }
        try? FileManager.default.removeItem(at: paths.healthyMarker(version: r.version))
        do {
            try Installer.installArchive(p.archive, size: r.size, sha384: r.sha384, over: appURL) { try verify($0, version: r.version, build: String(r.build)) }
        } catch {
            try? store.update { s in if s.pending == pending { s.pending = nil } }
            throw error
        }
        try? FileManager.default.removeItem(at: paths.downloads)

        // The helper is the previous version's own executable, from the backup checked just now.
        do {
            let helper = paths.previousApp.appendingPathComponent("Contents/MacOS/Matrix")
            try verify(paths.previousApp, version: version, build: build)
            let server = Installer.job(Installer.serverLabel, runs: appURL) ? Installer.serverLabel : nil
            let status = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".matrix/server/status.json").path
            let o = UpdateHelper.Options(pid: getpid(), app: appURL.path, version: r.version, stateRoot: paths.root.path, relaunch: mode,
                                         serverLabel: server, serverStatus: status, arguments: arguments)
            _ = try Installer.spawnDetached(helper.path, [UpdateHelper.flag, o.encoded()], log: paths.helperLog)
            return nil
        } catch {
            return "Matrix \(r.version) is installed, but its first start cannot be watched (\(error)). Restart Matrix."
        }
    }
}

/// Checks the feed, downloads and verifies an update, and installs it. One per app; used on the
/// main thread. See the release specification for the manifest and the decision procedure.
@MainActor public final class Updater {
    public enum Phase: Equatable, Sendable {
        case off(String)
        case idle
        case checking
        case upToDate(String?)
        case downloading(Double)
        case ready(PreparedUpdate)
        /// The new version is in place; it runs at the next start. Never offered again.
        case installed(String)
        case failed(String)
    }

    public private(set) var phase: Phase { didSet { if phase != oldValue { onChange?() } } }
    /// The last state read, for display. Every change goes through the store, under its lock.
    public private(set) var state: UpdateState
    public let paths: UpdatePaths
    public let config: UpdateConfig?
    public let appURL: URL
    public let bundleIdentifier: String
    public let version: String
    public let build: String
    /// Called on the main thread whenever `phase` or the state shown to the person changes.
    public var onChange: (() -> Void)?

    private let store: UpdateStore
    private let requirement: SecRequirement?
    private let fetcher = Fetcher()
    private var timer: Timer?
    private var busy = false

    public var keyKind: UpdateConfig.KeyKind? { config?.keyKind }

    public init(bundle: Bundle = .main, paths: UpdatePaths? = nil, defaults: UserDefaults = .standard) {
        let info = bundle.infoDictionary ?? [:]
        appURL = bundle.bundleURL
        bundleIdentifier = bundle.bundleIdentifier ?? "dev.matrix"
        version = info["CFBundleShortVersionString"] as? String ?? "0"
        build = info["CFBundleVersion"] as? String ?? "0"
        let loaded = UpdateConfig.load(info: info, defaults: defaults)
        // Tests (development key only) can keep the updater's files elsewhere.
        var root = paths ?? .standard
        if paths == nil, case .success(let c) = loaded, c.keyKind == .development, let dir = defaults.string(forKey: "UpdateStateDir"), !dir.isEmpty {
            root = UpdatePaths(root: URL(fileURLWithPath: (dir as NSString).expandingTildeInPath))
        }
        self.paths = root
        store = UpdateStore(paths: root)
        var stateProblem: String?
        do {
            // The helper rolled a version back: keep that in the state now.
            if FileManager.default.fileExists(atPath: root.failedList.path) { try store.update { _ in } }
            state = try store.read()
        } catch {
            state = UpdateState(); stateProblem = "\(error)"
        }
        switch loaded {
        case .failure(let off):
            config = nil; requirement = nil; phase = .off(off.description)
        case .success(let c):
            if let stateProblem {
                config = nil; requirement = nil; phase = .off(UpdateOff.state(stateProblem).description)
                return
            }
            do {
                requirement = try CodeCheck.runningRequirement()
                config = c; phase = .idle
            } catch {
                config = nil; requirement = nil
                phase = .off(UpdateOff.signature("\(error)").description)
            }
        }
    }

    public var isEnabled: Bool { config != nil }

    private var job: InstallJob? {
        guard let config, let requirement else { return nil }
        return InstallJob(config: config, requirement: requirement, store: store, appURL: appURL, bundleIdentifier: bundleIdentifier,
                          version: version, build: build, fetcher: fetcher)
    }

    private func reloadState() { if let s = try? store.read() { state = s; onChange?() } }

    public var automatic: Bool {
        get { state.automatic }
        set {
            do { try store.update { $0.automatic = newValue } } catch { phase = .failed("\(error)") }
            reloadState(); schedule()
        }
    }

    /// Automatic checks: 30 seconds after launch, then about every 24 hours. Only when enabled.
    public func start() { schedule(first: 30) }

    private func schedule(first: TimeInterval? = nil) {
        timer?.invalidate(); timer = nil
        guard isEnabled, state.automatic else { return }
        let delay = first ?? (24 * 3600 + Double.random(in: -3600...3600))
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { _ = await self.check(manual: false); self.schedule() }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// The new version has finished launching: tell the helper (it is waiting for this marker)
    /// and forget the pending install. Also tidies what an install left behind.
    public func launchFinished(after delay: TimeInterval = 5) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            if case .ready = phase {} else if case .checking = phase {} else if case .downloading = phase {} else {
                try? FileManager.default.removeItem(at: paths.downloads)
            }
            guard state.pending != nil else { return }
            _ = try? store.update { s in
                guard let p = s.pending else { return }
                if p.version == version && p.build == UInt64(build) {
                    try? paths.prepare()
                    try? writePrivately(Data(), to: paths.healthyMarker(version: version))
                }
                // Not this version: the install was undone (the helper records that).
                s.pending = nil
            }
            reloadState()
        }
    }

    /// The outcome of a check.
    @discardableResult
    public func check(manual: Bool) async -> Phase {
        guard let job else { return phase }
        if busy { return phase }
        if case .installed = phase { return phase }
        busy = true; defer { busy = false }
        let wasReady: PreparedUpdate? = { if case .ready(let p) = phase { return p }; return nil }()
        phase = .checking
        do {
            let bytes = try await fetcher.fetch(job.config.feedURL)
            let sig = try await fetcher.fetch(job.config.signatureURL)
            let found = try job.checkFeed(manual: manual) { $0 == job.config.feedURL ? bytes : sig }
            reloadState()
            guard let (r, rollback) = found else {
                // A prepared update the feed no longer offers is dropped.
                if let p = wasReady { try? FileManager.default.removeItem(at: p.archive) }
                phase = .upToDate(nil)
                return phase
            }
            if let p = wasReady, p.release == r, FileManager.default.fileExists(atPath: p.archive.path) {
                phase = .ready(PreparedUpdate(release: r, rollback: rollback, manual: p.manual || manual, archive: p.archive))
            } else {
                phase = .ready(try await prepare(r, rollback: rollback, manual: manual, job: job))
            }
        } catch {
            reloadState()
            phase = .failed("\(error)")
        }
        return phase
    }

    /// Download (checking size and SHA-384 as it arrives), then check the archive the way the
    /// install will: expanded in a private directory, layout, signature, identifier, version and build.
    private func prepare(_ r: ReleaseInfo, rollback: Bool, manual: Bool, job: InstallJob) async throws -> PreparedUpdate {
        guard let url = URL(string: r.url), job.config.usable(url) else { throw DownloadError.failed("the update's address \(r.url) is not usable") }
        try paths.prepare()
        let dir = paths.downloads
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let zip = dir.appendingPathComponent("Matrix-\(r.version)-macos.zip")
        phase = .downloading(0)
        try await fetcher.download(url, to: zip, size: Int64(clamping: r.size), sha384: r.sha384) { [weak self] fraction in
            Task { @MainActor in if case .downloading = self?.phase { self?.phase = .downloading(fraction) } }
        }
        let trial = try Installer.privateDirectory(in: paths.root, prefix: ".check-")
        defer { try? FileManager.default.removeItem(at: trial) }
        let app = try Installer.expandVerified(zip, size: r.size, sha384: r.sha384, into: trial)
        try job.verify(app, version: r.version, build: String(r.build))
        return PreparedUpdate(release: r, rollback: rollback, manual: manual, archive: zip)
    }

    /// An update is ready and the bundle can be replaced where it is (nil), or why not.
    public var installBlocker: String? {
        do { try Installer.checkLocation(appURL); return nil } catch { return "\(error)" }
    }

    /// Install the prepared update now and have it relaunched; the caller quits next.
    public func install(trayMode: Bool = false, arguments: [String] = []) async throws {
        guard case .ready(let p) = phase, let job else { throw InstallError.failed("no update is ready") }
        let mode: RelaunchMode = trayMode && Installer.job(Installer.trayLabel, runs: appURL) ? .tray : .open
        let fetcher = self.fetcher
        do {
            let note = try await Task.detached { try job.install(p, mode: mode, arguments: arguments) { try fetcher.fetchBlocking($0) } }.value
            phase = .installed(note ?? "Matrix \(p.release.version) is installed and starts now.")
        } catch {
            dropIfStale(error, p)
            throw error
        }
        reloadState()
    }

    /// Quitting with an update ready: re-check the feed (if it cannot be reached, nothing is
    /// installed), install, and have the new version's self-test run once this process is gone.
    /// Blocks the main thread for the feed check (at most about 20 seconds).
    public func installAtQuit() {
        guard case .ready(let p) = phase, let job, installBlocker == nil else { return }
        do {
            let note = try job.install(p, mode: .selftest, arguments: []) { try fetcher.fetchBlocking($0, timeout: 10) }
            phase = .installed(note ?? "Matrix \(p.release.version) is installed.")
        } catch {
            dropIfStale(error, p)
        }
    }

    /// Nothing was changed on disk. A dropped update is forgotten; any other failure is shown
    /// (a new check prepares it again).
    private func dropIfStale(_ error: Error, _ p: PreparedUpdate) {
        if case InstallError.dropped = error { try? FileManager.default.removeItem(at: p.archive) }
        phase = .failed("\(error)")
        reloadState()
    }
}

extension Fetcher {
    /// `fetch`, waited for. For the install path, which must finish before the process does.
    func fetchBlocking(_ url: URL, timeout: TimeInterval = 20) throws -> Data {
        final class Box: @unchecked Sendable { var result: Result<Data, Error>? }
        let box = Box(), done = DispatchSemaphore(value: 0)
        Task.detached { [self] in
            do { box.result = .success(try await fetch(url)) } catch { box.result = .failure(error) }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success, let r = box.result else {
            throw DownloadError.failed("\(url.host ?? url.absoluteString) did not answer in time")
        }
        return try r.get()
    }
}

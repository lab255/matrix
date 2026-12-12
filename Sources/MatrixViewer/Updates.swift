import AppKit
import MatrixUpdate

/// Matrix > Check for Updates…, the Updates row in Settings, and installing (at quit, or now and
/// relaunching). The work is `MatrixUpdate.Updater`'s; this is the part with windows.
@MainActor final class UpdateController: NSObject {
    static let shared = UpdateController()
    static let changed = Notification.Name("UpdatesChanged")

    let updater = Updater()
    weak var app: AppDelegate?
    /// Set once an install has been started: quit without asking, the helper relaunches.
    private(set) var relaunching = false
    /// A critical update already asked about, so it is asked once.
    private var askedCritical: String?

    private override init() {
        super.init()
        updater.onChange = { [weak self] in self?.changed() }
    }

    /// At launch. Test runs (`--exit-after`) do not check by themselves.
    func start(app: AppDelegate, automatic: Bool) {
        self.app = app
        updater.launchFinished()
        if automatic { updater.start() }
    }

    var isDevelopment: Bool { updater.keyKind == .development }

    /// "Version 1.2.3 (45)", and "development build" for a build that trusts the development key.
    var versionText: String {
        "Version \(updater.version) (\(updater.build))" + (isDevelopment ? " — development build" : "")
    }

    var stateText: String {
        switch updater.phase {
        case .off(let why): return why
        case .idle: return updater.state.automatic ? "Checks automatically once a day." : "Automatic checks are off."
        case .checking: return "Checking…"
        case .upToDate(let note): return note.map { "Up to date (\($0))." } ?? "Up to date."
        case .downloading(let f): return "Downloading… \(Int(f * 100))%"
        case .ready(let p):
            return "\(p.rollback ? "Version \(p.release.version) replaces this one" : "Version \(p.release.version) is ready"); it is installed when Matrix quits."
        case .installed(let note): return note
        case .failed(let why): return "Could not update: \(why)"
        }
    }

    var problemText: String? { updater.state.problem }

    var lastCheckedText: String {
        guard let d = updater.state.lastCheck else { return "Never checked." }
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; f.doesRelativeDateFormatting = true
        return "Last checked \(f.string(from: d))."
    }

    var ready: PreparedUpdate? { if case .ready(let p) = updater.phase { return p }; return nil }

    private func changed() {
        NotificationCenter.default.post(name: UpdateController.changed, object: nil)
        if let p = ready, p.release.isCritical, askedCritical != p.release.version {
            askedCritical = p.release.version
            promptCritical(p)
        }
    }

    // MARK: actions

    /// Matrix > Check for Updates…: always says what it found.
    @objc func checkForUpdates() {
        guard updater.isEnabled else { tell("Updates are off", updater.phase == .idle ? "" : stateText); return }
        Task {
            let outcome = await updater.check(manual: true)
            switch outcome {
            case .ready(let p): offer(p)
            case .upToDate(let note): tell("Matrix is up to date", "\(versionText) is the newest available\(note.map { " (\($0))" } ?? "").")
            case .failed(let why): tell("Could not check for updates", why)
            default: break
            }
        }
    }

    private func offer(_ p: PreparedUpdate) {
        let a = NSAlert()
        a.messageText = p.rollback ? "Matrix \(p.release.version) replaces this version" : "Matrix \(p.release.version) is ready"
        a.informativeText = (p.rollback ? "The version you have was withdrawn. " : "") + "Install it now and relaunch, or it is installed when Matrix quits."
        a.addButton(withTitle: "Install and Relaunch"); a.addButton(withTitle: "Later")
        app?.bringForward()
        if a.runModal() == .alertFirstButtonReturn { installAndRelaunch() }
    }

    private func promptCritical(_ p: PreparedUpdate) {
        let a = NSAlert()
        a.messageText = "An important update to Matrix is ready"
        a.informativeText = "Version \(p.release.version) fixes a serious problem. Install it now; Matrix relaunches by itself."
        a.addButton(withTitle: "Install and Relaunch"); a.addButton(withTitle: "Later")
        app?.bringForward()
        if a.runModal() == .alertFirstButtonReturn { installAndRelaunch() }
    }

    /// Settings' button, and the prompts. Asks first while this viewer controls a target, since
    /// relaunching lets go of it.
    @objc func installAndRelaunch() {
        guard ready != nil else { return }
        if let blocker = updater.installBlocker { tell("Cannot install the update here", blocker); return }
        if let controlling = app?.sessions.filter({ $0.isIn && $0.haveControl }), !controlling.isEmpty {
            let a = NSAlert()
            a.messageText = controlling.count == 1 ? "You are controlling \(controlling[0].displayName)" : "You are controlling \(controlling.count) Macs"
            a.informativeText = "Installing the update relaunches Matrix, which gives up control. It reconnects afterwards."
            a.addButton(withTitle: "Install and Relaunch"); a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        Task {
            do {
                try await updater.install(trayMode: app?.trayMode ?? false)
                relaunching = true
                NSApp.terminate(nil)
            } catch {
                tell("Could not install the update", "\(error)")
            }
        }
    }

    /// Quitting with an update ready installs it, once the feed confirms it is still the one to
    /// install (see `Updater.installAtQuit`). No relaunch: the person quit.
    func installAtQuit() {
        guard !relaunching, ready != nil else { return }
        updater.installAtQuit()
    }

    private func tell(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        app?.bringForward()
        a.runModal()
    }

    // MARK: Settings

    private var automaticBox: NSButton?
    private var versionLabel: NSTextField?, checkedLabel: NSTextField?, stateLabel: NSTextField?
    private var installButton: NSButton?

    /// The Updates row's column in Settings.
    func settingsColumn() -> NSView {
        let auto = NSButton(checkboxWithTitle: "Check for and download updates automatically", target: self, action: #selector(automaticChanged))
        let version = NSTextField(labelWithString: "")
        let checked = small(""), state = small("")
        state.lineBreakMode = .byWordWrapping; state.maximumNumberOfLines = 3; state.preferredMaxLayoutWidth = 330
        let check = NSButton(title: "Check Now", target: self, action: #selector(checkForUpdates))
        let install = NSButton(title: "Install and Relaunch", target: self, action: #selector(installAndRelaunch))
        install.keyEquivalent = ""
        let buttons = NSStackView(views: [check, install]); buttons.spacing = 8
        let column = NSStackView(views: [auto, version, checked, state, buttons])
        column.orientation = .vertical; column.alignment = .leading; column.spacing = 6
        state.widthAnchor.constraint(lessThanOrEqualToConstant: 330).isActive = true
        automaticBox = auto; versionLabel = version; checkedLabel = checked; stateLabel = state; installButton = install
        NotificationCenter.default.addObserver(forName: UpdateController.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSettings() }
        }
        refreshSettings()
        return column
    }

    func refreshSettings() {
        automaticBox?.state = updater.state.automatic ? .on : .off
        automaticBox?.isEnabled = updater.isEnabled
        versionLabel?.stringValue = versionText
        checkedLabel?.stringValue = updater.isEnabled ? lastCheckedText : ""
        checkedLabel?.isHidden = !updater.isEnabled
        stateLabel?.stringValue = stateText + (problemText.map { "\n\($0)" } ?? "")
        installButton?.isHidden = ready == nil
    }

    @objc private func automaticChanged() {
        updater.automatic = automaticBox?.state == .on
    }

    private func small(_ text: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: NSFont.smallSystemFontSize); l.textColor = .secondaryLabelColor
        return l
    }
}

/// Test hook, development-key builds only: `--update-check-and-install` checks the feed as a
/// manual check would (`-UpdateFeedURL <url>` points it at a local one), installs what it finds
/// and quits, so the helper takes over. Prints what happened. The relaunched app gets
/// `--exit-after 30` and the same `--state-dir` and `-UpdateStateDir`, so it quits by itself.
/// With `--at-quit` it installs as quitting would instead (the helper runs the self-test).
@MainActor func runUpdateHookAndExit() -> Never {
    let u = UpdateController.shared.updater
    guard u.keyKind == .development else {
        print("update hook: only in builds that trust the development update key (\(UpdateController.shared.stateText))")
        exit(2)
    }
    Task { @MainActor in
        let outcome = await u.check(manual: true)
        print("update hook: \(u.version) -> \(outcome)")
        guard case .ready(let p) = outcome else { exit(outcome == .upToDate(nil) ? 0 : 1) }
        var relaunchArgs = ["--exit-after", "30"]
        if let dir = opt("state-dir") { relaunchArgs += ["--state-dir", dir] }
        if let dir = UserDefaults.standard.string(forKey: "UpdateStateDir") { relaunchArgs += ["-UpdateStateDir", dir] }
        if args.contains("--at-quit") {
            u.installAtQuit()
            print("update hook: at quit: \(u.phase)")
            if case .installed = u.phase { exit(0) } else { exit(1) }
        }
        do {
            try await u.install(arguments: relaunchArgs)
            print("update hook: installed \(p.release.version); relaunching (\(u.phase))")
            exit(0)
        } catch {
            print("update hook: install failed: \(error)")
            exit(1)
        }
    }
    RunLoop.main.run()
    exit(0)
}

/// `Matrix --update-selftest <marker>`: run by the update helper after an install at quit. Loads
/// the whole app as a launch does (the executable, its libraries, AppKit, the app delegate and
/// its windows' views), writes the marker, and quits. A version that cannot get this far is put
/// back by the helper.
@MainActor func runUpdateSelfTestAndExit() -> Never {
    guard let i = args.firstIndex(of: UpdateHelper.selfTestFlag), i + 1 < args.count else { exit(64) }
    _ = NSApplication.shared
    let delegate = AppDelegate()
    _ = delegate.home
    let marker = URL(fileURLWithPath: args[i + 1])
    guard marker.lastPathComponent.hasPrefix("healthy-"),
          FileManager.default.createFile(atPath: marker.path, contents: Data(), attributes: [.posixPermissions: 0o600]) else { exit(1) }
    exit(0)
}

import AppKit
import Network
import CoreGraphics
import ApplicationServices
import MatrixCrypto
import MatrixProtocol
import MatrixServerCore
import MatrixUpdate

/// Paths and commands for the sharing service that `install-host` sets up (a LaunchAgent running this
/// same app with --serve). The viewer and the server are one signed app, so permissions granted here
/// are the server's too.
enum SharingService {
    static var label: String { MatrixJob.server.current }
    static var agentPlist: URL { MatrixJob.server.agent }
    /// Test hook: `--sharing-dir` shows what is in another directory, as if it were this Mac's service.
    private static let testDir = opt("sharing-dir").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    static var stateDir: URL { testDir ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".matrix") }
    /// The server's own directory in it: its key, who is paired, the app rules.
    static var serverDir: URL { stateDir.appendingPathComponent("server") }
    /// It is set up on this Mac, whether on or off.
    static var installed: Bool { testDir != nil || isOff || FileManager.default.fileExists(atPath: agentPlist.path) }
    /// The person turned it off. It stays off, whatever is opened, updated or restarted, until they turn it on.
    static var isOff: Bool {
        if let testDir { return FileManager.default.fileExists(atPath: testDir.appendingPathComponent("server-off.plist").path) }
        return MatrixJob.server.isOff
    }
    /// It is being turned on or off now.
    private(set) static var switching = false

    /// Turn sharing on or off. On the main queue; so is the answer, which says what went wrong.
    static func turn(on: Bool, completion: @escaping (String?) -> Void) {
        guard testDir == nil, !switching else { return }
        switching = true
        let mine = AppCopy(at: Bundle.main.bundleURL).flatMap { $0.installed ? $0 : nil }
        DispatchQueue.global(qos: .userInitiated).async {
            var problem: String?
            do {
                if on {
                    if try !MatrixJob.server.turnOn(running: mine) { problem = "macOS did not start the sharing service. Try again, or restart this Mac first." }
                } else if try !MatrixJob.server.turnOff() { problem = "macOS did not stop the sharing service. Sharing is still on." }
            } catch { problem = "\(error)" }
            print("sharing turned \(on ? "on" : "off")\(problem.map { ": failed: \($0)" } ?? "")")
            DispatchQueue.main.async { switching = false; completion(problem) }
        }
    }

    /// The same from a button or a menu: asks first if somebody is connected, who may be the very
    /// person at the button, using this Mac from another one.
    static func askToTurn(on: Bool, done: @escaping () -> Void) {
        let viewers = on ? [] : status()?.viewers ?? []
        if !viewers.isEmpty {
            let a = NSAlert()
            a.messageText = "Turn sharing off while \(viewers.count == 1 ? "“\(viewers[0].name)” is" : "\(viewers.count) devices are") connected?"
            a.informativeText = "They are disconnected, and nobody can connect until sharing is turned on again on this Mac. If you are using it through Matrix now, you cannot turn it on again from there."
            a.addButton(withTitle: "Turn Off"); a.addButton(withTitle: "Cancel")
            a.buttons[0].hasDestructiveAction = true; a.buttons[0].keyEquivalent = ""; a.buttons[1].keyEquivalent = "\r"
            NSApp.activate(ignoringOtherApps: true)
            guard a.runModal() == .alertFirstButtonReturn else { done(); return }
        }
        turn(on: on) { problem in
            done()
            guard let problem else { return }
            let a = NSAlert(); a.messageText = "Sharing could not be turned \(on ? "on" : "off")"; a.informativeText = problem
            NSApp.activate(ignoringOtherApps: true); a.runModal()
        }
    }

    /// Who is paired with this Mac, newest first.
    static func clients() -> [ClientRecord] {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: serverDir.appendingPathComponent("clients.json")) else { return [] }
        return ((try? dec.decode([ClientRecord].self, from: data)) ?? []).sorted { $0.pairedAt > $1.pairedAt }
    }
    static func updateClient(_ key: String, _ change: (inout ClientRecord) -> Void) throws {
        try ServerStore(directory: serverDir).update(key: key, change)
        reload()
    }
    static func removeClient(_ key: String) throws {
        try ServerStore(directory: serverDir).unpair(key: key)
        reload()
    }
    /// Have the running server read its paired clients and app rules again; whoever lost access is dropped.
    static func reload() {
        guard testDir == nil else { return }
        run("/bin/launchctl", ["kill", "SIGHUP", "gui/\(getuid())/\(label)"])
    }

    /// Addresses other machines can use: the Bonjour name, LAN addresses, and VPN ones (Tailscale's 100.64.0.0/10, or tunnel interfaces).
    static func addresses() -> [(label: String, address: String)] {
        var out = [(String, String)]()
        if let local = run("/usr/sbin/scutil", ["--get", "LocalHostName"]).1.split(separator: "\n").first { out.append(("This network", "\(local).local")) }
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return out }
        defer { freeifaddrs(ifap) }
        var seen = Set<String>()
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), ifa.ifa_flags & UInt32(IFF_UP) != 0, ifa.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host), name = String(cString: ifa.ifa_name)
            guard !ip.hasPrefix("169.254."), seen.insert(ip).inserted else { continue }
            let parts = ip.split(separator: ".").compactMap { Int($0) }
            let tailscale = parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
            out.append((tailscale ? "VPN (Tailscale)" : name.hasPrefix("utun") ? "VPN (\(name))" : "This network (\(name))", ip))
        }
        return out
    }

    /// The port in the installed configuration.
    static var port: UInt16 {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("server.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let p = obj["port"] as? Int, let port = UInt16(exactly: p) else { return 7341 }
        return port
    }

    /// The server's public key, from its identity file, to recognise its own advertisement.
    static var publicKey: Data? {
        guard let raw = try? Data(contentsOf: serverDir.appendingPathComponent("identity.key")) else { return nil }
        return DeviceIdentity(fileRepresentation: raw)?.keyID
    }

    /// The status the running server writes every second; nil when it is not running.
    static func status() -> ServerStatus? {
        guard !isOff else { return nil }        // what it last wrote looks fresh for some seconds
        guard let data = try? Data(contentsOf: serverDir.appendingPathComponent("status.json")) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let s = try? dec.decode(ServerStatus.self, from: data), s.isFresh() else { return nil }
        return s
    }

    /// Ask the running server for a fresh pairing link (it prints one to its log on SIGUSR1).
    static func newPairingLink(_ completion: @escaping (String?) -> Void) {
        // The service writes fresh links to this file (replacing it) rather than to its log.
        let file = stateDir.appendingPathComponent("server/pairing-links")
        func stamp() -> Date? { (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date }
        func inode() -> Int? { (try? FileManager.default.attributesOfItem(atPath: file.path))?[.systemFileNumber] as? Int }
        let before = (stamp(), inode())
        run("/bin/launchctl", ["kill", "SIGUSR1", "gui/\(getuid())/\(label)"])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            guard (stamp(), inode()) != before, let data = try? Data(contentsOf: file) else { completion(nil); return }
            let text = String(decoding: data, as: UTF8.self)
            completion(text.split(separator: "\n").last { $0.hasPrefix("pair:") }.map { String($0.dropFirst(5)).trimmingCharacters(in: .whitespaces) })
        }
    }

    /// Keep the service on the same copy of Matrix as this process (see `ServiceCopy`). Someone
    /// watching this Mac is not cut off for it: it is tried again each minute until nobody is.
    /// A service set up by 0.1.4 or before gets its new label on the way (see `MatrixJob`).
    /// - Parameter changed: called on the main queue when the service moved to this copy.
    static func followThisApp(changed: @escaping () -> Void) {
        guard testDir == nil, installed, let mine = AppCopy(at: Bundle.main.bundleURL), mine.installed else { return }
        DispatchQueue.global(qos: .utility).async {
            guard let path = ServiceCopy.app(ofAgent: agentPlist) else { return }
            let s = status()
            let running = s.flatMap { s in s.version.map { ($0, s.build ?? "0") } }
            let action = ServiceCopy.action(mine: mine, service: (path, AppCopy(at: URL(fileURLWithPath: path))), running: running, alive: s != nil)
            let relabel = MatrixJob.server.isOld && (action == .takeOver || path == mine.path)
            guard action == .takeOver || action == .restart || relabel else { return }
            guard s?.viewers.allSatisfy(\.viewing.isEmpty) ?? true else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 60) { followThisApp(changed: changed) }
                return
            }
            do {
                if action == .takeOver { try ServiceCopy.point(agent: agentPlist, at: mine) }
                var ok = true
                if relabel {
                    ok = try MatrixJob.server.move(launchctl: MatrixJob.launchctl)
                    print("the sharing service is \(label)\(ok ? " now" : " still: its new name could not be started")")
                    let tray = MatrixJob.tray
                    if ok, tray.isOld, ServiceCopy.app(ofAgent: tray.agent) == mine.path { try tray.move(launchctl: tray.isThisProcess ? nil : MatrixJob.launchctl) }
                }
                if action != .takeOver {
                    if !relabel { restart() }
                    // Another identifier: macOS may ask for its permissions again.
                    else { DispatchQueue.main.async(execute: changed) }
                    return
                }
                if !relabel { ok = ServiceCopy.reload(label, agent: agentPlist) }
                print("sharing now runs \(mine.path)\(ok ? "" : ", but could not be started")")
                let tray = MatrixJob.tray
                if ServiceCopy.app(ofAgent: tray.agent) != nil {
                    try ServiceCopy.point(agent: tray.agent, at: mine)
                    if tray.isOld { try tray.move(launchctl: tray.isThisProcess ? nil : MatrixJob.launchctl) } else { ServiceCopy.reload(tray.label, agent: tray.agent) }
                }
                // The copy left behind would be found by Spotlight, and opened by mistake. It can be had back from the Trash.
                let old = URL(fileURLWithPath: path)
                if AppCopy(at: old)?.installed == true { try? FileManager.default.trashItem(at: old, resultingItemURL: nil) }
                DispatchQueue.main.async(execute: changed)
            } catch { print("could not move sharing to \(mine.path): \(error)") }
        }
    }

    static func restart() { guard testDir == nil else { return }; run("/bin/launchctl", ["kickstart", "-k", "gui/\(getuid())/\(label)"]) }

    /// Install (or reinstall) the service from the scripts bundled with this app.
    static func install(completion: @escaping (Bool, String) -> Void) {
        guard let script = Bundle.main.url(forResource: "install-host", withExtension: nil) else {
            completion(false, "This copy of Matrix does not include the installer (build it with scripts/bundle)."); return
        }
        DispatchQueue.global().async {
            setenv("MATRIX_NO_SETUP", "1", 1)          // the installer would otherwise open this window again
            setenv("MATRIX_FROM_APP", "1", 1)          // and must not stop this process
            let (status, output) = run(script.path, [Bundle.main.bundlePath])
            DispatchQueue.main.async { completion(status == 0, output) }
        }
    }

    @discardableResult
    static func run(_ path: String, _ args: [String]) -> (Int32, String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

/// `Matrix --check-permissions`: print what this app is allowed, as JSON, and exit. Run as a child
/// process because a process that has been running a while may keep seeing an old answer.
func checkPermissionsAndExit() -> Never {
    let result: [String: Bool] = [
        "screen": CGPreflightScreenCaptureAccess(),
        "accessibility": AXIsProcessTrusted(),
    ]
    if let data = try? JSONSerialization.data(withJSONObject: result) { FileHandle.standardOutput.write(data) }
    exit(0)
}

/// The "Share This Mac" window: one row per thing sharing needs, each with its state and a way to fix it.
final class SetupWizard: NSObject {
    private(set) var window: NSWindow!
    private var timer: Timer?
    private var browser: NWBrowser?
    private var advertised = false
    private var last: [String: Bool] = [:]
    private var installing = false

    private struct Row { let icon: NSImageView; let detail: NSTextField; let buttons: NSStackView }
    private var rows = [String: Row]()
    private let footer = NSTextField(wrappingLabelWithString: "")

    override init() {
        super.init()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 440), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Share This Mac"
        window.isReleasedWhenClosed = false
        let heading = NSTextField(wrappingLabelWithString: "To let other Macs see and control this one, Matrix needs the items below. They update as you go.")
        let stack = NSStackView(views: [heading])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        for (id, title) in [("service", "Sharing service"), ("screen", "Screen Recording"), ("accessibility", "Accessibility"), ("network", "Local Network")] {
            stack.addArrangedSubview(makeRow(id, title))
        }
        footer.textColor = .secondaryLabelColor
        footer.stringValue = "If Matrix is listed and switched on in System Settings but still shows as missing here, that entry belongs to an older build: select it, remove it with –, then add Matrix again with +."
        stack.addArrangedSubview(footer)
        let done = NSButton(title: "Done", target: self, action: #selector(close))
        done.keyEquivalent = "\r"
        let restart = NSButton(title: "Restart Sharing", target: self, action: #selector(restartService))
        let bottom = NSStackView(views: [restart, NSView(), done]); bottom.orientation = .horizontal
        stack.addArrangedSubview(bottom)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView(); content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottom.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            heading.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
        ])
        content.layoutSubtreeIfNeeded()
        window.setContentSize(NSSize(width: 560, height: stack.fittingSize.height))
    }

    private func makeRow(_ id: String, _ title: String) -> NSView {
        let icon = NSImageView()
        icon.symbolConfiguration = .init(pointSize: 20, weight: .regular)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 26).isActive = true
        let name = NSTextField(labelWithString: title); name.font = .boldSystemFont(ofSize: 13)
        let detail = NSTextField(wrappingLabelWithString: "Checking…"); detail.textColor = .secondaryLabelColor
        detail.preferredMaxLayoutWidth = 300
        let text = NSStackView(views: [name, detail]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 2
        let buttons = NSStackView(); buttons.orientation = .horizontal
        let row = NSStackView(views: [icon, text, NSView(), buttons]); row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 524).isActive = true
        rows[id] = Row(icon: icon, detail: detail, buttons: buttons)
        return row
    }

    func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startBrowsing()
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.refresh() }
        timer?.tolerance = 0.3
    }

    @objc func close() {
        timer?.invalidate(); timer = nil
        browser?.cancel(); browser = nil
        window.orderOut(nil)
    }

    /// True when the installed service lacks a permission (and is not turned off).
    static func needsAttention() -> Bool {
        guard SharingService.installed, !SharingService.isOff else { return false }
        let p = childCheck()
        return p["screen"] != true || p["accessibility"] != true
    }

    static func childCheck() -> [String: Bool] {
        let (status, out) = SharingService.run(Bundle.main.executablePath ?? CommandLine.arguments[0], ["--check-permissions"])
        guard status == 0, let obj = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Bool] else {
            return ["screen": CGPreflightScreenCaptureAccess(), "accessibility": AXIsProcessTrusted()]
        }
        return obj
    }

    private func startBrowsing() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_matrix._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let own = SharingService.publicKey?.hex
            let seen = results.contains { r in
                if case .bonjour(let txt) = r.metadata { return own != nil && txt["pk"] == own }
                return false
            }
            DispatchQueue.main.async { self?.advertised = seen; self?.refresh() }
        }
        b.start(queue: .main)
        browser = b
    }

    private func refresh() {
        DispatchQueue.global().async {
            let perms = SetupWizard.childCheck()
            let running = SetupWizard.serviceAnswers()
            DispatchQueue.main.async { self.update(perms: perms, running: running) }
        }
    }

    /// Running means the server has written its status file in the last few seconds (connecting to
    /// its port instead would show up in its log as a failed session).
    private static func serviceAnswers() -> Bool { SharingService.status() != nil }

    private func update(perms: [String: Bool], running: Bool) {
        let screen = perms["screen"] == true, ax = perms["accessibility"] == true
        // A permission that has just been granted reaches the running service only after a restart.
        if running && ((screen && last["screen"] == false) || (ax && last["accessibility"] == false)) { SharingService.restart() }
        last = ["screen": screen, "accessibility": ax]

        let installed = SharingService.installed
        if installing {
            set("service", nil, "Installing…", [])
        } else if !installed {
            set("service", false, "Not set up on this Mac yet. Matrix will start sharing at login.", [button("Turn On Sharing", #selector(install))])
        } else if SharingService.isOff {
            set("service", false, "Turned off.", [button("Turn On Sharing", #selector(turnOn))])
        } else if running {
            set("service", true, "Running on port \(SharingService.port).", [])
        } else {
            set("service", false, "Set up, but not answering. It may be starting; otherwise restart it.", [button("Restart", #selector(restartService))])
        }
        set("screen", screen, screen ? "Allowed." : "Lets Matrix send this Mac's picture to viewers.",
            screen ? [] : [button("Allow…", #selector(askScreen)), button("Open Settings", #selector(openScreenSettings))])
        set("accessibility", ax, ax ? "Allowed." : "Lets viewers use this Mac's keyboard and pointer.",
            ax ? [] : [button("Allow…", #selector(askAccessibility)), button("Open Settings", #selector(openAccessibilitySettings))])
        if !installed || !running {
            set("network", nil, "Checked once sharing is running.", [])
        } else if advertised {
            set("network", true, "Viewers on this network can find this Mac.", [])
        } else {
            set("network", false, "Not visible yet. If macOS asked to let Matrix find devices on the local network, allow it. Viewers can still connect by address (over a VPN, say).",
                [button("Open Settings", #selector(openNetworkSettings))])
        }
    }

    private func set(_ id: String, _ ok: Bool?, _ text: String, _ buttons: [NSButton]) {
        guard let row = rows[id] else { return }
        let (symbol, color): (String, NSColor) = ok == true ? ("checkmark.circle.fill", .systemGreen) : ok == false ? ("exclamationmark.circle.fill", .systemOrange) : ("circle.dotted", .tertiaryLabelColor)
        row.icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        row.icon.contentTintColor = color
        if row.detail.stringValue != text { row.detail.stringValue = text }
        let titles = buttons.map(\.title), current = row.buttons.arrangedSubviews.compactMap { ($0 as? NSButton)?.title }
        if titles != current {
            row.buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
            buttons.forEach { row.buttons.addArrangedSubview($0) }
        }
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action); b.bezelStyle = .rounded; return b
    }

    private func openSettings(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") { NSWorkspace.shared.open(url) }
    }

    @objc private func askScreen() {
        // Shows the system prompt the first time; after that macOS only offers System Settings.
        if !CGRequestScreenCaptureAccess() { openScreenSettings() }
        refresh()
    }
    @objc private func askAccessibility() {
        if !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) { openAccessibilitySettings() }
        refresh()
    }
    @objc private func openScreenSettings() { openSettings("Privacy_ScreenCapture") }
    @objc private func openAccessibilitySettings() { openSettings("Privacy_Accessibility") }
    @objc private func openNetworkSettings() { openSettings("Privacy_LocalNetwork") }
    @objc private func restartService() { SharingService.restart(); refresh() }

    @objc private func turnOn() { SharingService.askToTurn(on: true) { [weak self] in self?.refresh() } }

    @objc private func install() {
        installing = true; refresh()
        SharingService.install { [weak self] ok, output in
            guard let self else { return }
            self.installing = false
            if !ok {
                let a = NSAlert(); a.messageText = "Sharing could not be turned on"; a.informativeText = String(output.suffix(800)); a.runModal()
            }
            self.refresh()
        }
    }
}

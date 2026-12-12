import AppKit
import MatrixServerCore

/// "Matrix Status": what this Mac's sharing service is doing (from the status file it writes every
/// second), how to reach it, who is connected, who is paired, and whether permissions are in place.
final class StatusWindow: NSObject {
    private(set) var window: NSWindow!
    private let stack = NSStackView()
    private var timer: Timer?
    private var ticks = 0
    private var permissions: [String: Bool] = [:]
    private var lastSignature = ""
    private var pairLink: String?
    var onShowSetup: (() -> Void)?
    var onConnectElsewhere: (() -> Void)?

    private var serverDir: URL { SharingService.stateDir.appendingPathComponent("server") }

    override init() {
        super.init()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 520), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Matrix Status"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 480, height: 300)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let doc = FlippedStack(); doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: doc.topAnchor), stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        window.contentView = scroll
    }

    func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        lastSignature = ""
        refresh(checkPermissions: true)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.ticks += 1
            if !self.window.isVisible { self.timer?.invalidate(); self.timer = nil; return }
            self.refresh(checkPermissions: self.ticks % 5 == 0)
        }
        timer?.tolerance = 0.2
    }

    // MARK: data

    private func readStatus() -> ServerStatus? { SharingService.status() }

    private struct Paired: Decodable { var key: String; var name: String; var pairedAt: Date }
    private func readPaired() -> [Paired] {
        guard let data = try? Data(contentsOf: serverDir.appendingPathComponent("clients.json")) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return ((try? dec.decode([Paired].self, from: data)) ?? []).sorted { $0.pairedAt > $1.pairedAt }
    }

    /// Addresses other machines can use: the Bonjour name, LAN addresses, and VPN ones (Tailscale's 100.64.0.0/10, or tunnel interfaces).
    static func addresses() -> [(label: String, address: String)] {
        var out = [(String, String)]()
        if let local = SharingService.run("/usr/sbin/scutil", ["--get", "LocalHostName"]).1.split(separator: "\n").first { out.append(("This network", "\(local).local")) }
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

    private func refresh(checkPermissions: Bool) {
        if checkPermissions || permissions.isEmpty {
            DispatchQueue.global().async {
                let p = SetupWizard.childCheck()
                DispatchQueue.main.async { if p != self.permissions { self.permissions = p; self.render() } }
            }
        }
        render()
    }

    // MARK: drawing

    private func render() {
        let status = readStatus(), paired = readPaired(), installed = SharingService.installed
        // Rebuild only when something shown changed, so buttons do not flicker under the pointer.
        var sig = "\(installed)|\(permissions.sorted { $0.key < $1.key })|\(pairLink ?? "")|\(paired.map(\.key))"
        if let s = status {
            var t = s; t.updatedAt = .distantPast
            sig += String(data: (try? JSONEncoder().encode(t)) ?? Data(), encoding: .utf8) ?? ""
        } else { sig += "down" }
        guard sig != lastSignature else { return }
        lastSignature = sig

        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        // Headline
        let missing = [("screen", "Screen Recording"), ("accessibility", "Accessibility")].filter { permissions[$0.0] == false }.map(\.1)
        let (symbol, color, title, detail): (String, NSColor, String, String) = {
            if !installed { return ("circle.dashed", .tertiaryLabelColor, "This Mac is not shared", "Other Macs cannot see or control it. You can still use Matrix to connect to other Macs.") }
            guard let s = status else { return ("exclamationmark.circle.fill", .systemOrange, "Sharing is not running", "It is set up, but has not reported in. It may be starting.") }
            let since = RelativeDateTimeFormatter().localizedString(for: s.startedAt, relativeTo: Date())
            if !missing.isEmpty { return ("exclamationmark.circle.fill", .systemOrange, "Sharing needs permission", "Running since \(since), but missing \(missing.joined(separator: " and ")).") }
            return ("checkmark.circle.fill", .systemGreen, "Sharing is on", "“\(s.name)”, running since \(since).")
        }()
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
        icon.symbolConfiguration = .init(pointSize: 28, weight: .regular); icon.contentTintColor = color
        let t = NSTextField(labelWithString: title); t.font = .boldSystemFont(ofSize: 17)
        let d = label(detail, secondary: true)
        let head = NSStackView(views: [icon, vstack([t, d], spacing: 2)]); head.orientation = .horizontal; head.spacing = 12
        stack.addArrangedSubview(head)

        var actions = [NSButton]()
        if !installed { actions.append(button("Turn On Sharing…", #selector(showSetup))) }
        else {
            if !missing.isEmpty { actions.append(button("Fix Permissions…", #selector(showSetup))) }
            actions.append(button("Restart Sharing", #selector(restart)))
            actions.append(button("Open Log", #selector(openLog)))
        }
        actions.append(button("Connect to Another Mac…", #selector(connectElsewhere)))
        stack.addArrangedSubview(hstack(actions))

        guard installed, let s = status else { return }

        // Screen
        section("SCREEN")
        for target in s.targets {
            let state: String
            if let v = target.video { state = "\(v.width)×\(v.height) at \(Int(v.fps.rounded())) fps" }
            else if s.viewers.isEmpty && target.problem == nil { state = "Idle: captured only while someone is watching" }
            else { state = "No picture: \(target.problem ?? "no signal")" }
            let input = target.input ? (target.inputReady ? "keyboard and pointer ready" : "keyboard and pointer not available (Accessibility?)") : "view only"
            stack.addArrangedSubview(label("\(target.name): \(state); \(input)."))
            if let c = target.controller { stack.addArrangedSubview(label("In control: \(c)", secondary: true)) }
        }

        // Reaching this Mac
        section("CONNECT FROM ANOTHER MAC")
        stack.addArrangedSubview(label("In Matrix, choose this Mac from the list, or type one of these addresses (port \(s.port)):", secondary: true))
        for a in StatusWindow.addresses() {
            let copy = button("Copy", #selector(copyText(_:))); copy.identifier = NSUserInterfaceItemIdentifier(a.address); copy.bezelStyle = .inline
            let addr = NSTextField(labelWithString: a.address); addr.isSelectable = true; addr.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            stack.addArrangedSubview(hstack([addr, label(a.label, secondary: true), copy]))
        }
        if !s.advertised { stack.addArrangedSubview(label("Not visible in other Macs' lists yet (Local Network permission); addresses still work.", secondary: true)) }
        if s.pairingPending { stack.addArrangedSubview(label("A Mac is asking to pair: the code to type on it is on this screen.")) }
        if let until = s.pairingBlockedUntil, until > Date() {
            let f = DateFormatter(); f.timeStyle = .short
            stack.addArrangedSubview(label("\(s.failedPairings ?? 0) failed pairing attempts in a row: new requests wait until \(f.string(from: until)). If that was not you, something on your network is trying to pair."))
        }
        let linkButton = button("New Pairing Link", #selector(newLink))
        stack.addArrangedSubview(hstack([linkButton, label("For a viewer that cannot ask (a browser, or a link sent by message). Works once, for 10 minutes.", secondary: true)]))
        if let l = pairLink {
            let f = NSTextField(string: l); f.isEditable = false; f.isSelectable = true; f.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            f.translatesAutoresizingMaskIntoConstraints = false; f.widthAnchor.constraint(equalToConstant: 420).isActive = true
            let copy = button("Copy", #selector(copyText(_:))); copy.identifier = NSUserInterfaceItemIdentifier(l)
            stack.addArrangedSubview(hstack([f, copy]))
        }

        // Connected now
        section("CONNECTED NOW")
        if s.viewers.isEmpty { stack.addArrangedSubview(label("Nobody.", secondary: true)) }
        for v in s.viewers {
            let since = RelativeDateTimeFormatter().localizedString(for: v.since, relativeTo: Date())
            let what = !v.controlling.isEmpty ? "in control" : !v.viewing.isEmpty ? "watching" : "connected"
            let host = v.address.split(separator: ":").dropLast().joined(separator: ":")
            stack.addArrangedSubview(label("\(v.name) — \(what), \(v.kind), from \(host.isEmpty ? v.address : host), since \(since)"))
        }

        // Paired
        section("PAIRED VIEWERS (\(paired.count))")
        if paired.isEmpty { stack.addArrangedSubview(label("None yet.", secondary: true)) }
        let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .none
        for p in paired {
            let unpair = button("Unpair", #selector(unpair(_:))); unpair.identifier = NSUserInterfaceItemIdentifier(p.key); unpair.bezelStyle = .inline
            stack.addArrangedSubview(hstack([label("\(p.name)"), label("paired \(df.string(from: p.pairedAt))", secondary: true), unpair]))
        }
    }

    private func section(_ title: String) {
        let spacer = NSView(); spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.heightAnchor.constraint(equalToConstant: 6).isActive = true
        stack.addArrangedSubview(spacer)
        let l = NSTextField(labelWithString: title); l.font = .systemFont(ofSize: 11, weight: .semibold); l.textColor = .secondaryLabelColor
        stack.addArrangedSubview(l)
    }

    private func label(_ text: String, secondary: Bool = false) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        if secondary { l.textColor = .secondaryLabelColor }
        l.preferredMaxLayoutWidth = 500
        return l
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action); b.bezelStyle = .rounded; return b
    }

    private func hstack(_ views: [NSView]) -> NSStackView { let s = NSStackView(views: views); s.orientation = .horizontal; s.spacing = 8; return s }
    private func vstack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let s = NSStackView(views: views); s.orientation = .vertical; s.alignment = .leading; s.spacing = spacing; return s
    }

    // MARK: actions

    @objc private func showSetup() { onShowSetup?() }
    @objc private func connectElsewhere() { onConnectElsewhere?() }
    @objc private func restart() { SharingService.restart(); lastSignature = "" }
    @objc private func openLog() { NSWorkspace.shared.open(SharingService.stateDir.appendingPathComponent("server.log")) }

    @objc private func copyText(_ sender: NSButton) {
        guard let text = sender.identifier?.rawValue else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func newLink() {
        SharingService.newPairingLink { link in
            self.pairLink = link ?? "(the server did not answer; is it running?)"
            self.lastSignature = ""; self.render()
        }
    }

    @objc private func unpair(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        let a = NSAlert(); a.messageText = "Unpair this viewer?"; a.informativeText = "It is disconnected now, and has to be allowed again to reconnect."
        a.addButton(withTitle: "Unpair"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let (status, out) = SharingService.run(exe, ["--serve", "--state-dir", serverDir.path, "--unpair", key])
        if status != 0 { let e = NSAlert(); e.messageText = "Could not unpair"; e.informativeText = out; e.runModal(); return }
        // The running server re-reads the list on SIGHUP and drops the viewer.
        SharingService.run("/bin/launchctl", ["kill", "SIGHUP", "gui/\(getuid())/\(SharingService.label)"])
        lastSignature = ""; render()
    }
}

private final class FlippedStack: NSView { override var isFlipped: Bool { true } }

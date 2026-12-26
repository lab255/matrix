import AppKit
import MatrixServerCore

/// Matrix > Sharing (⌘I): everything about other Macs, browsers and agents using this one, in one
/// place. What it is doing now, who may use it, which apps they may use, and how to let an agent in.
/// It reads the status file the server writes every second, and the server's own lists.
final class SharingWindow: NSObject {
    enum Pane: Int { case overview, devices, rules, agents }

    private(set) lazy var window: NSWindow = build()
    private let tabs = NSTabViewController()
    private let overview = OverviewPane(), devices = DevicesPane(), rules = RulesPane(), agents = AgentsPane()
    private var panes: [SharingPane] { [overview, devices, rules, agents] }
    private var timer: Timer?
    private var ticks = 0
    var onShowSetup: (() -> Void)? { didSet { overview.onShowSetup = onShowSetup } }

    private func build() -> NSWindow {
        tabs.tabStyle = .toolbar
        for (pane, title, symbol) in [(overview, "Overview", "rectangle.on.rectangle"), (devices, "Devices", "laptopcomputer.and.iphone"),
                                      (rules, "App Rules", "checklist"), (agents, "Agents", "sparkles")] as [(SharingPane, String, String)] {
            let item = NSTabViewItem(viewController: pane)
            item.label = title; item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            pane.title = "Sharing: \(title)"
            pane.show = { [weak self] in self?.select($0) }
            tabs.addTabViewItem(item)
        }
        let w = NSWindow(contentViewController: tabs)
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.toolbarStyle = .preference
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 620, height: 420)
        w.setContentSize(NSSize(width: 700, height: 600))
        w.center()
        return w
    }

    func select(_ pane: Pane) { _ = window; tabs.selectedTabViewItemIndex = pane.rawValue; refresh() }

    func show(_ pane: Pane? = nil) {
        _ = window
        if let pane { select(pane) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        overview.checkPermissions()
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            if !self.window.isVisible { self.timer?.invalidate(); self.timer = nil; return }
            self.ticks += 1
            if self.ticks % 5 == 0 { self.overview.checkPermissions() }
            self.refresh()
        }
        timer?.tolerance = 0.2
    }

    private func refresh() {
        let status = SharingService.status()
        panes[max(0, tabs.selectedTabViewItemIndex)].update(status)
    }
}

/// One tab: a scrolling column of sections, drawn again only when something in it changed, so
/// that buttons do not flicker and menus do not close under the pointer.
class SharingPane: NSViewController {
    static let width: CGFloat = 560
    let stack = NSStackView()
    var show: ((SharingWindow.Pane) -> Void)?
    private var signature: String?

    override func loadView() {
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 24, right: 24)
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.autohidesScrollers = true
        let doc = FlippedStack(); doc.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: doc.topAnchor), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor), stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
        ])
        scroll.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
        view = scroll
    }

    final func update(_ status: ServerStatus?) {
        _ = view
        let s = signature(status)
        guard s != signature else { return }
        signature = s
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        draw(status)
    }
    final func redraw() { signature = nil; update(SharingService.status()) }

    /// Changes whenever something drawn would.
    func signature(_ status: ServerStatus?) -> String { "" }
    func draw(_ status: ServerStatus?) {}

    // MARK: parts

    func add(_ v: NSView, spacing: CGFloat? = nil) {
        stack.addArrangedSubview(v)
        if let spacing { stack.setCustomSpacing(spacing, after: v) }
    }

    func section(_ title: String, _ explanation: String? = nil) {
        if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(22, after: last) }
        let l = NSTextField(labelWithString: title); l.font = .systemFont(ofSize: 13, weight: .semibold)
        l.setAccessibilityRole(.init(rawValue: "AXHeading"))
        add(l, spacing: explanation == nil ? 8 : 2)
        if let explanation { add(label(explanation, secondary: true)) }
    }

    /// Rows in a rounded group, a line between them.
    func group(_ rows: [NSView]) {
        let column = NSStackView(); column.orientation = .vertical; column.alignment = .leading; column.spacing = 0
        for (i, r) in rows.enumerated() {
            if i > 0 {
                let line = NSBox(); line.boxType = .separator
                column.addArrangedSubview(line)
                line.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -24).isActive = true
                line.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 12).isActive = true
            }
            let holder = NSView(); r.translatesAutoresizingMaskIntoConstraints = false; holder.addSubview(r)
            column.addArrangedSubview(holder)
            NSLayoutConstraint.activate([
                r.topAnchor.constraint(equalTo: holder.topAnchor, constant: 8), r.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -8),
                r.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 12), r.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -12),
                holder.widthAnchor.constraint(equalTo: column.widthAnchor),
            ])
        }
        let box = NSBox(); box.boxType = .custom; box.cornerRadius = 8; box.borderWidth = 1
        box.borderColor = .separatorColor; box.fillColor = .quaternarySystemFill
        box.contentViewMargins = .zero
        column.translatesAutoresizingMaskIntoConstraints = false
        box.contentView!.addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: box.contentView!.topAnchor), column.bottomAnchor.constraint(equalTo: box.contentView!.bottomAnchor),
            column.leadingAnchor.constraint(equalTo: box.contentView!.leadingAnchor), column.trailingAnchor.constraint(equalTo: box.contentView!.trailingAnchor),
        ])
        add(box)
        box.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48).isActive = true
    }

    /// A symbol, a name with a line of detail under it, and controls at the end.
    func row(symbol: String? = nil, tint: NSColor = .secondaryLabelColor, _ title: String, _ detail: String? = nil, _ controls: [NSView] = []) -> NSView {
        let name = NSTextField(labelWithString: title); name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var lines: [NSView] = [name]
        if let detail {
            let d = NSTextField(wrappingLabelWithString: detail); d.font = .systemFont(ofSize: NSFont.smallSystemFontSize); d.textColor = .secondaryLabelColor
            d.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            lines.append(d)
        }
        let text = NSStackView(views: lines); text.orientation = .vertical; text.alignment = .leading; text.spacing = 1
        text.setHuggingPriority(.defaultLow, for: .horizontal)
        var views: [NSView] = [text]
        if let symbol {
            let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
            icon.symbolConfiguration = .init(pointSize: 16, weight: .regular); icon.contentTintColor = tint
            icon.translatesAutoresizingMaskIntoConstraints = false; icon.widthAnchor.constraint(equalToConstant: 24).isActive = true
            icon.setAccessibilityElement(false)
            views.insert(icon, at: 0)
        }
        let s = NSStackView(views: views + controls); s.orientation = .horizontal; s.spacing = 10; s.alignment = .centerY; s.distribution = .fill
        for c in controls { c.setContentHuggingPriority(.required, for: .horizontal); c.setContentCompressionResistancePriority(.required, for: .horizontal) }
        return s
    }

    func label(_ text: String, secondary: Bool = false) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        if secondary { l.textColor = .secondaryLabelColor }
        l.preferredMaxLayoutWidth = SharingPane.width
        return l
    }
    func button(_ title: String, _ action: Selector, id: String? = nil, small: Bool = false) -> NSButton {
        let b = NSButton(title: title, target: self, action: action); b.bezelStyle = .rounded
        if small { b.controlSize = .small; b.font = .systemFont(ofSize: NSFont.smallSystemFontSize) }
        if let id { b.identifier = .init(id) }
        return b
    }
    func hstack(_ views: [NSView]) -> NSStackView { let s = NSStackView(views: views); s.orientation = .horizontal; s.spacing = 8; return s }

    /// Text to copy, in a monospaced field with a Copy button.
    func copyable(_ text: String, label name: String) -> NSView {
        let f = NSTextField(wrappingLabelWithString: text); f.isSelectable = true
        f.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        f.lineBreakMode = .byCharWrapping
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal); f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.setAccessibilityLabel(name)
        let copy = button("Copy", #selector(copyText(_:)), id: text, small: true)
        copy.setAccessibilityLabel("Copy \(name)")
        copy.setContentCompressionResistancePriority(.required, for: .horizontal)
        let s = hstack([f, copy]); s.alignment = .top; s.distribution = .fill
        return s
    }
    @objc func copyText(_ sender: NSButton) {
        guard let text = sender.identifier?.rawValue else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        // Said where the pointer is: nothing else on the screen changes.
        let title = sender.title
        sender.title = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { sender.title = title }
    }

    func problem(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        if let w = view.window { a.beginSheetModal(for: w) } else { a.runModal() }
    }

    static func ago(_ d: Date) -> String {
        Date().timeIntervalSince(d) < 60 ? "just now" : RelativeDateTimeFormatter().localizedString(for: d, relativeTo: Date())
    }
}

// MARK: - Overview

/// Whether sharing works, what is on the screen, and who is connected.
private final class OverviewPane: SharingPane {
    private var permissions = [String: Bool]()
    var onShowSetup: (() -> Void)?

    func checkPermissions() {
        DispatchQueue.global().async {
            let p = SetupWizard.childCheck()
            DispatchQueue.main.async { if p != self.permissions { self.permissions = p; if self.isViewLoaded { self.update(SharingService.status()) } } }
        }
    }

    override func signature(_ status: ServerStatus?) -> String {
        var s = "\(SharingService.installed)|\(SharingService.isOff)|\(SharingService.switching)|\(permissions.sorted { $0.key < $1.key })|\(Int(Date().timeIntervalSince1970 / 60))|"
        if let status { s += String(decoding: status.fingerprint, as: UTF8.self) } else { s += "down" }
        return s
    }

    override func draw(_ status: ServerStatus?) {
        let installed = SharingService.installed, off = SharingService.isOff
        let missing = [("screen", "Screen Recording"), ("accessibility", "Accessibility")].filter { permissions[$0.0] == false }.map(\.1)
        let (symbol, color, title, detail): (String, NSColor, String, String) = {
            if !installed { return ("circle.dashed", .tertiaryLabelColor, "This Mac is not shared", "Other Macs, browsers and agents cannot see or control it. You can still use Matrix to connect to other Macs.") }
            if off { return ("circle.dashed", .tertiaryLabelColor, "Sharing is off", "Nobody can see or control this Mac. It stays off, after a restart too, until you turn it on.") }
            guard let s = status else { return ("exclamationmark.circle.fill", .systemOrange, "Sharing is not running", "It is set up, but has not reported in. It may be starting.") }
            if !missing.isEmpty { return ("exclamationmark.circle.fill", .systemOrange, "Sharing needs permission", "It is missing \(missing.joined(separator: " and ")).") }
            return ("checkmark.circle.fill", .systemGreen, "Sharing is on", "“\(s.name)” can be used from the devices you have paired.")
        }()
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
        icon.symbolConfiguration = .init(pointSize: 30, weight: .regular); icon.contentTintColor = color
        let t = NSTextField(labelWithString: title); t.font = .boldSystemFont(ofSize: 17)
        let text = NSStackView(views: [t, label(detail, secondary: true)]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 2
        let head = hstack([icon, text]); head.spacing = 12
        if installed {
            let onOff = NSSwitch(); onOff.state = off ? .off : .on; onOff.isEnabled = !SharingService.switching
            onOff.target = self; onOff.action = #selector(turn(_:))
            onOff.setAccessibilityLabel("Share this Mac")
            let gap = NSView(); gap.setContentHuggingPriority(.init(1), for: .horizontal)       // the switch stays at the edge
            head.distribution = .fill; head.addArrangedSubview(gap)
            onOff.setContentHuggingPriority(.required, for: .horizontal); onOff.setContentCompressionResistancePriority(.required, for: .horizontal)
            head.addArrangedSubview(onOff)
        }
        add(head, spacing: 12)
        if installed { head.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48).isActive = true }
        if !installed { add(button("Share This Mac…", #selector(setup))); return }
        if off { add(button("Open Log", #selector(openLog))); return }
        add(hstack((missing.isEmpty ? [] : [button("Fix Permissions…", #selector(setup))]) + [button("Restart Sharing", #selector(restart)), button("Open Log", #selector(openLog))]))
        guard let s = status else { return }

        section("Connected Now")
        if s.pairingPending { add(label("A device is asking to pair. The code to type there is on this screen.")) }
        if s.viewers.isEmpty { add(label("Nobody.", secondary: true)) }
        else {
            group(s.viewers.map { v in
                let kind = DeviceKind(v.kind)
                let doing = !v.controlling.isEmpty ? "In control" : !v.viewing.isEmpty ? "Watching" : "Connected"
                let host = v.address.split(separator: ":").dropLast().joined(separator: ":")
                return row(symbol: kind.symbol, tint: v.controlling.isEmpty ? .secondaryLabelColor : .controlAccentColor, v.name,
                           "\(doing) · \(kind.name) · from \(host.isEmpty ? v.address : host) · \(SharingPane.ago(v.since))")
            })
        }

        section(s.targets.count == 1 ? "Screen" : "Screens and Machines")
        group(s.targets.map { target in
            let picture: String
            if let v = target.video { picture = "\(v.width)×\(v.height) at \(Int(v.fps.rounded())) fps" }
            else if s.viewers.isEmpty && target.problem == nil { picture = "Captured only while someone is watching" }
            else { picture = "No picture: \(target.problem ?? "no signal")" }
            let input = target.input ? (target.inputReady ? "keyboard and pointer ready" : "keyboard and pointer not available") : "view only"
            var line = "\(picture) · \(input)"
            if let l = target.layout { line += " · \(LayoutName.title(l)) keyboard\(target.layoutSource == "assumed" ? " (assumed)" : "")" }
            if let c = target.controller { line += "\nIn control: \(c)\(target.app.map { ", in \($0)" } ?? "")" }
            return row(symbol: target.source == "screen" ? "display" : "pc", target.name, line)
        })
    }

    @objc private func setup() { onShowSetup?() }
    @objc private func turn(_ sender: NSSwitch) {
        SharingService.askToTurn(on: sender.state == .on) { [weak self] in self?.redraw() }
        redraw()
    }
    @objc private func restart() { SharingService.restart(); redraw() }
    @objc private func openLog() { NSWorkspace.shared.open(SharingService.stateDir.appendingPathComponent("server.log")) }
}

/// What a client said it is, in words and a symbol.
struct DeviceKind {
    let name: String, symbol: String
    init(_ kind: String?) {
        switch kind {
        case "agent": (name, symbol) = ("Agent", "sparkles")
        case "web": (name, symbol) = ("Browser", "globe")
        case "native": (name, symbol) = ("Mac", "laptopcomputer")
        case "iphone": (name, symbol) = ("iPhone", "iphone")
        case "ipad": (name, symbol) = ("iPad", "ipad")
        case nil, "": (name, symbol) = ("Not seen since the last update", "questionmark.circle")
        default: (name, symbol) = (kind!.capitalized, "questionmark.circle")
        }
    }
}

// MARK: - Devices

/// How to reach this Mac, and everything that has been let in: what it may do, and a way to remove it.
private final class DevicesPane: SharingPane {
    private var link: String?

    override func signature(_ status: ServerStatus?) -> String {
        "\(SharingService.installed)|\(SharingService.isOff)|\(link ?? "")|\(status?.port ?? 0)|\(status?.advertised ?? false)|\(status?.pairingBlockedUntil?.description ?? "")|"
            + (status?.viewers.map(\.name) ?? []).joined(separator: ",") + "|" + SharingService.clients().map { "\($0.key)\($0.name)\($0.access?.rawValue ?? "")\($0.kind ?? "")" }.joined()
    }

    override func draw(_ status: ServerStatus?) {
        guard SharingService.installed else { add(label("This Mac is not shared, so nothing can connect to it. Turn sharing on in Overview.", secondary: true)); return }
        let clients = SharingService.clients(), online = Set(status?.viewers.map(\.name) ?? [])
        section("Paired Devices", "Each can connect whenever sharing is on, until you remove it.")
        if clients.isEmpty { add(label("None yet.", secondary: true)) }
        else {
            let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .none
            group(clients.map { c in
                let kind = DeviceKind(c.kind)
                let access = NSPopUpButton(); access.controlSize = .small; access.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                access.addItems(withTitles: ["Can Control", "Can Only Watch"])
                access.selectItem(at: c.access == .view ? 1 : 0)
                access.target = self; access.action = #selector(accessChanged(_:)); access.identifier = .init(c.key)
                access.setAccessibilityLabel("What \(c.name) may do")
                // The kind is the device's own claim. What did not say it is an agent can be held to an agent's rules.
                access.menu?.addItem(.separator())
                let agent = NSMenuItem(title: "Use the App Rules for Agents", action: #selector(agentChanged(_:)), keyEquivalent: "")
                agent.target = self; agent.representedObject = c.key; agent.state = c.kind == "agent" ? .on : .off
                access.menu?.addItem(agent)
                return row(symbol: kind.symbol, tint: online.contains(c.name) ? .controlAccentColor : .secondaryLabelColor, c.name,
                           "\(kind.name) · paired \(df.string(from: c.pairedAt))\(online.contains(c.name) ? " · connected" : "")",
                           [access, button("Remove…", #selector(remove(_:)), id: c.key, small: true)])
            })
        }

        if SharingService.isOff { section("Add a Device", "Sharing is off, so nothing can connect. Turn it on in Overview."); return }
        section("Add a Device", "In Matrix on the other Mac, choose this one from the list or type one of these addresses\(status.map { " (port \($0.port))" } ?? ""). It then asks for a code that this Mac shows.")
        group(SharingService.addresses().map { a in row(a.address, a.label, [button("Copy", #selector(copyText(_:)), id: a.address, small: true)]) })
        if status?.advertised == false { add(label("Not in other Macs’ lists yet (this needs the Local Network permission). The addresses still work.", secondary: true)) }
        if let until = status?.pairingBlockedUntil, until > Date() {
            let f = DateFormatter(); f.timeStyle = .short
            add(label("\(status?.failedPairings ?? 0) failed pairing attempts in a row: new requests wait until \(f.string(from: until)). If that was not you, something on your network is trying to pair."))
        }

        section("Pairing Link", "For a browser, or an agent you set up yourself. It works once, for 10 minutes. Whoever has it can use this Mac.")
        if let link { group([copyable(link, label: "pairing link")]) }
        add(button(link == nil ? "Make a Pairing Link" : "Make Another", #selector(newLink)))
    }

    @objc private func newLink() {
        SharingService.newPairingLink { l in
            if let l { self.link = l; self.redraw() } else { self.problem("No pairing link was made", "The sharing service did not answer. Check in Overview that it is running.") }
        }
    }

    private func change(_ key: String, _ what: (inout ClientRecord) -> Void) {
        do { try SharingService.updateClient(key, what) } catch { problem("The change could not be saved", "\(error)") }
        redraw()
    }
    @objc private func accessChanged(_ sender: NSPopUpButton) {
        guard let key = sender.identifier?.rawValue, (0...1).contains(sender.indexOfSelectedItem) else { return }
        let watch = sender.indexOfSelectedItem == 1
        change(key) { $0.access = watch ? .view : nil }
    }
    @objc private func agentChanged(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        // A client that says it is an agent is put back under those rules when it next connects.
        change(key) { $0.kind = $0.kind == "agent" ? "native" : "agent" }
    }

    @objc private func remove(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue, let c = SharingService.clients().first(where: { $0.key == key }), let w = view.window else { return }
        let a = NSAlert(); a.messageText = "Remove “\(c.name)”?"; a.informativeText = "It is disconnected now, and has to be paired again to come back."
        a.addButton(withTitle: "Remove").hasDestructiveAction = true; a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: w) { r in
            guard r == .alertFirstButtonReturn else { return }
            do { try SharingService.removeClient(key) } catch { self.problem("It could not be removed", "\(error)") }
            self.redraw()
        }
    }
}

// MARK: - App Rules

/// Which apps agents and people may use on this Mac.
private final class RulesPane: SharingPane {
    private var policy: AppPolicy { AppPolicy.load(from: SharingService.serverDir).policy }

    override func signature(_ status: ServerStatus?) -> String {
        let (p, problem) = AppPolicy.load(from: SharingService.serverDir)
        let events = (status?.appEvents ?? []).map { "\($0.at)\($0.outcome)" }.joined()
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys      // or the same rules can read differently each time
        return String(decoding: (try? enc.encode(p)) ?? Data(), as: UTF8.self) + "\(p.rules.map(\.app))\(problem ?? "")\(events)\(SharingService.installed)"
    }

    override func draw(_ status: ServerStatus?) {
        guard SharingService.installed else { add(label("This Mac is not shared, so there is nothing to restrict. Turn sharing on in Overview.", secondary: true)); return }
        let (p, trouble) = AppPolicy.load(from: SharingService.serverDir)
        add(label("Matrix checks which app is in use before it lets a device type, click or scroll there. Rules do not hide anything: whoever is connected still sees the whole screen.", secondary: true))
        if let trouble { add(label("The rules cannot be read: \(trouble). Changing anything here replaces them.")) }

        section("Apps", "“Ask” shows a question on this Mac’s screen. Where several rules name an app, the strictest holds.")
        var rows = [header()]
        for (i, r) in p.rules.enumerated() {
            rows.append(ruleRow(r.name ?? r.app, r.name == nil ? nil : r.app, agents: r.agents, people: r.people, tag: i, optional: true,
                                extra: button("−", #selector(removeRule(_:)), id: String(i), small: true)))
        }
        rows.append(ruleRow("All other apps", nil, agents: p.agents, people: p.people, tag: RulesPane.others, optional: false))
        rows.append(ruleRow("When the app is not known", "Machines behind a capture card, where Matrix sees only the picture", agents: p.unknownAgents, people: p.unknownPeople, tag: RulesPane.unknown, optional: false))
        group(rows)
        add(hstack([button("Add App…", #selector(addApp)), button("Restore Standard Rules…", #selector(restore))]))
        add(label("Agents can never use Matrix itself or its alerts, so an agent cannot approve itself.", secondary: true))

        section("Approvals")
        let minutes = NSPopUpButton()
        for m in RulesPane.durations { minutes.addItem(withTitle: m < 60 ? "\(m) minutes" : m == 60 ? "1 hour" : "\(m / 60) hours"); minutes.lastItem?.tag = m }
        if !minutes.selectItem(withTag: Int(p.approvalMinutes)) { minutes.addItem(withTitle: "\(Int(p.approvalMinutes)) minutes"); minutes.lastItem?.tag = Int(p.approvalMinutes); minutes.select(minutes.lastItem) }
        minutes.target = self; minutes.action = #selector(durationChanged(_:))
        minutes.setAccessibilityLabel("An approval lasts")
        group([row("An approval lasts", "For one device and one app. It also ends when sharing restarts.", [minutes])])

        if let events = status?.appEvents, !events.isEmpty {
            section("Recent")
            group(events.prefix(8).map { e in
                let (symbol, tint, said): (String, NSColor, String) = switch e.outcome {
                case "approved": ("checkmark.circle", .systemGreen, "You allowed \(e.app)")
                case "always": ("checkmark.circle", .systemGreen, "You always allow \(e.app)")
                case "denied": ("xmark.circle", .systemRed, "You did not allow \(e.app)")
                case "unanswered": ("clock", .secondaryLabelColor, "Nobody answered about \(e.app)")
                case "asked": ("questionmark.circle", .systemOrange, "Asked to use \(e.app)")
                default: ("nosign", .systemRed, "Blocked from \(e.app)")
                }
                return row(symbol: symbol, tint: tint, said, "\(e.client) · \(SharingPane.ago(e.at))")
            })
        }
    }

    private static let others = 10_000, unknown = 10_001
    private static let durations = [5, 15, 30, 60, 240, 480]
    private static let column: CGFloat = 104

    private func header() -> NSView {
        let titles = ["Agents", "People"].map { t -> NSTextField in
            let l = NSTextField(labelWithString: t); l.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium); l.textColor = .secondaryLabelColor
            l.translatesAutoresizingMaskIntoConstraints = false; l.widthAnchor.constraint(equalToConstant: RulesPane.column).isActive = true
            return l
        }
        return row("App", nil, titles + [gap()])
    }
    private func gap() -> NSView { let v = NSView(); v.translatesAutoresizingMaskIntoConstraints = false; v.widthAnchor.constraint(equalToConstant: 28).isActive = true; return v }

    private func ruleRow(_ name: String, _ detail: String?, agents: AppPolicy.Decision?, people: AppPolicy.Decision?, tag: Int, optional: Bool, extra: NSButton? = nil) -> NSView {
        if let extra {
            extra.translatesAutoresizingMaskIntoConstraints = false; extra.widthAnchor.constraint(equalToConstant: 28).isActive = true
            extra.setAccessibilityLabel("Remove the rule for \(name)"); extra.toolTip = "Remove this rule"
        }
        return row(name, detail, [popup(agents, tag, .agents, optional, name), popup(people, tag, .people, optional, name), extra ?? gap()])
    }

    private func popup(_ value: AppPolicy.Decision?, _ tag: Int, _ audience: AppPolicy.Audience, _ optional: Bool, _ name: String) -> NSPopUpButton {
        let b = NSPopUpButton(); b.controlSize = .small; b.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        for (d, title) in [(AppPolicy.Decision.allow, "Allow"), (.ask, "Ask"), (.block, "Block")] {
            b.addItem(withTitle: title); b.lastItem?.representedObject = d.rawValue
        }
        // No rule for them: whatever “All other apps” says.
        if optional { b.menu?.addItem(.separator()); b.addItem(withTitle: "As others"); if value == nil { b.select(b.lastItem) } }
        if let value { b.selectItem(at: AppPolicy.Decision.allCases.firstIndex(of: value)!) }
        b.tag = tag; b.identifier = .init(audience.rawValue)
        b.target = self; b.action = #selector(decisionChanged(_:))
        b.translatesAutoresizingMaskIntoConstraints = false; b.widthAnchor.constraint(equalToConstant: RulesPane.column).isActive = true
        b.setAccessibilityLabel("\(audience == .agents ? "Agents" : "People") in \(name)")
        return b
    }

    private func change(_ what: (inout AppPolicy) -> Void) {
        var p = policy
        what(&p)
        do { try p.save(in: SharingService.serverDir); SharingService.reload() } catch { problem("The rules could not be saved", "\(error)") }
        redraw()
    }

    @objc private func decisionChanged(_ sender: NSPopUpButton) {
        guard let audience = sender.identifier.flatMap({ AppPolicy.Audience(rawValue: $0.rawValue) }) else { return }
        let d = (sender.selectedItem?.representedObject as? String).flatMap(AppPolicy.Decision.init)
        change { p in
            switch sender.tag {
            case RulesPane.others: if let d { if audience == .agents { p.agents = d } else { p.people = d } }
            case RulesPane.unknown: if let d { if audience == .agents { p.unknownAgents = d } else { p.unknownPeople = d } }
            default: if p.rules.indices.contains(sender.tag) { p.rules[sender.tag][audience] = d }
            }
        }
    }
    @objc private func durationChanged(_ sender: NSPopUpButton) { let m = sender.selectedTag(); change { $0.approvalMinutes = Double(m) } }
    @objc private func removeRule(_ sender: NSButton) {
        guard let i = sender.identifier.flatMap({ Int($0.rawValue) }) else { return }
        change { if $0.rules.indices.contains(i) { $0.rules.remove(at: i) } }
    }

    @objc private func addApp() {
        guard let w = view.window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]; panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"; panel.message = "Choose the apps to make a rule for. Agents will have to ask before using them."
        panel.beginSheetModal(for: w) { r in
            guard r == .OK else { return }
            self.change { p in
                for url in panel.urls {
                    let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
                    let id = Bundle(url: url)?.bundleIdentifier ?? name
                    if !p.rules.contains(where: { $0.app.lowercased() == id.lowercased() }) { p.rules.append(.init(app: id, name: name, agents: .ask)) }
                }
            }
        }
    }

    @objc private func restore() {
        guard let w = view.window else { return }
        let a = NSAlert(); a.messageText = "Replace your rules with the standard ones?"
        a.informativeText = "Agents ask before using Terminal and System Settings, and cannot use password managers. People are not restricted. Your own rules are lost."
        a.addButton(withTitle: "Replace").hasDestructiveAction = true; a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: w) { r in if r == .alertFirstButtonReturn { self.change { $0 = .standard } } }
    }
}

// MARK: - Agents

/// How an AI agent uses Macs through Matrix (`matrix-mcp`).
private final class AgentsPane: SharingPane {
    private var tool: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/matrix-mcp").path }

    override func signature(_ status: ServerStatus?) -> String {
        "\(SharingService.installed)|" + SharingService.clients().filter { $0.kind == "agent" }.map(\.name).joined(separator: ",") + "|" + (status?.viewers.filter { $0.kind == "agent" }.map(\.name) ?? []).joined()
    }

    override func draw(_ status: ServerStatus?) {
        add(label("Matrix includes an MCP server, matrix-mcp. Through it an AI agent can take screenshots of a Mac or machine you share, click, scroll, type and press keys, as a person at a viewer would.", secondary: true))

        section("1. Give the Agent the Tool", "On the computer where the agent runs. This can be this Mac or another one that has Matrix.")
        let path = tool.contains(" ") ? "'\(tool)'" : tool
        group([labelled("Claude Code", "claude mcp add matrix -- \(path)"),
               labelled("Other MCP clients", "{ \"mcpServers\": { \"matrix\": { \"command\": \"\(tool)\" } } }")])
        if !FileManager.default.isExecutableFile(atPath: tool) { add(label("This copy of Matrix was built without matrix-mcp; build the app with scripts/bundle to include it.", secondary: true)) }

        section("2. Pair It with This Mac", "Ask the agent to pair with this Mac. It either finds it on the network and asks you for the code this Mac shows, or takes a pairing link.")
        add(button("Pairing Link…", #selector(showDevices)))

        section("3. Decide What It May Use", "Agents ask before using Terminal and System Settings, and cannot use password managers, until you change that.")
        add(button("App Rules…", #selector(showRules)))

        section("Paired Agents")
        let agents = SharingService.clients().filter { $0.kind == "agent" }, online = Set(status?.viewers.map(\.name) ?? [])
        if agents.isEmpty { add(label("None yet.", secondary: true)) }
        else { group(agents.map { row(symbol: "sparkles", $0.name, online.contains($0.name) ? "Connected" : "Not connected") }) }
    }

    private func labelled(_ name: String, _ text: String) -> NSView {
        let l = NSTextField(labelWithString: name); l.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        let c = copyable(text, label: "command for \(name)")
        let s = NSStackView(views: [l, c]); s.orientation = .vertical; s.alignment = .leading; s.spacing = 4
        c.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
        return s
    }
    @objc private func showDevices() { show?(.devices) }
    @objc private func showRules() { show?(.rules) }
}

private final class FlippedStack: NSView { override var isFlipped: Bool { true } }

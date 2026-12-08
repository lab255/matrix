import AppKit
import Network
import MatrixClient
import MatrixProtocol
import MatrixCrypto

/// A Matrix server found on the local network (its `_matrix._tcp` Bonjour advertisement).
struct FoundServer: Equatable {
    var name: String
    var host: String
    var port: UInt16
    var serverKey: Data
    var tls: Bool
}

/// Home: where Macs are chosen. Favourites first, then the Macs used recently, then the ones on
/// the network that have not been paired yet, and a field for an address or pairing link. It is
/// the first item in the main window's sidebar, and where pairing codes are typed.
final class HomeView: NSView {
    /// `link` is whatever was typed: a pairing link, or an address (for a server across a VPN).
    enum Choice { case found(FoundServer), saved(SavedServer), link(String) }
    var onChoose: ((Choice) -> Void)?
    var onShareThisMac: (() -> Void)?
    /// The person typed a pairing code.
    var onCode: ((String) -> Void)?
    /// The saved list or what is on the network changed (the sidebar lists favourites too).
    var onChange: (() -> Void)?

    /// Keys of the servers open now, marked as open in the list; set by the app.
    var connected = Set<Data>() { didSet { if connected != oldValue { rebuild() } } }
    /// Servers this viewer has paired with, most recently used first.
    private(set) var saved = [SavedServer]()
    var favorites: [SavedServer] { saved.filter { $0.favorite == true } }
    private var servers = [FoundServer]()
    private var browser: NWBrowser?

    private let scroll = NSScrollView()
    private let column = NSStackView()
    private let addressField = NSTextField()
    private let banner = Banner()
    private let favoritesSection = Section(title: "Favourites")
    private let recentsSection = Section(title: "Recent")
    private let networkSection = Section(title: "On This Network")

    override init(frame: NSRect) {
        super.init(frame: frame)
        let title = NSTextField(labelWithString: "Connect to a Mac")
        title.font = .systemFont(ofSize: 26, weight: .bold)
        let subtitle = NSTextField(wrappingLabelWithString: "Choose a Mac you have used before, or one on this network. The first time, you type in a code that Mac shows.")
        subtitle.textColor = .secondaryLabelColor

        addressField.placeholderString = "Address or pairing link — eliots-mac-mini, 100.76.99.111, matrix://…"
        addressField.bezelStyle = .roundedBezel
        addressField.controlSize = .large
        addressField.font = .systemFont(ofSize: 14)
        addressField.target = self; addressField.action = #selector(useAddress)
        addressField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let connect = NSButton(title: "Connect", target: self, action: #selector(useAddress))
        connect.controlSize = .large; connect.bezelStyle = .rounded
        let addressRow = NSStackView(views: [addressField, connect]); addressRow.spacing = 8

        banner.onCode = { [weak self] in self?.onCode?($0) }

        let share = NSButton(title: "This Mac’s Sharing…", target: self, action: #selector(shareThisMac))
        share.bezelStyle = .inline

        column.orientation = .vertical; column.alignment = .leading; column.spacing = 14
        for v in [title, subtitle, addressRow, banner, favoritesSection, recentsSection, networkSection, share] as [NSView] {
            column.addArrangedSubview(v)
            if v !== title && v !== share { v.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
        }
        column.setCustomSpacing(4, after: title)
        column.setCustomSpacing(22, after: addressRow)
        column.setCustomSpacing(26, after: banner)
        column.edgeInsets = NSEdgeInsets(top: 28, left: 0, bottom: 28, right: 0)

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        column.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(column)
        scroll.documentView = doc
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        let wide = column.widthAnchor.constraint(equalTo: doc.widthAnchor, constant: -64); wide.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            column.topAnchor.constraint(equalTo: doc.topAnchor), column.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            column.centerXAnchor.constraint(equalTo: doc.centerXAnchor),
            column.widthAnchor.constraint(lessThanOrEqualToConstant: 720), wide,
        ])
        reload()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Read the saved list again and start looking for Macs on the network.
    func reload() {
        saved = loadSavedServers()
        startBrowsing()
        rebuild()
        onChange?()
    }

    func setStatus(_ text: String) { banner.setText(text) }
    func focusAddress() { window?.makeFirstResponder(addressField) }

    /// The server is showing a code: ask for it here.
    func askForCode(server: String) {
        banner.askForCode("Type the code shown on \(server)’s screen.")
    }
    func hideCode() { banner.hideCode() }

    /// The server with this key, if it is advertising on the local network right now.
    func found(key: String) -> FoundServer? {
        guard let k = Data(hex: key) else { return nil }
        return servers.first { $0.serverKey == k }
    }
    func isOnline(_ s: SavedServer) -> Bool { found(key: s.serverKey) != nil }
    func isOpen(_ s: SavedServer) -> Bool { Data(hex: s.serverKey).map(connected.contains) ?? false }

    private func startBrowsing() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_matrix._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap(HomeView.server).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            DispatchQueue.main.async {
                guard let self else { return }
                self.servers = found; self.rebuild(); self.onChange?()
            }
        }
        b.stateUpdateHandler = { [weak self] state in
            if case .failed(let e) = state { DispatchQueue.main.async { self?.setStatus("Cannot search the network: \(e)") } }
        }
        b.start(queue: .main)
        browser = b
    }

    private static func server(_ r: NWBrowser.Result) -> FoundServer? {
        guard case .service(let name, _, _, _) = r.endpoint, case .bonjour(let txt) = r.metadata,
              let pk = txt["pk"].flatMap({ Data(hex: $0) }), pk.count == DeviceIdentity.keyIDLength,
              let port = txt["port"].flatMap({ UInt16($0) }), let host = txt["host"] else { return nil }
        return FoundServer(name: name, host: host, port: port, serverKey: pk, tls: txt["tls"] == "1")
    }

    private static let ago: RelativeDateTimeFormatter = { let f = RelativeDateTimeFormatter(); f.unitsStyle = .full; return f }()

    private func detail(_ s: SavedServer) -> String {
        var parts = [String]()
        if s.needsRepairing { parts.append("Pair again: security update") }
        else if isOpen(s) { parts.append("Open") } else if isOnline(s) { parts.append("Online") }
        if let d = s.lastUsed { parts.append("used \(Self.ago.localizedString(for: d, relativeTo: Date()))") }
        parts.append(s.hosts.joined(separator: ", "))
        return parts.joined(separator: " · ")
    }

    private func rebuild() {
        let favs = favorites, recents = saved.filter { $0.favorite != true }
        favoritesSection.set(favs.map { s in
            let row = MacRow(name: s.name ?? s.host, detail: detail(s), state: isOpen(s) ? .open : isOnline(s) ? .online : .offline)
            row.addButton(symbol: "star.fill", tint: .systemYellow, tip: "Remove from Favourites") { [weak self] in self?.favorite(s, false) }
            row.connectTitle = isOpen(s) ? "Show" : "Connect"
            row.onConnect = { [weak self] in self?.onChoose?(.saved(s)) }
            row.menu = savedMenu(s)
            return row
        }, empty: "Star a Mac below to keep it here.")
        recentsSection.set(recents.map { s in
            let row = MacRow(name: s.name ?? s.host, detail: detail(s), state: isOpen(s) ? .open : isOnline(s) ? .online : .offline)
            row.addButton(symbol: "star", tint: .secondaryLabelColor, tip: "Add to Favourites") { [weak self] in self?.favorite(s, true) }
            row.addButton(symbol: "xmark", tint: .secondaryLabelColor, tip: "Remove from Recent") { [weak self] in self?.remove(s) }
            row.connectTitle = isOpen(s) ? "Show" : "Connect"
            row.onConnect = { [weak self] in self?.onChoose?(.saved(s)) }
            row.menu = savedMenu(s)
            return row
        }, empty: saved.isEmpty ? "None yet. Macs you connect to are kept here, and need no code next time." : "Every Mac you have used is a favourite.")

        // Found on the network and not paired yet (a paired Mac is listed once, above).
        let savedKeys = Set(saved.compactMap { Data(hex: $0.serverKey) })
        let fresh = servers.filter { !savedKeys.contains($0.serverKey) }
        networkSection.set(fresh.map { f in
            // Anyone on the network can advertise any name. One that copies a Mac paired above, under
            // another key, is either that Mac reinstalled or something posing as it: say so before a code is typed.
            let copied = saved.contains { ($0.name ?? "").compare(f.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            let row = MacRow(name: f.name,
                             detail: copied ? "Not the “\(f.name)” you paired with (different key), unless it was reinstalled · \(f.host)" : "Not paired yet · \(f.host)",
                             state: .online)
            if copied { row.warn() }
            row.connectTitle = "Pair…"
            row.onConnect = { [weak self] in self?.onChoose?(.found(f)) }
            return row
        }, empty: servers.isEmpty ? "Searching… Macs across a VPN do not appear here: type their address above." : "No other Macs found.")
    }

    private func savedMenu(_ s: SavedServer) -> NSMenu {
        let m = NSMenu()
        m.addItem(MenuAction(isOpen(s) ? "Show" : "Connect") { [weak self] in self?.onChoose?(.saved(s)) })
        m.addItem(.separator())
        if s.favorite == true { m.addItem(MenuAction("Remove from Favourites") { [weak self] in self?.favorite(s, false) }) }
        else { m.addItem(MenuAction("Add to Favourites") { [weak self] in self?.favorite(s, true) }) }
        m.addItem(MenuAction("Forget This Mac") { [weak self] in self?.remove(s) })
        return m
    }

    func favorite(_ s: SavedServer, _ on: Bool) { setFavorite(key: s.serverKey, on); reload() }

    /// Taken off the list. The Mac still knows this one, so connecting by address later needs no code;
    /// to stop that, unpair it in that Mac's Matrix Status.
    func remove(_ s: SavedServer) { forgetServer(key: s.serverKey); reload() }

    @objc private func shareThisMac() { onShareThisMac?() }

    @objc private func useAddress() {
        let link = addressField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty else { focusAddress(); return }
        onChoose?(.link(link))
    }
}

// MARK: - pieces

/// A titled group of rows on Home.
private final class Section: NSStackView {
    private let rows = NSStackView()
    private let empty = NSTextField(wrappingLabelWithString: "")

    init(title: String) {
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 8
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        rows.orientation = .vertical; rows.alignment = .leading; rows.spacing = 6
        empty.textColor = .tertiaryLabelColor; empty.font = .systemFont(ofSize: 12)
        addArrangedSubview(heading); addArrangedSubview(rows); addArrangedSubview(empty)
        rows.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ new: [MacRow], empty text: String) {
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for r in new {
            rows.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
        empty.stringValue = text
        empty.isHidden = !new.isEmpty
    }
}

/// One Mac on Home: an icon with its state, name and details, a few small buttons, and Connect.
/// Clicking anywhere on the row connects too.
final class MacRow: NSView {
    enum State { case open, online, offline }
    var onConnect: (() -> Void)?
    var connectTitle = "Connect" { didSet { connect.title = connectTitle } }
    private let stack = NSStackView()
    private let detailLabel: NSTextField
    private let connect = NSButton(title: "Connect", target: nil, action: nil)
    private var actions = [() -> Void]()
    private var hovering = false { didSet { updateBackground() } }

    init(name: String, detail: String, state: State) {
        detailLabel = NSTextField(labelWithString: detail)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1

        let icon = NSImageView(image: NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 22, weight: .regular)
        icon.contentTintColor = state == .offline ? .tertiaryLabelColor : .controlAccentColor
        let dot = StatusDot(color: state == .open ? .systemGreen : state == .online ? .systemGreen.withAlphaComponent(0.55) : .clear)
        dot.toolTip = state == .open ? "Open now" : state == .online ? "Online on this network" : "Not seen on this network (it may still be reachable over a VPN)"
        let iconBox = NSView(); iconBox.translatesAutoresizingMaskIntoConstraints = false
        icon.translatesAutoresizingMaskIntoConstraints = false; dot.translatesAutoresizingMaskIntoConstraints = false
        iconBox.addSubview(icon); iconBox.addSubview(dot)
        NSLayoutConstraint.activate([
            iconBox.widthAnchor.constraint(equalToConstant: 34), iconBox.heightAnchor.constraint(equalToConstant: 30),
            icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor), icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),
            dot.trailingAnchor.constraint(equalTo: iconBox.trailingAnchor), dot.bottomAnchor.constraint(equalTo: iconBox.bottomAnchor),
        ])

        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .systemFont(ofSize: 11); detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        for l in [nameLabel, detailLabel] { l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let text = NSStackView(views: [nameLabel, detailLabel]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 2
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)

        connect.target = self; connect.action = #selector(connectPressed)
        connect.bezelStyle = .rounded
        stack.orientation = .horizontal; stack.spacing = 10; stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        stack.addArrangedSubview(iconBox); stack.addArrangedSubview(text); stack.addArrangedSubview(spacer); stack.addArrangedSubview(connect)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        updateBackground()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// A small borderless symbol button, placed before Connect.
    func addButton(symbol: String, tint: NSColor, tip: String, _ action: @escaping () -> Void) {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(), target: self, action: #selector(buttonPressed(_:)))
        b.isBordered = false; b.contentTintColor = tint; b.toolTip = tip
        b.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        b.tag = actions.count
        actions.append(action)
        stack.insertArrangedSubview(b, at: stack.arrangedSubviews.count - 1)
    }

    /// Something about this Mac needs a second look before connecting.
    func warn() { detailLabel.textColor = .systemOrange }

    @objc private func buttonPressed(_ sender: NSButton) { actions[sender.tag]() }
    @objc private func connectPressed() { onConnect?() }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onConnect?() }
    }
    override func viewDidChangeEffectiveAppearance() { updateBackground() }

    private func updateBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (hovering ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.12) : NSColor.controlBackgroundColor).cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

/// Progress and problems while connecting, and the pairing code field when a Mac asks for one.
private final class Banner: NSView {
    var onCode: ((String) -> Void)?
    private let label = NSTextField(wrappingLabelWithString: "")
    private let codeField = NSTextField()
    private let codeRow: NSStackView

    override init(frame: NSRect) {
        codeField.placeholderString = "123 456"
        codeField.font = .monospacedDigitSystemFont(ofSize: 22, weight: .medium)
        codeField.alignment = .center
        codeField.bezelStyle = .roundedBezel
        codeField.translatesAutoresizingMaskIntoConstraints = false
        codeField.widthAnchor.constraint(equalToConstant: 150).isActive = true
        let pair = NSButton(title: "Pair", target: nil, action: nil)
        pair.bezelStyle = .rounded; pair.controlSize = .large; pair.keyEquivalent = "\r"
        codeRow = NSStackView(views: [codeField, pair]); codeRow.spacing = 8
        super.init(frame: frame)
        codeField.target = self; codeField.action = #selector(send)
        pair.target = self; pair.action = #selector(send)
        wantsLayer = true; layer?.cornerRadius = 10
        label.font = .systemFont(ofSize: 13)
        let stack = NSStackView(views: [label, codeRow]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
        ])
        codeRow.isHidden = true
        isHidden = true
        updateBackground()
    }
    required init?(coder: NSCoder) { fatalError() }

    func setText(_ text: String) {
        label.stringValue = text
        isHidden = text.isEmpty && codeRow.isHidden
    }
    func askForCode(_ text: String) {
        codeField.stringValue = ""
        codeRow.isHidden = false
        setText(text)
        window?.makeFirstResponder(codeField)
    }
    func hideCode() { codeRow.isHidden = true; setText(label.stringValue) }

    @objc private func send() {
        let typed = codeField.stringValue
        if !typed.isEmpty { onCode?(typed) }
    }
    override func viewDidChangeEffectiveAppearance() { updateBackground() }
    private func updateBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.1).cgColor
        }
    }
}

/// A small filled circle: online, open, controlled.
final class StatusDot: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    init(color: NSColor, size: CGFloat = 9) {
        self.color = color
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size).isActive = true
        heightAnchor.constraint(equalToConstant: size).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        guard color != .clear else { return }
        color.setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5)).fill()
    }
}

/// A menu item that runs a closure.
final class MenuAction: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}

final class FlippedView: NSView { override var isFlipped: Bool { true } }

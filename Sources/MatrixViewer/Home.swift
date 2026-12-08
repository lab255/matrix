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
    /// How the latest attempt to connect to a Mac is going, shown on its row.
    enum Attempt: Equatable { case connecting, failed(String) }
    var onChoose: ((Choice) -> Void)?
    var onShareThisMac: (() -> Void)?
    /// The person typed a pairing code.
    var onCode: ((String) -> Void)?
    /// Cancel was pressed on the connection being made (or on its code).
    var onCancel: (() -> Void)?
    /// The saved list or what is on the network changed (the sidebar lists favourites too).
    var onChange: (() -> Void)?

    /// Keys of the servers open now, marked as open in the list; set by the app.
    var connected = Set<Data>() { didSet { if connected != oldValue { rebuild() } } }
    /// Servers this viewer has paired with, most recently used first.
    private(set) var saved = [SavedServer]()
    var favorites: [SavedServer] { saved.filter { $0.favorite == true } }
    /// Attempts under way or failed, by the Mac's key (hex).
    private(set) var attempts = [String: Attempt]()
    private var servers = [FoundServer]()
    private var browser: NWBrowser?

    private let scroll = NSScrollView()
    private let column = NSStackView()
    private let addressField = NSTextField()
    private let banner = Banner()
    private let favoritesSection = Section(title: "Favourites")
    private let recentsSection = Section(title: "Recent")
    private let networkSection = Section(title: "On This Network")
    /// Passing messages over Home (a Mac forgotten, with Undo).
    private let hud = HUDOverlay()

    override init(frame: NSRect) {
        super.init(frame: frame)
        let title = NSTextField(labelWithString: "Connect to a Mac")
        title.font = .preferredFont(forTextStyle: .largeTitle).withWeight(.bold)
        title.setAccessibilityRole(.staticText)
        let subtitle = NSTextField(wrappingLabelWithString: "Choose a Mac you have used before, or one on this network. The first time, you type in a code that Mac shows.")
        subtitle.font = .preferredFont(forTextStyle: .body)
        subtitle.textColor = .secondaryLabelColor

        addressField.placeholderString = "Address or pairing link — eliots-mac-mini, 100.76.99.111, matrix://…"
        addressField.bezelStyle = .roundedBezel
        addressField.controlSize = .large
        addressField.font = .preferredFont(forTextStyle: .body)
        addressField.target = self; addressField.action = #selector(useAddress)
        addressField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addressField.setAccessibilityLabel("Address or pairing link")
        let connect = NSButton(title: "Connect", target: self, action: #selector(useAddress))
        connect.controlSize = .large; connect.bezelStyle = .rounded
        let addressRow = NSStackView(views: [addressField, connect]); addressRow.spacing = 8

        banner.onCode = { [weak self] in self?.onCode?($0) }
        banner.onCancel = { [weak self] in self?.onCancel?() }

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
        addSubview(hud)
        let wide = column.widthAnchor.constraint(equalTo: doc.widthAnchor, constant: -64); wide.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            hud.topAnchor.constraint(equalTo: topAnchor), hud.bottomAnchor.constraint(equalTo: bottomAnchor),
            hud.leadingAnchor.constraint(equalTo: leadingAnchor), hud.trailingAnchor.constraint(equalTo: trailingAnchor),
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

    func focusAddress() { window?.makeFirstResponder(addressField) }

    // MARK: the banner

    /// A connection is being made: what it is doing, with a way to give it up.
    func showProgress(_ text: String) { banner.show(.progress(text)) }
    /// A connection failed. `retry` asks for the same Mac again.
    func showError(_ failure: ConnectionFailure, retry: (() -> Void)?) {
        banner.show(.failure(failure, retry: retry))
        HUD.announce("\(failure.title). \(failure.text)", in: self)
    }
    /// Something about what was typed into the address field.
    func showNote(_ text: String) { banner.show(.note(text)); HUD.announce(text, in: self) }
    func clearBanner() { banner.show(.none) }

    /// The server is showing a code: ask for it here.
    func askForCode(server: String) {
        banner.show(.code(server: server, checking: false))
        HUD.announce("Type the code shown on \(server)’s screen.", in: self)
    }
    /// Put the keyboard in the first box of the code (Home has just come on show for it).
    func focusCode() { banner.focusCode() }
    /// The code is being checked with the Mac that showed it.
    func showPairing() { banner.checkingCode() }
    func hideCode() { banner.hideCode() }

    /// How the attempt to connect to the Mac with this key is going; nil once it is in, or given up.
    func setAttempt(_ key: String, _ attempt: Attempt?) {
        guard attempts[key] != attempt else { return }
        attempts[key] = attempt
        rebuild()
        onChange?()
    }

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
                guard let self, self.servers != found else { return }
                self.servers = found; self.rebuild(); self.onChange?()
            }
        }
        b.stateUpdateHandler = { [weak self] state in
            if case .failed(let e) = state { DispatchQueue.main.async { self?.showNote("Cannot search the network: \(e)") } }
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

    /// The second line of a saved Mac's row (also shown on its page in the sidebar).
    func detail(_ s: SavedServer) -> String {
        var parts = [String]()
        if s.needsRepairing { parts.append("Pair again: security update") }
        else if isOpen(s) { parts.append("Open") } else if isOnline(s) { parts.append("Online") }
        if let d = s.lastUsed { parts.append("used \(Self.ago.localizedString(for: d, relativeTo: Date()))") }
        parts.append(s.hosts.joined(separator: ", "))
        return parts.joined(separator: " · ")
    }

    private func model(_ s: SavedServer) -> MacRow.Model {
        MacRow.Model(id: s.serverKey, name: s.name ?? s.host, detail: detail(s),
                     state: isOpen(s) ? .open : isOnline(s) ? .online : .offline,
                     attempt: attempts[s.serverKey], connectTitle: isOpen(s) ? "Show" : "Connect",
                     starred: s.favorite == true,
                     onConnect: { [weak self] in self?.onChoose?(.saved(s)) },
                     onStar: { [weak self] in self?.favorite(s, s.favorite != true) },
                     menu: { [weak self] in self?.savedMenu(s) })
    }

    /// Bring the lists up to date. Rows are kept and updated in place (each is known by its Mac's
    /// key), so one that is being pointed at or has the keyboard stays as it is when the network changes.
    private func rebuild() {
        favoritesSection.set(favorites.map(model), empty: "Star a Mac below to keep it here.")
        recentsSection.set(saved.filter { $0.favorite != true }.map(model),
                           empty: saved.isEmpty ? "None yet. Macs you connect to are kept here, and need no code next time." : "Every Mac you have used is a favourite.")

        // Found on the network and not paired yet (a paired Mac is listed once, above).
        let savedKeys = Set(saved.compactMap { Data(hex: $0.serverKey) })
        let fresh = servers.filter { !savedKeys.contains($0.serverKey) }
        networkSection.set(fresh.map { f in
            // Anyone on the network can advertise any name. One that copies a Mac paired above, under
            // another key, is either that Mac reinstalled or something posing as it: say so before a code is typed.
            let copied = saved.contains { ($0.name ?? "").compare(f.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            return MacRow.Model(id: f.serverKey.hex, name: f.name,
                                detail: copied ? "Not the “\(f.name)” you paired with (different key), unless it was reinstalled · \(f.host)" : "Not paired yet · \(f.host)",
                                state: .online, warning: copied, attempt: attempts[f.serverKey.hex], connectTitle: "Pair…",
                                onConnect: { [weak self] in self?.onChoose?(.found(f)) })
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

    /// Taken off the list, with a moment to undo it. The Mac still knows this one, so connecting
    /// by address later needs no code; to stop that, unpair it in that Mac's Matrix Status.
    func remove(_ s: SavedServer) {
        forgetServer(key: s.serverKey)
        attempts[s.serverKey] = nil
        reload()
        hud.flash(HUDMessage(symbol: "trash", text: "Forgot “\(s.name ?? s.host)”",
                             buttons: [.init(title: "Undo") { [weak self] in
                                 restoreServer(s)
                                 self?.reload()
                                 self?.hud.endFlash()
                             }]), for: 7)
    }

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
    private var byID = [String: MacRow]()

    init(title: String) {
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 8
        let heading = NSTextField(labelWithString: title)
        heading.font = .preferredFont(forTextStyle: .title3).withWeight(.semibold)
        rows.orientation = .vertical; rows.alignment = .leading; rows.spacing = 6
        empty.textColor = .secondaryLabelColor; empty.font = .preferredFont(forTextStyle: .callout)
        addArrangedSubview(heading); addArrangedSubview(rows); addArrangedSubview(empty)
        rows.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        rows.setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Show these Macs, in this order. A row already there for a Mac is updated, not replaced.
    func set(_ models: [MacRow.Model], empty text: String) {
        let wanted = Set(models.map(\.id))
        for (id, row) in byID where !wanted.contains(id) { row.removeFromSuperview(); byID[id] = nil }
        for (i, m) in models.enumerated() {
            let row: MacRow
            if let old = byID[m.id] {
                row = old
                row.apply(m)
            } else {
                row = MacRow(m)
                byID[m.id] = row
            }
            if rows.arrangedSubviews.indices.contains(i), rows.arrangedSubviews[i] === row { continue }
            if row.superview != nil { rows.removeArrangedSubview(row); row.removeFromSuperview() }
            rows.insertArrangedSubview(row, at: i)
            row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
        rows.isHidden = models.isEmpty
        empty.stringValue = text
        empty.isHidden = !models.isEmpty
    }
}

/// One Mac on Home: an icon with its state, name and details, a star, and Connect. The whole row
/// is a button: clicking it connects, and so does Return or Space when Tab has brought the
/// keyboard to it.
final class MacRow: NSView {
    enum State { case open, online, offline }

    struct Model {
        /// What makes this the same row next time the list is rebuilt: the Mac's key.
        var id: String
        var name: String
        var detail: String
        var state: State
        /// Something about this Mac needs a second look before connecting.
        var warning = false
        var attempt: HomeView.Attempt?
        var connectTitle = "Connect"
        /// Whether it is a favourite; nil for a Mac that cannot be starred yet (not paired).
        var starred: Bool?
        var onConnect: () -> Void
        var onStar: (() -> Void)?
        var menu: (() -> NSMenu?)?
    }

    private var model: Model
    private let stack = NSStackView()
    private let icon = NSImageView()
    private let dot = StatusDot(.none)
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailIcon = NSImageView()
    private let detailLabel = NSTextField(labelWithString: "")
    private let star = NSButton()
    private let connect = NSButton(title: "Connect", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private var hovering = false { didSet { if hovering != oldValue { updateBackground() } } }
    private var pressed = false { didSet { if pressed != oldValue { updateBackground() } } }

    init(_ model: Model) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10; layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        focusRingType = .exterior

        icon.image = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(textStyle: .title1)
        let iconBox = NSView(); iconBox.translatesAutoresizingMaskIntoConstraints = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        iconBox.addSubview(icon); iconBox.addSubview(dot)
        NSLayoutConstraint.activate([
            iconBox.widthAnchor.constraint(equalToConstant: 36), iconBox.heightAnchor.constraint(equalToConstant: 30),
            icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor), icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),
            dot.trailingAnchor.constraint(equalTo: iconBox.trailingAnchor), dot.bottomAnchor.constraint(equalTo: iconBox.bottomAnchor),
        ])

        nameLabel.font = .preferredFont(forTextStyle: .headline)
        nameLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .preferredFont(forTextStyle: .subheadline); detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailIcon.symbolConfiguration = .init(textStyle: .subheadline)
        detailIcon.setContentHuggingPriority(.required, for: .horizontal)
        for l in [nameLabel, detailLabel] { l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let detailRow = NSStackView(views: [detailIcon, detailLabel]); detailRow.spacing = 4; detailRow.alignment = .centerY
        let text = NSStackView(views: [nameLabel, detailRow]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 2
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)

        star.isBordered = false; star.title = ""
        star.symbolConfiguration = .init(textStyle: .body)
        star.target = self; star.action = #selector(starPressed)
        connect.target = self; connect.action = #selector(connectPressed)
        connect.bezelStyle = .rounded
        // The row itself is the button, for VoiceOver and the keyboard; this one would only say it twice.
        connect.setAccessibilityElement(false)
        connect.refusesFirstResponder = true
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityElement(false)

        stack.orientation = .horizontal; stack.spacing = 10; stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        for v in [iconBox, text, spacer, star, spinner, connect] { stack.addArrangedSubview(v) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        apply(model)
        updateBackground()
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ m: Model) {
        model = m
        nameLabel.stringValue = m.name
        icon.contentTintColor = m.state == .offline ? .tertiaryLabelColor : .controlAccentColor
        dot.indicator = m.state == .open ? .open : m.state == .online ? .online : .none
        dot.toolTip = m.state == .open ? "Open now" : m.state == .online ? "Online on this network" : nil
        toolTip = m.state == .offline ? "Not seen on this network (it may still be reachable over a VPN)" : nil

        // The second line: how the attempt is going while there is one, otherwise the Mac's details.
        let stateWord: String
        switch m.attempt {
        case .connecting?:
            detailLabel.stringValue = "Connecting…"; detailIcon.isHidden = true
            stateWord = "connecting"
        case .failed(let why)?:
            detailLabel.stringValue = why
            detailIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Failed")
            detailIcon.contentTintColor = .systemOrange; detailIcon.isHidden = false
            stateWord = "could not connect: \(why)"
        case nil:
            detailLabel.stringValue = m.detail
            detailIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Warning")
            detailIcon.contentTintColor = .systemOrange; detailIcon.isHidden = !m.warning
            stateWord = (m.state == .open ? "open" : m.state == .online ? "online" : "not on this network") + (m.warning ? ", warning" : "")
        }
        detailLabel.toolTip = detailLabel.stringValue
        let busy = m.attempt == .connecting
        connect.isHidden = busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        spinner.isHidden = !busy
        connect.title = m.connectTitle

        star.isHidden = m.starred == nil
        if let starred = m.starred {
            let tip = starred ? "Remove from Favourites" : "Add to Favourites"
            star.image = NSImage(systemSymbolName: starred ? "star.fill" : "star", accessibilityDescription: tip)
            star.contentTintColor = starred ? .systemYellow : .secondaryLabelColor
            star.toolTip = tip
            star.setAccessibilityLabel(tip)
        }

        setAccessibilityLabel("\(m.name), \(stateWord)")
        setAccessibilityHelp(m.attempt == nil ? "\(m.connectTitle.replacingOccurrences(of: "…", with: "")). \(m.detail)" : m.detail)
        var actions = [NSAccessibilityCustomAction]()
        if let starred = m.starred {
            actions.append(NSAccessibilityCustomAction(name: starred ? "Remove from Favourites" : "Add to Favourites") { [weak self] in self?.model.onStar?(); return true })
        }
        setAccessibilityCustomActions(actions)
    }

    override func menu(for event: NSEvent) -> NSMenu? { model.menu?() }

    @objc private func starPressed() { model.onStar?() }
    @objc private func connectPressed() { if model.attempt != .connecting { model.onConnect() } }
    override func accessibilityPerformPress() -> Bool { connectPressed(); return true }

    // The keyboard: Tab reaches each row, and Return or Space presses it.
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill() }
    override var focusRingMaskBounds: NSRect { bounds }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76, 49: connectPressed()           // Return, Enter, Space
        default: super.keyDown(with: event)
        }
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false; pressed = false }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        let inside = pressed && bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if inside { connectPressed() }
    }
    override func viewDidChangeEffectiveAppearance() { updateBackground() }

    private func updateBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = NSColor.selectedContentBackgroundColor
            layer?.backgroundColor = (pressed ? tint.withAlphaComponent(0.22) : hovering ? tint.withAlphaComponent(0.12) : NSColor.controlBackgroundColor).cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

/// What is going on with the connection being made from Home, in one of three looks: progress
/// (a spinner, and Cancel), the pairing code (six boxes), or a failure (a warning, and Try Again).
private final class Banner: NSView {
    enum Content {
        case none
        case progress(String)
        case code(server: String, checking: Bool)
        case failure(ConnectionFailure, retry: (() -> Void)?)
        case note(String)
    }

    var onCode: ((String) -> Void)?
    var onCancel: (() -> Void)?
    private var content = Content.none
    private var retry: (() -> Void)?
    private let spinner = NSProgressIndicator()
    private let icon = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let textLabel = NSTextField(wrappingLabelWithString: "")
    private let code = CodeEntryView()
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private let again = NSButton(title: "Try Again", target: nil, action: nil)
    private let dismiss = NSButton()
    private var tint = NSColor.controlAccentColor

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.cornerRadius = 10; layer?.cornerCurve = .continuous
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityElement(false)
        icon.symbolConfiguration = .init(textStyle: .title2)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        textLabel.font = .preferredFont(forTextStyle: .body)
        for l in [titleLabel, textLabel] { l.isSelectable = false; l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        code.onComplete = { [weak self] in self?.onCode?($0) }
        code.onCancel = { [weak self] in self?.onCancel?() }
        let text = NSStackView(views: [titleLabel, textLabel, code]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 4
        text.setCustomSpacing(12, after: textLabel)

        cancel.target = self; cancel.action = #selector(cancelPressed); cancel.bezelStyle = .rounded
        again.target = self; again.action = #selector(againPressed); again.bezelStyle = .rounded
        dismiss.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Dismiss")
        dismiss.symbolConfiguration = .init(textStyle: .callout).applying(.init(scale: .small))
        dismiss.isBordered = false; dismiss.contentTintColor = .secondaryLabelColor; dismiss.toolTip = "Dismiss"
        dismiss.target = self; dismiss.action = #selector(dismissPressed)
        for b in [cancel, again, dismiss] {
            b.setContentCompressionResistancePriority(.required, for: .horizontal)
            b.setContentHuggingPriority(.required, for: .horizontal)
        }

        let leading = NSStackView(views: [spinner, icon]); leading.setHuggingPriority(.required, for: .horizontal)
        // The text takes all the width the buttons leave, so they sit at the far end and it only
        // wraps when it has to.
        text.setHuggingPriority(.init(1), for: .horizontal)
        for l in [titleLabel, textLabel] { l.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true }
        let stack = NSStackView(views: [leading, text, cancel, again, dismiss]); stack.orientation = .horizontal; stack.alignment = .centerY; stack.spacing = 10
        stack.distribution = .fill
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        setAccessibilityRole(.group)
        setAccessibilityLabel("Connection")
        show(.none)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ new: Content) {
        let wasHidden = isHidden
        content = new
        retry = nil
        var title: String?, text = "", symbol: String?, busy = false, showsCode = false, canCancel = false, canDismiss = false
        tint = .controlAccentColor
        switch new {
        case .none: break
        case .progress(let what):
            text = what; busy = true; canCancel = true
        case .code(let server, let checking):
            title = checking ? "Pairing with \(server)…" : "Type the code shown on \(server)’s screen"
            text = checking ? "The two Macs are checking that they have the same code." : "The code is used once, to make sure this is the Mac you mean."
            symbol = checking ? nil : "lock.shield"; busy = checking; showsCode = true; canCancel = true
            if !checking { code.reset() }           // asked, or asked again: start with empty boxes
            code.isEnabled = !checking
        case .failure(let f, let again):
            title = f.title; text = f.text; symbol = f.symbol; tint = f.tint; retry = again; canDismiss = true
        case .note(let what):
            text = what; symbol = "exclamationmark.triangle.fill"; tint = .systemOrange; canDismiss = true
        }
        if case .none = new { isHidden = true } else { isHidden = false }
        titleLabel.stringValue = title ?? ""; titleLabel.isHidden = title == nil
        textLabel.stringValue = text
        textLabel.textColor = title == nil ? .labelColor : .secondaryLabelColor
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        spinner.isHidden = !busy
        icon.isHidden = symbol == nil
        if let symbol { icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil); icon.contentTintColor = tint }
        if !showsCode { code.reset() }
        code.isHidden = !showsCode
        cancel.isHidden = !canCancel
        again.isHidden = retry == nil
        dismiss.isHidden = !canDismiss
        updateBackground()
        if wasHidden && !isHidden {
            alphaValue = 0
            NSAnimationContext.runAnimationGroup { $0.duration = HUD.appear; animator().alphaValue = 1 }
        }
    }

    func focusCode() { if case .code(_, false) = content { code.focus() } }

    /// The code went to the Mac: the boxes stay, greyed, while it is checked.
    func checkingCode() {
        if case .code(let server, _) = content { show(.code(server: server, checking: true)) }
    }

    /// The pairing is over, one way or the other: the boxes go, and whatever comes next replaces them.
    func hideCode() {
        if case .code = content { show(.none) }
    }

    @objc private func cancelPressed() { onCancel?() }
    @objc private func againPressed() { let r = retry; show(.none); r?() }
    @objc private func dismissPressed() { show(.none) }

    override func viewDidChangeEffectiveAppearance() { updateBackground() }
    private func updateBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = tint.withAlphaComponent(0.12).cgColor
            // With more contrast asked for, an outline in the same colour marks the banner off from the page.
            layer?.borderWidth = HUD.increaseContrast ? 1 : 0
            layer?.borderColor = tint.cgColor
        }
    }
}

/// The pairing code, as six boxes of one digit each, grouped three and three as the other Mac
/// shows it. Typing moves on to the next box, Backspace goes back, a pasted code ("123 456")
/// fills them all, and the sixth digit sends it.
final class CodeEntryView: NSView, NSTextFieldDelegate {
    var onComplete: ((String) -> Void)?
    var onCancel: (() -> Void)?
    private var digits = [Int?](repeating: nil, count: PairingCode.length)
    private var boxes = [DigitBox]()
    var isEnabled = true { didSet { boxes.forEach { $0.field.isEnabled = isEnabled; $0.alphaValue = isEnabled ? 1 : 0.5 } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let row = NSStackView(); row.orientation = .horizontal; row.spacing = 6
        for i in 0..<PairingCode.length {
            let box = DigitBox()
            box.field.delegate = self
            box.field.tag = i
            box.field.setAccessibilityLabel("Digit \(i + 1) of \(PairingCode.length)")
            boxes.append(box)
            row.addArrangedSubview(box)
            if i == PairingCode.length / 2 - 1 { row.setCustomSpacing(18, after: box) }
        }
        // Tab leaves the code as a whole; inside it, the digits move the boxes along.
        for (i, box) in boxes.enumerated() where i + 1 < boxes.count { box.field.nextKeyView = boxes[i + 1].field }
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Pairing code, six digits")
        setAccessibilityChildren(boxes.map(\.field))
    }
    required init?(coder: NSCoder) { fatalError() }

    func reset() {
        digits = .init(repeating: nil, count: PairingCode.length)
        write()
    }

    func focus() { focus(digits.firstIndex(of: nil) ?? 0) }
    private func focus(_ i: Int) {
        guard boxes.indices.contains(i) else { return }
        window?.makeFirstResponder(boxes[i].field)
    }
    private func write() {
        for (box, d) in zip(boxes, digits) {
            let s = d.map(String.init) ?? ""
            if box.field.stringValue != s { box.field.stringValue = s }
        }
    }

    func controlTextDidChange(_ note: Notification) {
        guard let field = note.object as? NSTextField else { return }
        let i = field.tag
        var text = field.stringValue
        // A digit typed beside the one already in the box replaces it.
        if text.count == 2, let old = digits[i].map(String.init) {
            if text.hasPrefix(old) { text.removeFirst() } else if text.hasSuffix(old) { text.removeLast() }
        }
        guard !PairingCode.digits(in: text).isEmpty else {
            digits[i] = nil                         // deleted, or not a digit
            write()
            return
        }
        let result = PairingCode.entering(text, at: i, into: digits)
        digits = result.boxes.map { $0 }
        write()
        if let next = result.next {
            focus(next)
        } else if let code = PairingCode.code(digits) {
            window?.makeFirstResponder(nil)
            onComplete?(code)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let i = control.tag
        switch selector {
        case #selector(NSResponder.deleteBackward(_:)):
            // In an empty box, Backspace takes the digit before it.
            guard digits[i] == nil, i > 0 else { return false }
            digits[i - 1] = nil; write(); focus(i - 1)
            return true
        case #selector(NSResponder.moveLeft(_:)): focus(i - 1); return true
        case #selector(NSResponder.moveRight(_:)): focus(i + 1); return true
        case #selector(NSResponder.insertNewline(_:)):
            if let code = PairingCode.code(digits) { window?.makeFirstResponder(nil); onComplete?(code) } else { NSSound.beep() }
            return true
        case #selector(NSResponder.cancelOperation(_:)): onCancel?(); return true
        default: return false
        }
    }
}

/// One box of the pairing code: a rounded well with a single large digit, outlined in the accent
/// colour while it has the keyboard.
private final class DigitBox: NSView {
    let field = DigitField(string: "")
    private var focused = false { didSet { if focused != oldValue { updateLook() } } }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8; layer?.cornerCurve = .continuous
        field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.alignment = .center
        field.font = .monospacedDigitSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .title1).pointSize, weight: .medium)
        field.onFocus = { [weak self] in self?.focused = $0 }
        field.translatesAutoresizingMaskIntoConstraints = false
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 40), heightAnchor.constraint(equalToConstant: 48),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
        ])
        updateLook()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) { if field.isEnabled { window?.makeFirstResponder(field) } }
    override func viewDidChangeEffectiveAppearance() { updateLook() }

    private func updateLook() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            layer?.borderWidth = focused ? 2 : 1
            layer?.borderColor = (focused ? NSColor.controlAccentColor : HUD.increaseContrast ? NSColor.labelColor : NSColor.separatorColor).cgColor
        }
    }
}

/// A text field that says when it gets and loses the keyboard.
final class DigitField: NSTextField {
    var onFocus: ((Bool) -> Void)?
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?(true) }
        return ok
    }
    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocus?(false)
    }
}

/// A Mac's state as a small mark. Each state has its own shape as well as its own colour, so the
/// two can be told apart without seeing colour, and a name that VoiceOver reads.
struct StatusIndicator: Equatable {
    enum Shape: Equatable { case none, disc, ring, symbol(String) }
    var shape: Shape
    var color: NSColor
    var label: String

    static let none = StatusIndicator(shape: .none, color: .clear, label: "")
    /// Home: this Mac is open in the viewer now.
    static let open = StatusIndicator(shape: .disc, color: .systemGreen, label: "Open")
    /// Home and the sidebar's favourites: seen on this network.
    static let online = StatusIndicator(shape: .ring, color: .systemGreen, label: "Online")
    static let inControl = StatusIndicator(shape: .disc, color: .systemGreen, label: "In control")
    static let viewing = StatusIndicator(shape: .symbol("eye.fill"), color: .secondaryLabelColor, label: "Viewing")
    static let reconnecting = StatusIndicator(shape: .symbol("arrow.triangle.2.circlepath"), color: .systemOrange, label: "Reconnecting")
    static let noSignal = StatusIndicator(shape: .symbol("exclamationmark.triangle.fill"), color: .systemRed, label: "No signal")
    static let failed = StatusIndicator(shape: .symbol("xmark.circle.fill"), color: .systemRed, label: "Disconnected")
}

/// Draws a `StatusIndicator`.
final class StatusDot: NSView {
    var indicator: StatusIndicator { didSet { if indicator != oldValue { update() } } }
    private let size: CGFloat

    init(_ indicator: StatusIndicator, size: CGFloat = 10) {
        self.indicator = indicator; self.size = size
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        translatesAutoresizingMaskIntoConstraints = false
        // Symbols need a little more room than a disc to be told apart at this size.
        widthAnchor.constraint(equalToConstant: size + 3).isActive = true
        heightAnchor.constraint(equalToConstant: size + 3).isActive = true
        update()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func update() {
        setAccessibilityElement(indicator.shape != .none)
        setAccessibilityRole(.image)
        setAccessibilityLabel(indicator.label)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = NSRect(x: (bounds.width - size) / 2, y: (bounds.height - size) / 2, width: size, height: size)
        switch indicator.shape {
        case .none: break
        case .disc:
            indicator.color.setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: 0.5, dy: 0.5)).fill()
        case .ring:
            indicator.color.setStroke()
            let path = NSBezierPath(ovalIn: r.insetBy(dx: 1.5, dy: 1.5)); path.lineWidth = 2
            path.stroke()
        case .symbol(let name):
            let config = NSImage.SymbolConfiguration(pointSize: size, weight: .bold).applying(.init(paletteColors: [indicator.color]))
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
            let s = image.size, scale = min(1, bounds.width / s.width, bounds.height / s.height)
            let w = s.width * scale, h = s.height * scale
            image.draw(in: NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h))
        }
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

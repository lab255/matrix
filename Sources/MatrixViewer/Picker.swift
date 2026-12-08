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

/// The window shown when the viewer has no server yet, or when asked to connect to another one:
/// the servers on the local network, and a field for a pairing link.
final class ServerPicker: NSObject {
    /// `link` is whatever was typed: a pairing link, or an address (for a server across a VPN).
    enum Choice { case found(FoundServer), saved(SavedServer), link(String) }
    var onChoose: ((Choice) -> Void)?
    var onShareThisMac: (() -> Void)?
    /// The person typed a pairing code.
    var onCode: ((String) -> Void)?
    private let codeField = NSTextField()
    private var codeRow: NSStackView!
    /// Keys of the servers open in a window now, marked as connected in the list; set by the viewer.
    var connected = Set<Data>() { didSet { if window != nil, connected != oldValue { rebuild() } } }
    /// Servers this viewer has paired with before, reachable however they were reached then (VPN included).
    var saved = [SavedServer]() { didSet { if window != nil { rebuild() } } }

    private(set) var window: NSWindow!
    private let list = NSStackView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let linkField = NSTextField()
    private var browser: NWBrowser?
    private var servers = [FoundServer]()

    override init() {
        super.init()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 380), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Connect to a Mac"
        window.isReleasedWhenClosed = false

        let heading = NSTextField(labelWithString: "Macs")
        heading.font = .boldSystemFont(ofSize: 13)
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 6
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let docView = FlippedView(); docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(list); list.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = docView
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: docView.topAnchor), list.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: docView.trailingAnchor), list.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
            docView.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        status.textColor = .secondaryLabelColor
        status.preferredMaxLayoutWidth = 480
        linkField.placeholderString = "Address (e.g. a VPN name or IP: eliots-mac-mini, 100.76.99.111) or pairing link"
        linkField.target = self; linkField.action = #selector(useLink)
        let connect = NSButton(title: "Connect", target: self, action: #selector(useLink))
        let linkRow = NSStackView(views: [linkField, connect]); linkRow.orientation = .horizontal

        let share = NSButton(title: "This Mac’s Sharing…", target: self, action: #selector(shareThisMac))
        share.bezelStyle = .inline
        let top = NSStackView(views: [heading, NSView(), share]); top.orientation = .horizontal
        codeField.placeholderString = "123 456"
        codeField.font = .monospacedDigitSystemFont(ofSize: 20, weight: .medium)
        codeField.alignment = .center
        codeField.target = self; codeField.action = #selector(sendCode)
        codeField.translatesAutoresizingMaskIntoConstraints = false
        codeField.widthAnchor.constraint(equalToConstant: 140).isActive = true
        let pair = NSButton(title: "Pair", target: self, action: #selector(sendCode)); pair.keyEquivalent = "\r"
        codeRow = NSStackView(views: [codeField, pair]); codeRow.orientation = .horizontal
        codeRow.isHidden = true
        let outer = NSStackView(views: [top, scroll, status, codeRow, linkRow])
        outer.orientation = .vertical; outer.alignment = .leading; outer.spacing = 10
        outer.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        outer.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView(); content.addSubview(outer)
        window.contentView = content
        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: content.topAnchor), outer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            outer.leadingAnchor.constraint(equalTo: content.leadingAnchor), outer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.widthAnchor.constraint(equalTo: outer.widthAnchor, constant: -32),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
            linkRow.widthAnchor.constraint(equalTo: outer.widthAnchor, constant: -32),
            top.widthAnchor.constraint(equalTo: outer.widthAnchor, constant: -32),
        ])
        rebuild()
    }

    func show(status text: String? = nil) {
        saved = loadSavedServers()
        startBrowsing()
        if let text { setStatus(text) }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() { hideCode(); window.orderOut(nil); browser?.cancel(); browser = nil }
    var isVisible: Bool { window.isVisible }
    func setStatus(_ text: String) { status.stringValue = text }

    private func startBrowsing() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_matrix._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap(ServerPicker.server).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            DispatchQueue.main.async { self?.servers = found; self?.rebuild() }
        }
        b.stateUpdateHandler = { [weak self] state in
            if case .failed(let e) = state { DispatchQueue.main.async { self?.setStatus("Cannot search the network: \(e)") } }
        }
        b.start(queue: .main)
        browser = b
    }

    private static func server(_ r: NWBrowser.Result) -> FoundServer? {
        guard case .service(let name, _, _, _) = r.endpoint, case .bonjour(let txt) = r.metadata,
              let pk = txt["pk"].flatMap({ Data(hex: $0) }), pk.count == 32,
              let port = txt["port"].flatMap({ UInt16($0) }), let host = txt["host"] else { return nil }
        return FoundServer(name: name, host: host, port: port, serverKey: pk, tls: txt["tls"] == "1")
    }

    private func section(_ title: String) {
        let l = NSTextField(labelWithString: title)
        l.font = .systemFont(ofSize: 11, weight: .semibold); l.textColor = .secondaryLabelColor
        list.addArrangedSubview(l)
    }

    /// The server with this key, if it is advertising on the local network right now.
    func found(key: String) -> FoundServer? {
        guard let k = Data(hex: key) else { return nil }
        return servers.first { $0.serverKey == k }
    }

    private static let ago: RelativeDateTimeFormatter = { let f = RelativeDateTimeFormatter(); f.unitsStyle = .full; return f }()

    private func rebuild() {
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        // Macs this one has paired with: one click, no code.
        section("YOUR MACS")
        if saved.isEmpty {
            list.addArrangedSubview(note("None yet. Pair with a Mac below once and it is kept here."))
        }
        for (i, s) in saved.enumerated() {
            let key = Data(hex: s.serverKey)
            let live = servers.first { $0.serverKey == key }
            let b = NSButton(title: s.name ?? live?.name ?? s.host, target: self, action: #selector(pickSaved(_:)))
            b.bezelStyle = .rounded; b.tag = i
            var detail = [String]()
            if let key, connected.contains(key) { detail.append("open") }
            else if live != nil { detail.append("online") }
            if let d = s.lastUsed { detail.append("last used \(Self.ago.localizedString(for: d, relativeTo: Date()))") }
            detail.append(s.hosts.joined(separator: ", "))
            let dot = NSTextField(labelWithString: "●")
            dot.textColor = live != nil || key.map(connected.contains) == true ? .systemGreen : .tertiaryLabelColor
            dot.toolTip = live != nil ? "Online on this network" : "Not seen on this network (it may still be reachable over a VPN)"
            let forget = NSButton(title: "Forget", target: self, action: #selector(forget(_:)))
            forget.bezelStyle = .inline; forget.tag = i
            forget.toolTip = "Remove from this list. To stop it connecting without a code, unpair this Mac in that Mac’s Matrix Status."
            let row = NSStackView(views: [dot, b, note(detail.joined(separator: " · ")), forget]); row.orientation = .horizontal
            list.addArrangedSubview(row)
        }
        // Found on the network and not paired yet (a paired Mac is listed once, above).
        let savedKeys = Set(saved.compactMap { Data(hex: $0.serverKey) })
        let fresh = servers.enumerated().filter { !savedKeys.contains($0.element.serverKey) }
        section("NEW ON THIS NETWORK")
        if fresh.isEmpty {
            list.addArrangedSubview(note(servers.isEmpty ? "Searching… Macs across a VPN do not appear here: type their address below." : "No others found."))
        }
        for (i, s) in fresh {
            let b = NSButton(title: s.name, target: self, action: #selector(pick(_:)))
            b.bezelStyle = .rounded; b.tag = i
            // Anyone on the network can advertise any name. One that copies a Mac paired above, under
            // another key, is either that Mac reinstalled or something posing as it: say so before a code is typed.
            let copied = saved.contains { ($0.name ?? "").compare(s.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            let detail = note(copied ? "not the “\(s.name)” you paired with (different key), unless it was reinstalled · \(s.host)" : "pair once with a code · \(s.host)")
            if copied { detail.textColor = .systemOrange }
            let row = NSStackView(views: [b, detail]); row.orientation = .horizontal
            list.addArrangedSubview(row)
        }
    }

    private func note(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.textColor = .secondaryLabelColor; l.font = .systemFont(ofSize: 11)
        l.lineBreakMode = .byTruncatingTail
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }

    @objc private func pickSaved(_ sender: NSButton) {
        guard saved.indices.contains(sender.tag) else { return }
        onChoose?(.saved(saved[sender.tag]))
    }

    @objc private func forget(_ sender: NSButton) {
        guard saved.indices.contains(sender.tag) else { return }
        forgetServer(key: saved[sender.tag].serverKey)
        saved = loadSavedServers()
    }

    @objc private func pick(_ sender: NSButton) {
        guard servers.indices.contains(sender.tag) else { return }
        onChoose?(.found(servers[sender.tag]))
    }

    @objc private func shareThisMac() { onShareThisMac?() }

    /// The server is showing a code: ask for it here.
    func askForCode(server: String) {
        setStatus("Type the code shown on \(server)’s screen.")
        codeField.stringValue = ""
        codeRow.isHidden = false
        if !window.isVisible { show() }
        window.makeFirstResponder(codeField)
    }

    func hideCode() { codeRow.isHidden = true }

    @objc private func sendCode() {
        let typed = codeField.stringValue
        guard !typed.isEmpty else { return }
        onCode?(typed)
    }

    @objc private func useLink() {
        let link = linkField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty else { return }
        onChoose?(.link(link))
    }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

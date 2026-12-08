import AppKit
import AVFoundation
import MatrixProtocol
import MatrixCrypto
import MatrixTransport
import MatrixMedia
import MatrixHID
import MatrixClient
import MatrixServerMain

// Matrix: the native macOS client, and the server too when started with --serve. One app, so a
// Mac that shares its screen and one that views others need the same thing installed, and macOS
// permissions are granted to one app.
//   Matrix --serve [server options]                             run the server (see MatrixServerMain)
//   Matrix                                                     the last server, or a list of the servers on the network
//   Matrix --link 'matrix://host:port?pk=..&token=..'          pair with a link (remembers the server)
//   --audio                                                    start with the target's sound on
// Test hooks: --exit-after <seconds> prints statistics as JSON and quits; --audio-volume 0 plays silently.

if CommandLine.arguments.contains("--check-permissions") { checkPermissionsAndExit() }
if CommandLine.arguments.contains("--serve") {
    runMatrixServer(arguments: CommandLine.arguments.filter { $0 != "--serve" })
}
setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: "--" + name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

struct SavedServer: Codable, Equatable {
    var host: String; var port: UInt16; var serverKey: String; var tls: Bool?
    /// Only set for a server reached through a relay.
    var path: String?; var verifyCertificate: Bool?
    /// The server's own name, and when this viewer last got in.
    var name: String?; var lastUsed: Date?
    /// Other addresses this server was reached at (its .local name at home, a VPN address away),
    /// tried in turn after `host`.
    var otherHosts: [String]?
    /// Starred: listed under Favourites on Home and in the sidebar.
    var favorite: Bool?

    var hosts: [String] { [host] + (otherHosts ?? []).filter { $0 != host } }
    /// Saved under a generation-1 (X25519) key: it has to be paired again.
    var needsRepairing: Bool { Data(hex: serverKey)?.count != DeviceIdentity.keyIDLength }
}
let stateDir = URL(fileURLWithPath: ((opt("state-dir") ?? "~/.matrix/viewer") as NSString).expandingTildeInPath)
/// Servers this viewer has paired with, most recently used first. `server.json` is the older
/// single-server file, read when the list does not exist yet.
let serversURL = stateDir.appendingPathComponent("servers.json")
let legacySavedURL = stateDir.appendingPathComponent("server.json")

func loadSavedServers() -> [SavedServer] {
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
    if let data = try? Data(contentsOf: serversURL), let list = try? dec.decode([SavedServer].self, from: data) {
        return list.sorted { ($0.lastUsed ?? .distantPast) > ($1.lastUsed ?? .distantPast) }
    }
    if let data = try? Data(contentsOf: legacySavedURL), let one = try? dec.decode(SavedServer.self, from: data) { return [one] }
    return []
}

/// Add or update a server (matched by its key) and make it the most recent. Addresses it was
/// reached at before are kept, so it can still be found from another network.
func rememberServer(_ server: SavedServer) {
    let all = loadSavedServers()
    var server = server
    if let old = all.first(where: { $0.serverKey == server.serverKey }) {
        var seen = Set<String>(), hosts = [String]()
        for h in [server.host] + old.hosts + (server.otherHosts ?? []) where seen.insert(h.lowercased()).inserted { hosts.append(h) }
        server.otherHosts = Array(hosts.dropFirst().prefix(4))
        if server.name == nil { server.name = old.name }
        if server.favorite == nil { server.favorite = old.favorite }
    }
    // A Mac paired again after the post-quantum update replaces its old entry (matched by address).
    let mine = Set(server.hosts.map { $0.lowercased() })
    if !server.needsRepairing, let old = all.first(where: { $0.needsRepairing && $0.port == server.port && !mine.isDisjoint(with: $0.hosts.map { $0.lowercased() }) }) {
        if server.name == nil { server.name = old.name }
        if server.favorite == nil { server.favorite = old.favorite }
    }
    var list = all.filter { $0.serverKey != server.serverKey && !($0.needsRepairing && $0.port == server.port && !mine.isDisjoint(with: $0.hosts.map { $0.lowercased() })) }
    list.insert(server, at: 0)
    saveServers(list)
}

private func saveServers(_ list: [SavedServer]) {
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted]
    try? PrivateFile.prepare(directory: stateDir)
    if let data = try? enc.encode(list) { try? PrivateFile.write(data, to: serversURL) }
}

/// Star a saved Mac, or take its star away.
func setFavorite(key: String, _ on: Bool) {
    saveServers(loadSavedServers().map { var s = $0; if s.serverKey == key { s.favorite = on ? true : nil }; return s })
}

/// Keys of the servers that were open when Matrix last quit, reopened at the next launch.
let openURL = stateDir.appendingPathComponent("open.json")
func loadOpenServers() -> [String] { (try? JSONDecoder().decode([String].self, from: Data(contentsOf: openURL))) ?? [] }
func saveOpenServers(_ keys: [String]) {
    try? PrivateFile.prepare(directory: stateDir)
    if let data = try? JSONEncoder().encode(keys) { try? PrivateFile.write(data, to: openURL) }
}

func forgetServer(key: String) {
    saveServers(loadSavedServers().filter { $0.serverKey != key })
}

extension SavedServer {
    func options(name: String, identity: DeviceIdentity, host: String? = nil) -> MatrixClient.Options? {
        options(name: name, identity: identity, route: route(host: host ?? self.host))
    }

    func options(name: String, identity: DeviceIdentity, route: Route) -> MatrixClient.Options? {
        guard let key = Data(hex: serverKey), key.count == DeviceIdentity.keyIDLength else { return nil }
        var o = MatrixClient.Options(route: route, name: name, kind: "native", identity: identity, pinnedServerKey: key)
        o.trustsServerKey = true        // pinned at an earlier pairing
        if verifyCertificate == true { o.verifyCertificate = true }
        o.pairRequest = true            // if that Mac has since unpaired this one, it asks for a code instead of refusing
        return o
    }

    /// The ways to reach this Mac, in the order to try them. Today the file holds one kind per
    /// Mac (its addresses, or a relay); relays kept beside the addresses would be listed here too.
    var routes: [Route] { hosts.map(route(host:)) }

    private func route(host: String) -> Route { Route(host: host, port: port, tls: tls ?? false, path: path ?? "/") }

    /// One attempt per route: the key is pinned in each, so whichever answers must be this Mac.
    func allOptions(name: String, identity: DeviceIdentity) -> [MatrixClient.Options] {
        routes.compactMap { options(name: name, identity: identity, route: $0) }
    }
}

/// `host`, `host:port`, `[v6]:port` or a bare IPv6 address, for a server typed in by hand (over a VPN, say).
func parseAddress(_ text: String) -> (host: String, port: UInt16)? {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty, !t.contains(" "), !t.contains("/") else { return nil }
    if t.hasPrefix("["), let close = t.firstIndex(of: "]") {
        let host = String(t[t.index(after: t.startIndex)..<close])
        let rest = t[t.index(after: close)...]
        if rest.isEmpty { return (host, 7341) }
        guard rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()) else { return nil }
        return (host, p)
    }
    let colons = t.filter { $0 == ":" }.count
    if colons == 1, let i = t.lastIndex(of: ":") {
        guard let p = UInt16(t[t.index(after: i)...]) else { return nil }
        return (String(t[..<i]), p)
    }
    return (t, 7341)                    // a name, an IPv4 address, or an IPv6 address without a port
}

/// Plays the target's audio with as little buffering as stays glitch-free. `play` is called from
/// the network queue and completion callbacks arrive on audio threads, so the counters are locked.
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let decoder = try? OpusDecoder()
    private let lock = NSLock()
    private var queued = 0                       // buffers scheduled and not yet played
    private var _packets = 0, _played = 0, _dropped = 0
    var stats: (packets: Int, played: Int, dropped: Int) { lock.lock(); defer { lock.unlock() }; return (_packets, _played, _dropped) }
    var volume: Float = 1 { didSet { engine.mainMixerNode.outputVolume = volume } }

    init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: AudioFormats.pcm)
    }

    private var observer: NSObjectProtocol?
    private var catchingUp = false

    func start() throws {
        engine.mainMixerNode.outputVolume = volume
        try engine.start()
        node.play()
        // The engine stops itself when the output device changes (headphones plugged in, AirPods connecting).
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.lock.lock(); self.queued = 0; self.catchingUp = false; self.lock.unlock()
            self.engine.connect(self.node, to: self.engine.mainMixerNode, format: AudioFormats.pcm)
            if (try? self.engine.start()) != nil { self.node.play() }
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        node.stop(); engine.stop(); lock.lock(); queued = 0; lock.unlock()
    }

    func play(_ packet: Data) {
        lock.lock(); _packets += 1; lock.unlock()
        guard engine.isRunning, let buffer = try? decoder?.decode(packet), buffer.frameLength > 0 else { return }
        lock.lock()
        // More than about 120 ms waiting means we have fallen behind. Skip packets until only the
        // usual cushion is left, so sound returns to being in step with the picture instead of
        // staying late by the size of the backlog.
        if queued > 6 { catchingUp = true }
        if catchingUp && queued <= 2 { catchingUp = false }
        if catchingUp { _dropped += 1; lock.unlock(); return }
        queued += 1
        lock.unlock()
        node.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.queued = max(0, self.queued - 1); self._played += 1; self.lock.unlock()
        }
    }
}

/// The few Command shortcuts the viewer keeps for itself while a target has the keyboard.
func isViewerShortcut(_ e: NSEvent) -> Bool {
    guard e.modifierFlags.contains(.command) else { return false }
    let c = e.charactersIgnoringModifiers?.lowercased()
    return c == "q" || c == "`" || c == "~" || (c == "v" && e.modifierFlags.contains(.shift))
}

/// Shows the stream and captures input for it.
final class VideoView: NSView {
    let display = AVSampleBufferDisplayLayer()
    var videoSize = CGSize(width: 1920, height: 1080)
    var onKey: ((UInt16, Bool) -> Void)?
    var onPointer: ((UInt16, UInt16) -> Void)?
    var onButtons: ((UInt8) -> Void)?
    var onWheel: ((Int16, Int16) -> Void)?
    var onRelative: ((Int16, Int16) -> Void)?
    /// Pointer captured: movement is sent as relative deltas and the local pointer stays put.
    /// Needed for targets that ignore absolute pointing devices, such as many firmware setup screens.
    var relativeMode = false
    /// The escape: ⌃⌥⌘ pressed together and released with no other key in between. Always handled
    /// here, never sent on as a shortcut: it gives the keyboard and pointer back to this Mac.
    var onEscape: (() -> Void)?
    var onFocusLost: (() -> Void)?
    var onFocusGained: (() -> Void)?
    var onClick: (() -> Void)?
    private var heldModifiers = Set<UInt16>()
    private var heldKeys = Set<UInt16>()            // ordinary keys currently down, as HID usages
    private var buttons: UInt8 = 0
    private var tracking: NSTrackingArea?
    /// All three escape modifiers are down and nothing else has been pressed with them yet.
    private var escapeArmed = false
    /// Another key was pressed with them: this is a shortcut for the target, not the escape.
    private var escapeSpoilt = false
    static let escapeChord: NSEvent.ModifierFlags = [.control, .option, .command]

    /// Input goes to the target only while the picture has the keyboard; after the escape (or a
    /// click elsewhere) pointer movement over it stays on this Mac too, until it is clicked again.
    var hasFocus: Bool { window?.firstResponder === self }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer!.backgroundColor = NSColor.black.cgColor
        display.videoGravity = .resizeAspect
        layer!.addSublayer(display)
        overlay.textColor = .secondaryLabelColor
        overlay.font = .systemFont(ofSize: 15)
        overlay.alignment = .center
        overlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(overlay)
        NSLayoutConstraint.activate([overlay.centerXAnchor.constraint(equalTo: centerXAnchor), overlay.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     overlay.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40)])
    }

    /// Text over the picture while there is none to show ("Waiting for picture…", "No signal").
    private let overlay = NSTextField(wrappingLabelWithString: "")
    func setOverlay(_ text: String?) {
        if overlay.stringValue != (text ?? "") { overlay.stringValue = text ?? "" }
        overlay.isHidden = text == nil
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        display.frame = bounds
        CATransaction.commit()
    }

    /// While controlling, the target draws its own pointer; hide ours over the picture.
    var hidesCursor = false { didSet { window?.invalidateCursorRects(for: self) } }
    private static let invisibleCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
    override func resetCursorRects() { if hidesCursor && hasFocus { addCursorRect(videoRect, cursor: VideoView.invisibleCursor) } }

    override var acceptsFirstResponder: Bool { true }
    override func resignFirstResponder() -> Bool {
        escapeArmed = false; escapeSpoilt = false
        DispatchQueue.main.async { self.window?.invalidateCursorRects(for: self); self.onFocusLost?() }
        return true
    }
    override func becomeFirstResponder() -> Bool {
        DispatchQueue.main.async { self.window?.invalidateCursorRects(for: self); self.onFocusGained?() }
        return true
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(t); tracking = t
    }

    // Keyboard: physical keys, never characters.
    override func keyDown(with e: NSEvent) {
        if !e.modifierFlags.intersection(VideoView.escapeChord).isEmpty { escapeArmed = false; escapeSpoilt = true }
        if !e.isARepeat, let u = KeyMaps.macVirtualKey[e.keyCode] { heldKeys.insert(u); onKey?(u, true) }
    }
    override func keyUp(with e: NSEvent) {
        if let u = KeyMaps.macVirtualKey[e.keyCode], heldKeys.remove(u) != nil { onKey?(u, false) }
    }
    /// AppKit does not deliver key-up events for keys released while Command is held. They are
    /// picked up by an event monitor (see AppDelegate); as a backstop, releasing Command releases
    /// every ordinary key still marked as down, so nothing can stay stuck on the target.
    private func releaseHeldKeys() {
        for u in heldKeys { onKey?(u, false) }
        heldKeys.removeAll()
    }
    /// Keep Command shortcuts from triggering menu items while the stream has focus.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.firstResponder === self, e.type == .keyDown else { return false }
        // Command+Shift+V, Command+Q and Command+` (next/previous Mac) stay with the viewer; everything else goes to the target.
        if isViewerShortcut(e) { return false }
        keyDown(with: e); return true
    }
    override func flagsChanged(with e: NSEvent) {
        guard let usage = KeyMaps.macVirtualKey[e.keyCode] else { return }
        if e.keyCode == 0x39 { onKey?(usage, true); onKey?(usage, false); return }      // Caps Lock toggles: send a tap
        guard let flag = KeyMaps.macModifierFlag[e.keyCode] else { return }
        let kindHeld = e.modifierFlags.rawValue & flag != 0
        if kindHeld && !heldModifiers.contains(e.keyCode) { heldModifiers.insert(e.keyCode); onKey?(usage, true) }
        else { heldModifiers.remove(e.keyCode); onKey?(usage, false) }
        if flag == 1 << 20 && !kindHeld { releaseHeldKeys() }
        if !kindHeld {      // neither side is held any more: make sure the other side is released too
            for other in heldModifiers where KeyMaps.macModifierFlag[other] == flag {
                heldModifiers.remove(other); if let u = KeyMaps.macVirtualKey[other] { onKey?(u, false) }
            }
        }
        // The escape. The modifiers did reach the target on the way down; the escape releases everything there.
        let held = e.modifierFlags.intersection(VideoView.escapeChord)
        if held == VideoView.escapeChord {
            if !escapeSpoilt { escapeArmed = true }
        } else if escapeArmed {
            escapeArmed = false; escapeSpoilt = true
            onEscape?()
        }
        if held.isEmpty { escapeSpoilt = false }
    }

    /// The rectangle the video occupies inside the view (aspect fit).
    var videoRect: CGRect { AVMakeRect(aspectRatio: videoSize, insideRect: bounds) }

    private func pointer(_ e: NSEvent) {
        if relativeMode {
            let dx = Int16(max(-1000, min(1000, e.deltaX))), dy = Int16(max(-1000, min(1000, e.deltaY)))
            if dx != 0 || dy != 0 { onRelative?(dx, dy) }
            return
        }
        let p = convert(e.locationInWindow, from: nil), r = videoRect
        guard r.width > 0, r.height > 0 else { return }
        let x = min(max((p.x - r.minX) / r.width, 0), 1), y = min(max(1 - (p.y - r.minY) / r.height, 0), 1)
        onPointer?(UInt16(x * 32767), UInt16(y * 32767))
    }
    private func button(_ e: NSEvent, _ down: Bool) {
        let bit: UInt8 = [0: 1, 1: 2, 2: 4, 3: 8, 4: 16][e.buttonNumber] ?? 0
        if down { buttons |= bit } else { buttons &= ~bit }
        pointer(e); onButtons?(buttons)
    }
    override func mouseMoved(with e: NSEvent) { if hasFocus { pointer(e) } }
    override func mouseDragged(with e: NSEvent) { if hasFocus { pointer(e) } }
    override func rightMouseDragged(with e: NSEvent) { if hasFocus { pointer(e) } }
    override func otherMouseDragged(with e: NSEvent) { if hasFocus { pointer(e) } }
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); onClick?(); button(e, true) }
    override func mouseUp(with e: NSEvent) { if hasFocus { button(e, false) } }
    override func rightMouseDown(with e: NSEvent) { if hasFocus { button(e, true) } }
    override func rightMouseUp(with e: NSEvent) { if hasFocus { button(e, false) } }
    override func otherMouseDown(with e: NSEvent) { if hasFocus { button(e, true) } }
    override func otherMouseUp(with e: NSEvent) { if hasFocus { button(e, false) } }
    override func scrollWheel(with e: NSEvent) {
        guard hasFocus else { return }
        // Trackpads report points; wheels report lines. Both become 1/120ths of a detent.
        let scale: CGFloat = e.hasPreciseScrollingDeltas ? 12 : 120
        let dy = Int16(max(-3000, min(3000, e.scrollingDeltaY * scale))), dx = Int16(max(-3000, min(3000, -e.scrollingDeltaX * scale)))
        if dy != 0 || dx != 0 { onWheel?(dy, dx) }
    }
    /// Forget everything held. Called whenever the target is told to release all, so local
    /// bookkeeping cannot disagree with it (a modifier released in another app, for example).
    func resetInputState() { buttons = 0; heldModifiers.removeAll(); heldKeys.removeAll() }
}

/// The app: the main window (Home and the Macs open in it), any windows of their own for Macs
/// (see Settings), Status, Share This Mac, the menu bar icon, the main menu, and the open
/// connections, one `ViewerSession` per Mac.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    /// Open connections, in the order they were opened (including ones not let in yet).
    private(set) var sessions = [ViewerSession]()
    /// The connection Home is speaking for: the last one chosen there that is not in yet
    /// (its progress, and its pairing code, are shown on Home).
    weak var pickerSession: ViewerSession?
    let home = HomeView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
    /// The main window, with Home. Made when first needed: the menu-bar-only process may never show it.
    private(set) lazy var main: Workspace = { let w = Workspace(app: self, home: home); workspaces.insert(w, at: 0); return w }()
    /// Every window showing Macs: the main one, and one per Mac opened in a window of its own.
    private(set) var workspaces = [Workspace]()
    let setup = SetupWizard()
    let status = StatusWindow()
    let settings = SettingsWindow()
    let tray = TrayController()
    /// Started at login for the menu bar icon only (`--tray`); windows open when asked for.
    let trayMode = args.contains("--tray")
    lazy var identity: DeviceIdentity = {
        do { return try ClientIdentity.load(path: stateDir.appendingPathComponent("identity.key").path) }
        catch { fatal("Cannot create the viewer's identity key.", "\(error)") }
    }()
    let clientName = Host.current().localizedName ?? "Mac"
    var eventTap: CFMachPort?

    /// The Mac on show in the key window, which the menus and the keyboard act on.
    var keySession: ViewerSession? { workspaces.first { $0.window.isKeyWindow }?.selectedSession }

    func applicationDidFinishLaunching(_ note: Notification) {
        // One Matrix per user: a second launch (from a terminal, say) hands over to the running one.
        // The background server (no windows: a "prohibited" activation policy) does not count.
        if opt("exit-after") == nil, !args.contains("--setup"),
           let other = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "dev.matrix")
            .first(where: { $0.processIdentifier != getpid() && !$0.isTerminated && $0.activationPolicy != .prohibited }), Bundle.main.bundleIdentifier != nil {
            other.activate()
            exit(0)
        }
        buildMenu()
        home.onChoose = { [weak self] choice in self?.choose(choice) }
        home.onShareThisMac = { [weak self] in self?.status.show() }
        home.onCode = { [weak self] typed in self?.pickerSession?.submitCode(typed) }
        home.onChange = { [weak self] in self?.workspaces.forEach { $0.savedChanged() } }
        status.onShowSetup = { [weak self] in self?.setup.show() }
        status.onConnectElsewhere = { [weak self] in self?.showPicker() }
        tray.onStatus = { [weak self] in self?.bringForward(); self?.status.show() }
        tray.onSetup = { [weak self] in self?.bringForward(); self?.setup.show() }
        tray.onPicker = { [weak self] in self?.bringForward(); self?.showPicker() }
        tray.onConnect = { [weak self] saved in self?.bringForward(); self?.choose(.saved(saved)) }
        tray.sessions = { [weak self] in self?.sessions.filter(\.isIn) ?? [] }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { self?.dropToMenuBarIfIdle() }
        }
        if opt("exit-after") == nil { tray.install() }
        if !trayMode { NSApp.setActivationPolicy(.regular) }       // Info.plist starts Matrix without a Dock icon (server, tray)
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.sessions.forEach { $0.tick() } }
        if trayMode {
            NSApp.setActivationPolicy(.accessory)
            // Started at login (or by the installer): only speak up when this Mac's sharing needs something.
            DispatchQueue.global().async {
                if SetupWizard.needsAttention() { DispatchQueue.main.async { self.bringForward(); self.setup.show() } }
            }
            return
        }
        // Key-ups that AppKit withholds while Command is down (Cmd+C would otherwise leave C held on the target).
        NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] e in
            guard e.modifierFlags.contains(.command), let s = self?.keySession, s.hasKeyboard else { return e }
            s.view.keyUp(with: e)
            return nil
        }
        if args.contains("--setup") {
            setup.show()                                 // opened by the installer: only the permissions window
        } else if args.contains("--status") {
            status.show()
        } else if let link = opt("link") {
            guard let o = MatrixClient.Options(link: link, name: clientName, kind: "native", identity: identity) else {
                fatal("The pairing link is not valid.", "Use the complete link printed by matrix-server.")
            }
            showHome(status: "Connecting to \(o.host)…")
            open(o, fallbacks: [], name: o.host)
        } else {
            openMain()
        }
        // This Mac shares its screen but is missing a permission: say so, on top of whatever else is open.
        if !args.contains("--setup") && opt("exit-after") == nil {
            DispatchQueue.global().async { if SetupWizard.needsAttention() { DispatchQueue.main.async { self.setup.show() } } }
        }
        if let s = opt("exit-after").flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { self.reportAndExit() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !tray.isInstalled }

    /// Opening Matrix again (Finder, Dock, `open`) while it runs: show what a fresh launch would.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows || NSApp.activationPolicy() == .accessory { openMain() }
        return true
    }

    /// What a launch without arguments shows: the main window, with the Macs already open (or, at
    /// launch, the ones open when Matrix last quit) and otherwise Home. A Mac that shares its screen
    /// and has never viewed another gets its Status too.
    func openMain() {
        bringForward()
        main.window.makeKeyAndOrderFront(nil)
        workspaces.filter { $0 !== main }.forEach { $0.window.orderFront(nil) }
        if !sessions.isEmpty { return }
        if !reopenLast() {
            home.setStatus("")
            if SharingService.installed && home.saved.isEmpty { status.show() }
        }
    }

    /// Open the Macs that were open when Matrix last quit (Settings can turn this off). False if there is none.
    func reopenLast() -> Bool {
        guard ViewerSettings.current.reopenAtLaunch else { return false }
        let saved = loadSavedServers()
        let chosen = loadOpenServers().compactMap { k in saved.first { $0.serverKey == k } }
        guard !chosen.isEmpty else { return false }
        chosen.forEach { choose(.saved($0)) }
        return true
    }

    /// Quitting closes no connection on purpose: what is open now is what the next launch reopens.
    private var quitting = false
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { quitting = true; return .terminateNow }

    /// Windows need a Dock icon and menu bar; the tray-only process has neither until asked.
    func bringForward() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps: true)
    }

    func dropToMenuBarIfIdle() {
        guard tray.isInstalled else { return }
        let open = workspaces.contains { $0.window.isVisible } || [setup.window, status.window, settings.window].contains { $0?.isVisible == true }
        if !open { NSApp.setActivationPolicy(.accessory) }
    }

    // MARK: windows

    /// Home, in the main window, in front; with something to say on it if `status` is given.
    func showHome(status text: String? = nil) {
        bringForward()
        home.reload()
        if let text { home.setStatus(text) }
        main.showHome()
    }

    /// Bring a Mac to the front: its window, and selected in it.
    func show(_ s: ViewerSession) {
        guard let w = s.workspace else { return }
        bringForward()
        w.window.makeKeyAndOrderFront(nil)
        w.select(.session(s))
    }

    /// A window's selection changed (or it became key): the Target menu follows the Mac on show.
    func selectionChanged(_ w: Workspace) {
        if w.window.isKeyWindow || keySession == nil { rebuildTargetMenu() }
    }

    func workspaceClosed(_ w: Workspace) {
        if w !== main { workspaces.removeAll { $0 === w } }
    }

    // MARK: connections

    /// The person picked a server on Home (or in the sidebar or menu bar, or typed a link or
    /// address): open it beside any already open. A Mac that is already open is brought to the front instead.
    func choose(_ choice: HomeView.Choice) {
        var o: MatrixClient.Options
        var next = [MatrixClient.Options]()
        let name: String
        switch choice {
        case .link(let link) where link.contains("://"):
            guard let parsed = MatrixClient.Options(link: link, name: clientName, kind: "native", identity: identity) else {
                home.setStatus("That is not a complete Matrix pairing link."); return
            }
            o = parsed; name = o.host
        case .link(let address):
            // Typed by hand, for a server Bonjour cannot see (across a VPN). Its key is learnt in the
            // handshake and pinned once the code shown on that Mac is accepted. Servers usually have TLS
            // for browsers, so that is tried first and plain WebSocket after it.
            guard let a = parseAddress(address) else { home.setStatus("Enter a pairing link, or an address such as eliots-mac-mini, 100.76.99.111 or host:7341."); return }
            o = .init(host: a.host, port: a.port, name: clientName, kind: "native", identity: identity, tls: true)
            o.pairRequest = true
            var plain = o; plain.tls = false
            next = [plain]; name = "\(a.host):\(a.port)"
        case .saved(let saved):
            // Paired before: no code. Where it is right now (Bonjour) first, then every address it was reached at.
            var attempts = saved.allOptions(name: clientName, identity: identity)
            guard !attempts.isEmpty else {
                // Saved before the post-quantum update: its old key cannot be pinned any more. Reach it
                // at its addresses and pair again with a code; the new pairing replaces this entry.
                let tries = saved.hosts.map { h -> MatrixClient.Options in
                    var o = MatrixClient.Options(host: h, port: saved.port, name: clientName, kind: "native", identity: identity, tls: saved.tls ?? false)
                    o.pairRequest = true; return o
                }
                guard let first = tries.first else { return }
                open(first, fallbacks: Array(tries.dropFirst()), name: saved.name ?? saved.host)
                return
            }
            if let live = home.found(key: saved.serverKey), var here = saved.options(name: clientName, identity: identity, host: live.host) {
                here.port = live.port; here.tls = live.tls
                attempts.removeAll { $0.host.lowercased() == live.host.lowercased() && $0.port == live.port }
                attempts.insert(here, at: 0)
            }
            o = attempts.removeFirst(); next = attempts; name = saved.name ?? saved.host
        case .found(let f):
            o = .init(host: f.host, port: f.port, name: clientName, kind: "native", identity: identity, pinnedServerKey: f.serverKey, tls: f.tls)
            o.pairRequest = true
            name = f.name
        }
        open(o, fallbacks: next, name: name)
    }

    func open(_ o: MatrixClient.Options, fallbacks: [MatrixClient.Options], name: String) {
        if let key = o.pinnedServerKey, let existing = sessions.first(where: { $0.serverKey == key }) {
            if existing.isIn || existing.workspace != nil { show(existing) }
            else { pickerSession = existing; home.setStatus("Already connecting to \(existing.displayName)…") }
            return
        }
        let s = ViewerSession(app: self, options: o, fallbacks: fallbacks, name: name)
        sessions.append(s)
        pickerSession = s
        home.hideCode()
        home.setStatus("Connecting to \(name)…")
        s.connect()
    }

    /// A Mac reached by address turned out to be one already open: keep the open one.
    func alreadyOpen(key: Data, except s: ViewerSession) -> Bool {
        guard let other = sessions.first(where: { $0 !== s && $0.serverKey == key }) else { return false }
        remove(s); s.end()
        if other.workspace != nil { show(other); home.setStatus("") }
        if pickerSession === s { pickerSession = other.isIn ? nil : other }
        return true
    }

    private func remove(_ s: ViewerSession) {
        sessions.removeAll { $0 === s }
        s.workspace?.remove(s)
        if pickerSession === s { pickerSession = nil; home.hideCode() }
        sessionsChanged()
    }

    /// Disconnect from a Mac for good (its tab closed, Disconnect chosen, or its window closed).
    func close(_ s: ViewerSession) {
        s.end()
        remove(s)
        rebuildTargetMenu()
    }

    func pickerStatus(_ s: ViewerSession, _ text: String) { if pickerSession === s { home.setStatus(text) } }

    func askForCode(_ s: ViewerSession, server: String) {
        pickerSession = s
        showHome()
        home.askForCode(server: server)
    }

    func pairingEnded(_ s: ViewerSession) { if pickerSession === s { home.hideCode() } }

    /// In: the first time, it gets its place (the main window's sidebar, or a window of its own) and
    /// comes to the front. After a reconnect it stays where it is.
    func sessionAdmitted(_ s: ViewerSession) {
        if pickerSession === s {
            pickerSession = nil
            home.hideCode()
            home.setStatus("")
        }
        if s.workspace == nil {
            let w: Workspace
            if ViewerSettings.current.layout == .windows {
                w = Workspace(app: self, home: nil)
                workspaces.append(w)
                // Each new Mac a little down and to the right of the window in front, rather than on top of it.
                if let front = NSApp.keyWindow ?? main.window as NSWindow? {
                    w.window.setFrame(front.frame, display: false)
                    w.window.setFrameTopLeftPoint(w.window.cascadeTopLeft(from: NSPoint(x: front.frame.minX, y: front.frame.maxY)))
                }
            } else {
                w = main
            }
            w.add(s)
            bringForward()
            w.window.makeKeyAndOrderFront(nil)
            w.focusSelected()
        }
        sessionsChanged()
    }

    /// Refused, or never reached: back to Home, with the reason. The other Macs stay open.
    func sessionFailed(_ s: ViewerSession, _ text: String) {
        remove(s); s.end()
        if opt("link") != nil && sessions.isEmpty && !main.window.isVisible {
            let a = NSAlert(); a.messageText = "Cannot connect"; a.informativeText = text; a.runModal(); NSApp.terminate(nil); return
        }
        showHome(status: text)
    }

    /// Home marks the Macs that are open; the menu bar icon reads the sessions when its menu opens.
    func sessionsChanged() {
        home.connected = Set(sessions.filter(\.isIn).compactMap(\.serverKey))
        workspaces.forEach { $0.savedChanged() }
        if !quitting && opt("exit-after") == nil { saveOpenServers(sessions.filter(\.isIn).compactMap { $0.serverKey?.hex }) }
    }

    @objc func showSetup() { setup.show() }
    @objc func showStatus() { status.show() }
    @objc func showSettings() { settings.show() }
    /// Connect to a Mac… (⌘K): Home, with the address field ready.
    @objc func showPicker() { sessionsChanged(); showHome(status: ""); home.focusAddress() }

    // MARK: system shortcuts

    /// Route shortcuts macOS normally keeps (Command+Tab, Command+Space, Mission Control keys) to the
    /// target in front while it is being controlled. Needs the Accessibility permission, which macOS asks for.
    @objc func toggleSystemShortcuts() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap); eventTap = nil
            return
        }
        let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        guard trusted else {
            let a = NSAlert()
            a.messageText = "Accessibility permission is needed"
            a.informativeText = "To send Command+Tab and similar shortcuts to the target, allow Matrix under System Settings > Privacy & Security > Accessibility, then choose this menu item again."
            a.runModal()
            return
        }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<AppDelegate>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = me.eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            // Only while a Matrix window is in front and controlling; otherwise the Mac behaves normally.
            guard let s = me.keySession, s.haveControl, s.hasKeyboard, let ns = NSEvent(cgEvent: event) else {
                return Unmanaged.passUnretained(event)
            }
            // Keep the viewer's own shortcuts local.
            if ns.type == .keyDown || ns.type == .keyUp, isViewerShortcut(ns) { return Unmanaged.passUnretained(event) }
            switch ns.type {
            case .keyDown: s.view.keyDown(with: ns)
            case .keyUp: s.view.keyUp(with: ns)
            case .flagsChanged: s.view.flagsChanged(with: ns)
            default: return Unmanaged.passUnretained(event)
            }
            return nil                                  // consumed: macOS does not act on it
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: CGEventMask(mask), callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            print("could not create the event tap"); return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleSystemShortcuts) { item.state = eventTap != nil ? .on : .off }
        if item.action == #selector(nextSession) || item.action == #selector(previousSession) { return workspaces.contains { !$0.sessions.isEmpty } }
        return true
    }

    // MARK: menus

    /// Control, Power and Target act on the Mac in front: their items have no fixed target, so they
    /// reach its session through the responder chain, and are disabled while no Mac is in front.
    func buildMenu() {
        let main = NSMenu()
        let app = NSMenuItem(); main.addItem(app)
        app.submenu = NSMenu()
        app.submenu!.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        app.submenu!.addItem(.separator())
        app.submenu!.addItem(withTitle: "Connect to a Mac…", action: #selector(showPicker), keyEquivalent: "k")
        app.submenu!.addItem(withTitle: "Status", action: #selector(showStatus), keyEquivalent: "i")
        app.submenu!.addItem(withTitle: "Share This Mac…", action: #selector(showSetup), keyEquivalent: "")
        app.submenu!.addItem(.separator())
        app.submenu!.addItem(withTitle: "Quit Matrix", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let control = NSMenuItem(); main.addItem(control)
        let m = NSMenu(title: "Control"); control.submenu = m
        m.addItem(withTitle: "Take Control", action: #selector(ViewerSession.takeControl), keyEquivalent: "")
        m.addItem(withTitle: "Release Control", action: #selector(ViewerSession.releaseControl), keyEquivalent: "")
        m.addItem(withTitle: "Capture Pointer (Relative Mouse)", action: #selector(ViewerSession.togglePointerCapture), keyEquivalent: "")
        m.addItem(withTitle: "Send System Shortcuts to Target", action: #selector(toggleSystemShortcuts), keyEquivalent: "")
        m.addItem(withTitle: "Play Target Audio", action: #selector(ViewerSession.toggleAudio), keyEquivalent: "")
        m.addItem(.separator())
        let paste = m.addItem(withTitle: "Type Clipboard on Target", action: #selector(ViewerSession.pasteClipboard), keyEquivalent: "v")
        paste.keyEquivalentModifierMask = [.command, .shift]
        m.addItem(withTitle: "Stop Typing", action: #selector(ViewerSession.cancelPaste), keyEquivalent: "")
        m.addItem(withTitle: "Put Clipboard on Target's Clipboard (needs the daemon)", action: #selector(ViewerSession.sendClipboard), keyEquivalent: "")
        m.addItem(.separator())
        // Combinations macOS keeps for itself, or that would be dangerous to press locally.
        m.addItem(withTitle: "Send Ctrl+Alt+Delete", action: #selector(ViewerSession.sendCtrlAltDel), keyEquivalent: "")
        m.addItem(withTitle: "Send Alt+Tab", action: #selector(ViewerSession.sendAltTab), keyEquivalent: "")
        m.addItem(withTitle: "Send GUI (Windows/Command) Key", action: #selector(ViewerSession.sendGui), keyEquivalent: "")
        m.addItem(withTitle: "Send GUI+Tab", action: #selector(ViewerSession.sendGuiTab), keyEquivalent: "")
        m.addItem(withTitle: "Send GUI+Space", action: #selector(ViewerSession.sendGuiSpace), keyEquivalent: "")
        m.addItem(withTitle: "Send Print Screen", action: #selector(ViewerSession.sendPrintScreen), keyEquivalent: "")
        m.addItem(.separator())
        m.addItem(withTitle: "Disconnect", action: #selector(ViewerSession.disconnect), keyEquivalent: "")
        let power = NSMenuItem(); main.addItem(power)
        let pm = NSMenu(title: "Power"); power.submenu = pm
        pm.addItem(withTitle: "Press Power Button", action: #selector(ViewerSession.powerPress), keyEquivalent: "")
        pm.addItem(withTitle: "Hold Power Button (Force Off)…", action: #selector(ViewerSession.powerHold), keyEquivalent: "")
        pm.addItem(withTitle: "Press Reset Button…", action: #selector(ViewerSession.powerReset), keyEquivalent: "")
        let targets = NSMenuItem(); main.addItem(targets)
        targetMenu = NSMenu(title: "Target"); targets.submenu = targetMenu
        let view = NSMenuItem(); main.addItem(view)
        let vm = NSMenu(title: "View"); view.submenu = vm
        let sidebar = vm.addItem(withTitle: "Show Sidebar", action: #selector(NSSplitViewController.toggleSidebar(_:)), keyEquivalent: "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        let full = vm.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.command, .control]
        // The Window menu: Home and the open Macs by number, and the windows (macOS lists those).
        // Command shortcuts reach these only while the keyboard is on this Mac (Home, or after the
        // ⌃⌥⌘ escape); otherwise they go to the target. ⌘` and ⇧⌘` always stay here.
        let window = NSMenuItem(); main.addItem(window)
        let wm = NSMenu(title: "Window"); window.submenu = wm
        wm.addItem(withTitle: "Close Tab", action: #selector(Workspace.closeTab(_:)), keyEquivalent: "w")
        let closeWindow = wm.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        closeWindow.keyEquivalentModifierMask = [.command, .shift]
        wm.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        wm.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        wm.addItem(.separator())
        wm.addItem(withTitle: "Home", action: #selector(Workspace.showHomeItem(_:)), keyEquivalent: "0")
        for n in 1...9 {
            let i = wm.addItem(withTitle: "Mac \(n)", action: #selector(Workspace.selectNumbered(_:)), keyEquivalent: "\(n)")
            i.tag = n
        }
        wm.addItem(withTitle: "Next Mac", action: #selector(nextSession), keyEquivalent: "`")
        let previous = wm.addItem(withTitle: "Previous Mac", action: #selector(previousSession), keyEquivalent: "`")
        previous.keyEquivalentModifierMask = [.command, .shift]
        wm.addItem(.separator())
        wm.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.windowsMenu = wm
        NSApp.mainMenu = main
    }

    private var targetMenu: NSMenu?

    /// ⌘` and ⇧⌘`: the next (or previous) open Mac, across every window, in sidebar order.
    @objc func nextSession() { stepSession(1) }
    @objc func previousSession() { stepSession(-1) }
    private func stepSession(_ by: Int) {
        let open = workspaces.flatMap(\.sessions)
        guard !open.isEmpty else { return }
        let i = open.firstIndex { $0 === keySession }.map { ($0 + by + open.count) % open.count } ?? (by > 0 ? 0 : open.count - 1)
        show(open[i])
    }

    /// Test hook (`--exit-after`): one line of statistics per open connection, then exit (0 if every one showed video).
    func reportAndExit() {
        let all = sessions
        guard !all.isEmpty else { print("{\"frames\":0}"); exit(1) }
        let group = DispatchGroup()
        var ok = true
        for s in all {
            group.enter()
            s.report { line, good in print(line); ok = ok && good; group.leave() }
        }
        group.notify(queue: .main) { exit(ok ? 0 : 1) }
    }

    /// The Target menu lists the targets of the Mac in front.
    func rebuildTargetMenu() {
        guard let menu = targetMenu else { return }
        menu.removeAllItems()
        for t in keySession?.knownTargets ?? [] {
            let item = menu.addItem(withTitle: t.name, action: #selector(ViewerSession.pickTarget(_:)), keyEquivalent: "")
            item.representedObject = t.tid
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()

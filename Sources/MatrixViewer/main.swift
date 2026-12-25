import AppKit
import AVFoundation
import MatrixProtocol
import MatrixCrypto
import MatrixTransport
import MatrixMedia
import MatrixHID
import MatrixClient
import MatrixServerMain
import MatrixUpdate

// Matrix: the native macOS client, and the server too when started with --serve. One app, so a
// Mac that shares its screen and one that views others need the same thing installed, and macOS
// permissions are granted to one app.
//   Matrix --serve [server options]                             run the server (see MatrixServerMain)
//   Matrix                                                     the last server, or a list of the servers on the network
//   Matrix --link 'matrix://host:port?pk=..&token=..'          pair with a link (remembers the server)
//   --audio                                                    start with the target's sound on
// Test hooks: --exit-after <seconds> prints statistics as JSON and quits; --audio-volume 0 plays silently;
//             --appearance light|dark overrides the system's; --preview <state> shows one of Home's banners,
//             or (live-…) does something to the first open Mac once it has a picture.
//             --snapshot <png>|window [--snapshot-after s] draws the main window to a file and quits, or prints its
//             window number for `screencapture -l` (which also draws the sidebar's glass).
//             --update-check-and-install (development-key builds) checks the update feed, installs and quits.

// The update helper: this executable, run from the verified backup of the version being replaced.
if CommandLine.arguments.contains(UpdateHelper.flag) { UpdateHelper.main(CommandLine.arguments) }
if CommandLine.arguments.contains("--check-permissions") { checkPermissionsAndExit() }
if CommandLine.arguments.contains("--serve") {
    // The server shares this app's bundle and touches AppKit (display names), which checks it in
    // with LaunchServices. Info.plist's LSUIElement would make it a menu bar app, and then opening
    // Matrix.app is sent to it (it has no windows: "Matrix is not open anymore") and the viewer's
    // one-Matrix-per-user check hands over to it and quits. Background-only keeps it out of the
    // way, but does not stop macOS from sending it the click: see `ServiceApp`.
    NSApplication.shared.setActivationPolicy(.prohibited)
    runMatrixServer(arguments: CommandLine.arguments.filter { $0 != "--serve" })
}
setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: "--" + name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
// Test hook, development-key builds only: check, install and quit (see `runUpdateHookAndExit`).
if args.contains("--update-check-and-install") { MainActor.assumeIsolated { runUpdateHookAndExit() } }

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
    /// How its picture was last scaled (View menu); nil for fitted to the window.
    var scaling: ScalingMode?
    /// How good a picture to ask it for; nil for automatic.
    var quality: PictureQuality?
    /// Set its display to the size of the window here while it is viewed.
    var matchesWindow: Bool?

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
        if server.scaling == nil { server.scaling = old.scaling }
        if server.quality == nil { server.quality = old.quality }
        if server.matchesWindow == nil { server.matchesWindow = old.matchesWindow }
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

/// Put back a Mac that was just forgotten (Undo), as it was.
func restoreServer(_ server: SavedServer) {
    saveServers(loadSavedServers().filter { $0.serverKey != server.serverKey } + [server])
}

/// Remember how a saved Mac's picture is scaled.
func saveScaling(key: String, _ mode: ScalingMode) {
    saveServers(loadSavedServers().map { var s = $0; if s.serverKey == key { s.scaling = mode == .fit ? nil : mode }; return s })
}

/// Remember how good a picture to ask a saved Mac for.
func saveQuality(key: String, _ quality: PictureQuality) {
    saveServers(loadSavedServers().map { var s = $0; if s.serverKey == key { s.quality = quality == .automatic ? nil : quality }; return s })
}

/// Remember whether a saved Mac's display follows the window here.
func saveMatchesWindow(key: String, _ on: Bool) {
    saveServers(loadSavedServers().map { var s = $0; if s.serverKey == key { s.matchesWindow = on ? true : nil }; return s })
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
    /// The messages over the picture: waiting, no signal, reconnecting, and what just changed.
    let hud = HUDOverlay()
    /// Where the picture sits in the view, which is also what a pointer position means on the target.
    private(set) var geometry = VideoGeometry()
    var videoSize: CGSize {
        get { geometry.videoSize }
        set { if newValue != geometry.videoSize { geometry.videoSize = newValue; needsLayout = true; onGeometryChanged?() } }
    }
    var screenSize: CGSize? {
        get { geometry.screenSize }
        set { if newValue != geometry.screenSize { geometry.screenSize = newValue; needsLayout = true } }
    }
    /// Fitted to the view, or at actual size (and then panned where it is larger than the view).
    var scaling: ScalingMode {
        get { geometry.mode }
        set { if newValue != geometry.mode { geometry.mode = newValue; geometry.pan = .zero; needsLayout = true } }
    }
    var onGeometryChanged: (() -> Void)?
    /// The view itself has another size (its window was resized, say).
    var onResized: (() -> Void)?
    var onKey: ((UInt16, Bool) -> Void)?
    var onPointer: ((UInt16, UInt16) -> Void)?
    var onButtons: ((UInt8) -> Void)?
    var onWheel: ((Int16, Int16) -> Void)?
    var onRelative: ((Int16, Int16) -> Void)?
    /// Pointer captured: movement is sent as relative deltas and the local pointer stays put.
    /// Needed for targets that ignore absolute pointing devices, such as many firmware setup screens.
    var relativeMode = false { didSet { if relativeMode { hud.pointer = nil } } }
    /// The escape: ⌃⌥⌘ pressed together and released with no other key in between. Always handled
    /// here, never sent on as a shortcut: it gives the keyboard and pointer back to this Mac.
    var onEscape: (() -> Void)?
    /// The Esc key went down. True if the viewer used it itself (to stop typing a paste), so it
    /// must not reach the target as well.
    var onCancelKey: (() -> Bool)?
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
    /// The click that gave the picture the keyboard is not for the target: its release is dropped too.
    private var swallowingClick = false
    private var panTimer: Timer?
    static let escapeChord: NSEvent.ModifierFlags = [.control, .option, .command]

    /// Input goes to the target only while the picture has the keyboard; after the escape (or a
    /// click elsewhere) pointer movement over it stays on this Mac too, until it is clicked again.
    var hasFocus: Bool { window?.firstResponder === self }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let root = CALayer()
        // Black behind the picture whatever the appearance, as around any video; what is written
        // over it goes in the HUD, which brings its own background.
        root.backgroundColor = NSColor.black.cgColor
        root.masksToBounds = true
        layer = root
        // The layer is given exactly the picture's rectangle, so there is one place that decides it.
        display.videoGravity = .resize
        root.addSublayer(display)
        addSubview(hud)
        NSLayoutConstraint.activate([
            hud.topAnchor.constraint(equalTo: topAnchor), hud.bottomAnchor.constraint(equalTo: bottomAnchor),
            hud.leadingAnchor.constraint(equalTo: leadingAnchor), hud.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityRoleDescription("remote screen")
        setAccessibilityHelp("Click to control this Mac. Press and release Control, Option and Command together to bring the keyboard back.")
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        if geometry.viewSize != bounds.size { geometry.viewSize = bounds.size; onResized?() }
        geometry.backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        geometry.pan = geometry.clampedPan
        CATransaction.begin(); CATransaction.setDisableActions(true)
        display.frame = geometry.videoRect
        CATransaction.commit()
        hud.pictureRect = geometry.videoRect
        window?.invalidateCursorRects(for: self)
    }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsLayout = true }

    /// While controlling, the target draws its own pointer; hide ours over the picture.
    var hidesCursor = false { didSet { window?.invalidateCursorRects(for: self) } }
    private static let invisibleCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
    override func resetCursorRects() { if hidesCursor && hasFocus { addCursorRect(videoRect.intersection(bounds), cursor: VideoView.invisibleCursor) } }

    override var acceptsFirstResponder: Bool { true }
    override func resignFirstResponder() -> Bool {
        escapeArmed = false; escapeSpoilt = false; stopPanning()
        DispatchQueue.main.async { self.window?.invalidateCursorRects(for: self); self.onFocusLost?() }
        return true
    }
    override func becomeFirstResponder() -> Bool {
        DispatchQueue.main.async { self.window?.invalidateCursorRects(for: self); self.onFocusGained?() }
        return true
    }
    /// The click that brings the window forward only does that: it is not passed to the target.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(t); tracking = t
    }

    /// The marks over the picture make way for the pointer, whoever it belongs to just now. A
    /// captured pointer is parked and hidden, and is nowhere as far as they are concerned.
    private func track(_ e: NSEvent?) { hud.pointer = relativeMode ? nil : e.map { convert($0.locationInWindow, from: nil) } }
    override func mouseEntered(with e: NSEvent) { track(e) }
    override func mouseExited(with e: NSEvent) { track(nil) }

    /// The event for a key that says which character it stands for, where the server can use that
    /// (see `KeyTranslator`); nil to send the position alone.
    var keyEvent: ((NSEvent) -> InputEvent?)?
    var onKeyEvent: ((InputEvent) -> Void)?

    // Keyboard: physical keys, with what they type here added to them.
    override func keyDown(with e: NSEvent) {
        // Esc on its own is offered to the viewer first (it stops a paste being typed).
        if e.keyCode == 0x35, !e.isARepeat, e.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           onCancelKey?() == true { return }
        if !e.modifierFlags.intersection(VideoView.escapeChord).isEmpty { escapeArmed = false; escapeSpoilt = true }
        guard !e.isARepeat, let u = KeyMaps.macVirtualKey[e.keyCode] else { return }
        heldKeys.insert(u)
        if let event = keyEvent?(e) { onKeyEvent?(event) } else { onKey?(u, true) }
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

    /// The rectangle the picture occupies in the view. At actual size it can be larger than the view.
    var videoRect: CGRect { geometry.videoRect }

    private func pointer(_ e: NSEvent) {
        if relativeMode {
            let dx = Int16(max(-1000, min(1000, e.deltaX))), dy = Int16(max(-1000, min(1000, e.deltaY)))
            if dx != 0 || dy != 0 { onRelative?(dx, dy) }
            return
        }
        let p = convert(e.locationInWindow, from: nil)
        if let a = geometry.absolute(p) { onPointer?(a.x, a.y) }
        if panTimer == nil, geometry.edgePanVelocity(at: p) != .zero { startPanning() }
    }

    // MARK: panning (actual size, larger than the view)

    /// Scroll the picture by this much, in points (x to the right, y downwards).
    private func pan(by delta: CGPoint) {
        let before = geometry.clampedPan
        geometry.pan = CGPoint(x: before.x + delta.x, y: before.y + delta.y)
        geometry.pan = geometry.clampedPan
        if geometry.pan != before { needsLayout = true }
    }

    /// While the target has the pointer the scroll wheel is the target's, so the picture scrolls
    /// when the pointer is held against an edge of the view, as a larger screen would.
    private func startPanning() {
        var last = CACurrentMediaTime()
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            guard let self, let window = self.window, self.hasFocus, !self.relativeMode else { self?.stopPanning(); return }
            let p = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            let v = self.geometry.edgePanVelocity(at: p)
            guard v != .zero, self.bounds.insetBy(dx: -1, dy: -1).contains(p) else { self.stopPanning(); return }
            let now = CACurrentMediaTime(), dt = CGFloat(min(now - last, 0.1)); last = now
            self.pan(by: CGPoint(x: v.x * dt, y: v.y * dt))
            // The pointer has not moved, but the picture under it has.
            if let a = self.geometry.absolute(p) { self.onPointer?(a.x, a.y) }
        }
        RunLoop.main.add(t, forMode: .common)
        panTimer = t
    }
    private func stopPanning() { panTimer?.invalidate(); panTimer = nil }

    private func button(_ e: NSEvent, _ down: Bool) {
        let bit: UInt8 = [0: 1, 1: 2, 2: 4, 3: 8, 4: 16][e.buttonNumber] ?? 0
        if down { buttons |= bit } else { buttons &= ~bit }
        pointer(e); onButtons?(buttons)
    }
    override func mouseMoved(with e: NSEvent) { track(e); if hasFocus { pointer(e) } }
    override func mouseDragged(with e: NSEvent) { track(e); if hasFocus { pointer(e) } }
    override func rightMouseDragged(with e: NSEvent) { if hasFocus { pointer(e) } }
    override func otherMouseDragged(with e: NSEvent) { if hasFocus { pointer(e) } }
    override func mouseDown(with e: NSEvent) {
        guard hasFocus else {
            // This click is the one that gives the picture the keyboard (and asks for control). The
            // target must not see it: the person aimed at the picture, not at what is in it.
            swallowingClick = true
            window?.makeFirstResponder(self); onClick?()
            return
        }
        onClick?(); button(e, true)
    }
    override func mouseUp(with e: NSEvent) {
        if swallowingClick { swallowingClick = false; return }
        if hasFocus { button(e, false) }
    }
    override func rightMouseDown(with e: NSEvent) { if hasFocus { button(e, true) } }
    override func rightMouseUp(with e: NSEvent) { if hasFocus { button(e, false) } }
    override func otherMouseDown(with e: NSEvent) { if hasFocus { button(e, true) } }
    override func otherMouseUp(with e: NSEvent) { if hasFocus { button(e, false) } }
    override func scrollWheel(with e: NSEvent) {
        guard hasFocus else {
            // The keyboard is on this Mac, so scrolling is too: it moves the picture, where there is more of it.
            let step: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 10
            pan(by: CGPoint(x: -e.scrollingDeltaX * step, y: -e.scrollingDeltaY * step))
            return
        }
        // Trackpads report points; wheels report lines. Both become 1/120ths of a detent.
        let scale: CGFloat = e.hasPreciseScrollingDeltas ? 12 : 120
        let dy = Int16(max(-3000, min(3000, e.scrollingDeltaY * scale))), dx = Int16(max(-3000, min(3000, -e.scrollingDeltaX * scale)))
        if dy != 0 || dx != 0 { onWheel?(dy, dx) }
    }
    /// Forget everything held. Called whenever the target is told to release all, so local
    /// bookkeeping cannot disagree with it (a modifier released in another app, for example).
    func resetInputState() { buttons = 0; heldModifiers.removeAll(); heldKeys.removeAll(); swallowingClick = false }
}

/// The app: the main window (Home and the Macs open in it), any windows of their own for Macs
/// (see Settings), Sharing, Share This Mac, the menu bar icon, the main menu, and the open
/// connections, one `ViewerSession` per Mac.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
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
    let sharing = SharingWindow()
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
        // The sharing service does not count, whatever kind of app macOS has it down as.
        if opt("exit-after") == nil, !args.contains("--setup"),
           let other = MatrixID.all.flatMap({ NSRunningApplication.runningApplications(withBundleIdentifier: $0) })
            .first(where: { $0.processIdentifier != getpid() && !$0.isTerminated && !MatrixProcess.windowless($0.processIdentifier) }), Bundle.main.bundleIdentifier != nil {
            // Unless that one is out of date: Matrix was replaced, or a newer copy opened, while it ran.
            guard let url = other.bundleURL, let mine = AppCopy(at: Bundle.main.bundleURL), mine.installed, isOutdated(other, at: url, mine: mine) else {
                if !trayMode { showWindow(of: other) }
                exit(0)
            }
            other.terminate()
            let until = Date().addingTimeInterval(5)
            while !other.isTerminated && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            guard other.isTerminated else { other.activate(); exit(0) }          // it is asking something
        }
        if opt("exit-after") == nil {
            DistributedNotificationCenter.default().addObserver(forName: MatrixProcess.open, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reopen() }
            }
        }
        if opt("exit-after") == nil, opt("snapshot") == nil, !args.contains("--setup") {
            openNewerCopy()
            SharingService.followThisApp { [weak self] in
                // Another signature may mean that macOS asks for its permissions again.
                DispatchQueue.global().async { if SetupWizard.needsAttention() { DispatchQueue.main.async { self?.bringForward(); self?.setup.show() } } }
            }
        }
        // Test hook: `--appearance light|dark`, whatever the system is set to.
        if let name = opt("appearance") { NSApp.appearance = NSAppearance(named: name == "dark" ? .darkAqua : .aqua) }
        buildMenu()
        // Updates: the new version reports in to the relaunch helper; checks are not made in test runs.
        UpdateController.shared.start(app: self, automatic: opt("exit-after") == nil && opt("snapshot") == nil)
        home.onChoose = { [weak self] choice in self?.choose(choice) }
        home.onCode = { [weak self] typed in self?.pickerSession?.submitCode(typed) }
        home.onCancel = { [weak self] in self?.cancelPending() }
        home.onChange = { [weak self] in self?.workspaces.forEach { $0.savedChanged() } }
        sharing.onShowSetup = { [weak self] in self?.setup.show() }
        ThisKeyboard.watch()
        tray.onStatus = { [weak self] in self?.bringForward(); self?.sharing.show() }
        tray.onSetup = { [weak self] in self?.bringForward(); self?.setup.show() }
        tray.onPicker = { [weak self] in self?.bringForward(); self?.showPicker() }
        tray.onConnect = { [weak self] saved in self?.bringForward(); self?.choose(.saved(saved)) }
        tray.sessions = { [weak self] in self?.sessions.filter(\.isIn) ?? [] }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { self?.dropToMenuBarIfIdle() }
        }
        if opt("exit-after") == nil { tray.install() }
        if !trayMode { NSApp.setActivationPolicy(.regular) }       // Info.plist starts Matrix without a Dock icon (server, tray)
        let tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.sessions.forEach { $0.tick() }; self?.updateSystemShortcuts(); self?.updateVideoVisibility()
        }
        tick.tolerance = 0.2                    // lets macOS fold this wake-up in with others
        // Pictures nobody can see stop streaming (see `VideoPause`): hear at once when that changes.
        // And how many frames a second a picture is worth follows the keyboard and Low Power Mode.
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                     NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                     NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(updateVideoVisibility), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in self?.updateVideoVisibility() }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.screensAsleep = true; self?.updateVideoVisibility() }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.screensAsleep = false; self?.updateVideoVisibility() }
        // macOS's shortcuts follow the keyboard (the 1 s tick above is only a backstop).
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, ViewerSettings.changed] {
            NotificationCenter.default.addObserver(self, selector: #selector(updateSystemShortcuts), name: name, object: nil)
        }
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
            sharing.show()
        } else if let link = opt("link") {
            guard let o = MatrixClient.Options(link: link, name: clientName, kind: "native", identity: identity) else {
                fatal("The pairing link is not valid.", "Use the complete link printed by matrix-server.")
            }
            showHome()
            open(o, fallbacks: [], name: o.host, choice: .link(link))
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
        if let state = opt("preview") { preview(state) }
        if let path = opt("snapshot") { snapshot(to: path) }
    }

    /// Test hook (`--snapshot <png> [--snapshot-after <seconds>]`): the main window as it is drawn,
    /// written to a file, and then quit. For looking at a layout without a screen recording.
    private var previewWindow: NSWindow?
    private func snapshot(to path: String) {
        let delay = opt("snapshot-after").flatMap(Double.init) ?? 2
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            // `--snapshot window`: print the window's number for `screencapture -l`, which also draws the sidebar's glass.
            if path == "window" { print("window: \((previewWindow ?? main.window).windowNumber)"); return }
            // A popover is a window of its own: with one open, it is what is being looked at.
            let popover = main.window.childWindows?.first { $0.isVisible && $0.className.contains("Popover") }
            let window = previewWindow ?? popover ?? main.window
            guard let view = window.contentView?.superview ?? window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
            view.cacheDisplay(in: view.bounds, to: rep)
            let ok = (try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))) != nil
            exit(ok ? 0 : 1)
        }
    }

    /// Test hook (`--preview progress|code|pairing|error|security|favourite`): Home's banner in one
    /// of its states, which otherwise take a second Mac and a failed pairing to see, or the page
    /// of the first favourite.
    /// `sharing-overview|sharing-devices|sharing-rules|sharing-agents` and `settings-general|settings-keyboard|settings-updates`
    /// show that window, and `--snapshot` is then of it.
    private func preview(_ state: String) {
        let name = "Studio Mac"
        if let i = ["overview", "devices", "rules", "agents"].firstIndex(where: { state == "sharing-\($0)" }) {
            sharing.show(SharingWindow.Pane(rawValue: i)); previewWindow = sharing.window; return
        }
        if let i = ["general", "keyboard", "updates"].firstIndex(where: { state == "settings-\($0)" }) {
            settings.show(pane: i); previewWindow = settings.window; return
        }
        switch state {
        case "favourite": if let f = home.favorites.first { main.select(.favorite(f.serverKey), focus: false) }
        case "progress": home.showProgress("Connecting to \(name)…")
        case "code": home.askForCode(server: name); home.focusCode()
        case "pairing": home.askForCode(server: name); home.showPairing()
        case "error": home.showError(.init(title: "Cannot reach \(name)", text: "Check that Matrix is running there, or try its address."), retry: {})
        case "security":
            home.showError(.init(title: "The code did not match", text: "If you typed the code exactly as \(name) showed it, another device may be intercepting the connection: do not pair on this network. If it was a slip of the fingers, try again for a new code.", security: true), retry: {})
        case "tabs": Workspace.showsTabsInWindow = true
        default: break
        }
        guard state.hasPrefix("live-") || state == "tabs" else { return }
        // The rest need a Mac on show with a picture (`--link` to a test server): wait for it.
        var waited = 0
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            waited += 1
            guard let self, waited < 60 else { timer.invalidate(); return }
            // A second or two more, for the first figures (a still picture never has all of them).
            guard let s = self.sessions.first, s.isIn, s.hasPicture, s.stats.p50 != nil || waited > 8 else { return }
            timer.invalidate()
            self.previewLive(state, s)
        }
    }

    /// Test hooks that act on the first open Mac once it shows a picture, to look at (or check) what
    /// otherwise takes a hand on the mouse: `--preview live-quality|live-advanced|live-menus|live-control|live-record|live-display|live-cycle|
    /// live-force-off|live-press|live-select|live-screenshot|live-ocr`. The last two print what they did.
    private func previewLive(_ state: String, _ s: ViewerSession) {
        switch state {
        case "tabs": s.workspace?.savedChanged()
        case "live-quality": s.workspace?.showQuality(nil)
        case "live-advanced": s.setQuality(PictureQuality(height: 720, bitrate: 10_000_000)); s.workspace?.showQuality(nil)
        case "live-menus":
            // The menus that are filled in as they open, as text.
            func show(_ menu: NSMenu, _ indent: String) {
                for i in menu.items where !i.isSeparatorItem { print("menu: \(indent)\(i.state == .on ? "✓" : "-") \(i.title)\(i.isEnabled ? "" : " (off)")"); if let sub = i.submenu { show(sub, indent + "  ") } }
            }
            let quality = NSMenu(), display = NSMenu()
            ViewerMenus.quality(into: quality, of: s); ViewerMenus.displayResolution(into: display, of: s)
            show(quality, ""); show(display, "display ")
        case "live-control": s.takeControl(); s.setAudio(true)
        case "live-record": s.toggleRecording()
        case "live-display": if s.displays.count > 1 { s.showDisplay(s.displays[1].id) }
        case "live-cycle": s.powerCycle()
        case "live-force-off": s.powerHold()
        case "live-press": s.powerPress()
        case "live-select": s.copyTextFromScreen()
        case "live-screenshot":
            s.saveScreenshotFile { url in print("screenshot: \(url?.path ?? "none")") }
        case "live-ocr":
            let size = s.view.videoSize, began = Date()
            s.copyText(in: CGRect(origin: .zero, size: size), of: size) { text in
                print("ocr (\(String(format: "%.1f", Date().timeIntervalSince(began))) s): \((text ?? "").replacingOccurrences(of: "\n", with: " | "))")
            }
        default: break
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        SystemShortcuts.held = false
        UpdateController.shared.installAtQuit()         // an update that is ready goes in now
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !tray.isInstalled }

    /// Opening Matrix again (Finder, Dock, `open`) while it runs: show what a fresh launch would.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        reopen()
        return true
    }

    private func reopen() {
        openNewerCopy()
        let visible = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
        if !visible || NSApp.activationPolicy() == .accessory { openMain() } else { bringForward() }
    }

    /// Have the Matrix that is running already come forward with its window; from the menu bar it has none open.
    private func showWindow(of other: NSRunningApplication) {
        NSApp.yieldActivation(to: other)
        DistributedNotificationCenter.default().postNotificationName(MatrixProcess.open, object: nil, userInfo: nil, deliverImmediately: true)
        other.activate()
    }

    /// `other` runs an older release than this one: from an older copy, or from this one before it was replaced.
    private func isOutdated(_ other: NSRunningApplication, at url: URL, mine: AppCopy) -> Bool {
        if url.standardizedFileURL.path != mine.path { return AppCopy(at: url).map { mine.newer(than: $0) } ?? true }
        guard let began = other.launchDate, let placed = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate else { return false }
        return began < placed
    }

    /// The service runs a newer copy of Matrix than this: have that one opened instead, so that the
    /// two are the same. Only one signed by the same people.
    private func openNewerCopy() {
        guard sessions.isEmpty, let mine = AppCopy(at: Bundle.main.bundleURL), let path = ServiceCopy.app(ofAgent: SharingService.agentPlist),
              case .handOver = ServiceCopy.action(mine: mine, service: (path, AppCopy(at: URL(fileURLWithPath: path))), running: nil, alive: false),
              let requirement = try? CodeCheck.runningRequirement(),
              (try? CodeCheck.validate(app: URL(fileURLWithPath: path), requirement: requirement)) != nil else { return }
        let c = NSWorkspace.OpenConfiguration(); c.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: c) { _, error in if error == nil { exit(0) } }
    }

    /// What a launch without arguments shows: the main window, with the Macs already open (or, at
    /// launch, the ones open when Matrix last quit) and otherwise Home. A Mac that shares its screen
    /// and has never viewed another gets its Sharing window too.
    func openMain() {
        bringForward()
        main.window.makeKeyAndOrderFront(nil)
        workspaces.filter { $0 !== main }.forEach { $0.window.orderFront(nil) }
        if !sessions.isEmpty { return }
        if !reopenLast() {
            home.clearBanner()
            if SharingService.installed && home.saved.isEmpty { sharing.show() }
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

    /// ⌘Q stays with the viewer even while a target has the keyboard, so it is easily pressed
    /// meaning the target's app. With Macs open, ask first, and offer to send it there instead.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let open = sessions.filter(\.isIn)
        // Relaunching for an update: anyone controlling a target was asked already.
        guard !open.isEmpty, ViewerSettings.current.confirmQuit, opt("exit-after") == nil, !UpdateController.shared.relaunching else { quitting = true; return .terminateNow }
        // The Mac being typed into, if any: asked now, because the question itself takes the keyboard away.
        let typedInto = keySession.flatMap { $0.hasKeyboard && $0.haveControl ? $0 : nil }
        let a = NSAlert()
        a.messageText = open.count == 1 ? "Quit Matrix and disconnect from \(open[0].displayName)?" : "Quit Matrix and disconnect \(open.count) Macs?"
        if ViewerSettings.current.reopenAtLaunch {
            a.informativeText = open.count == 1 ? "It will be opened again the next time Matrix starts." : "They will be opened again the next time Matrix starts."
        }
        a.addButton(withTitle: "Quit"); a.addButton(withTitle: "Cancel")
        if let typedInto { a.addButton(withTitle: "Send ⌘Q to \(typedInto.target?.name ?? typedInto.displayName)") }
        a.showsSuppressionButton = true
        a.suppressionButton?.title = "Don’t ask again"
        /// True to quit.
        let answer = { [weak self] (response: NSApplication.ModalResponse) -> Bool in
            switch response {
            case .alertFirstButtonReturn:
                if a.suppressionButton?.state == .on { ViewerSettings.current.confirmQuit = false }
                self?.quitting = true
                return true
            case .alertThirdButtonReturn:
                typedInto?.tap([0xE3, 0x14])        // GUI (Command) + Q
                return false
            default: return false
            }
        }
        guard let window = NSApp.keyWindow, workspaces.contains(where: { $0.window === window }) else {
            return answer(a.runModal()) ? .terminateNow : .terminateCancel
        }
        a.beginSheetModal(for: window) { NSApp.reply(toApplicationShouldTerminate: answer($0)) }
        return .terminateLater
    }

    /// Windows need a Dock icon and menu bar; the tray-only process has neither until asked.
    func bringForward() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps: true)
    }

    func dropToMenuBarIfIdle() {
        guard tray.isInstalled else { return }
        let open = workspaces.contains { $0.window.isVisible } || [setup.window, sharing.window, settings.window].contains { $0?.isVisible == true }
        if !open { NSApp.setActivationPolicy(.accessory) }
    }

    // MARK: windows

    /// Home, in the main window, in front.
    @objc func showHome() {
        bringForward()
        home.reload()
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
    /// This Mac's screens are asleep: no picture can be seen, whatever the windows say.
    private var screensAsleep = false

    /// Tell each open Mac whether its picture can be seen (see `VideoPause`), and whether it is
    /// the one being worked in (see `FrameRatePolicy`).
    @objc func updateVideoVisibility() {
        let anything = !screensAsleep && !NSApp.isHidden
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        for s in sessions {
            let seen = anything && s.workspace?.isOnShow(s) == true
            s.visibilityChanged(seen)
            s.frameRateChanged(inFront: seen && NSApp.isActive && s.window?.isKeyWindow == true, lowPower: lowPower)
        }
    }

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
                home.showNote("That is not a complete Matrix pairing link."); return
            }
            o = parsed; name = o.host
        case .link(let address):
            // Typed by hand, for a server Bonjour cannot see (across a VPN). Its key is learnt in the
            // handshake and pinned once the code shown on that Mac is accepted. Servers usually have TLS
            // for browsers, so that is tried first and plain WebSocket after it.
            guard let a = parseAddress(address) else { home.showNote("Enter a pairing link, or an address such as mac-mini.local, 192.168.1.20 or host:7341."); return }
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
                open(first, fallbacks: Array(tries.dropFirst()), name: saved.name ?? saved.host, choice: choice)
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
        open(o, fallbacks: next, name: name, choice: choice)
    }

    /// - Parameter choice: what was asked for, kept so that Try Again can ask for it again.
    func open(_ o: MatrixClient.Options, fallbacks: [MatrixClient.Options], name: String, choice: HomeView.Choice? = nil) {
        if let key = o.pinnedServerKey, let existing = sessions.first(where: { $0.serverKey == key }) {
            if existing.isIn || existing.workspace != nil { show(existing) }
            else { pickerSession = existing; home.showProgress("Connecting to \(existing.displayName)…") }
            return
        }
        let s = ViewerSession(app: self, options: o, fallbacks: fallbacks, name: name)
        s.choice = choice
        sessions.append(s)
        pickerSession = s
        home.showProgress("Connecting to \(name)…")
        if let key = o.pinnedServerKey?.hex { home.setAttempt(key, .connecting) }
        s.connect()
    }

    /// A Mac reached by address turned out to be one already open: keep the open one.
    func alreadyOpen(key: Data, except s: ViewerSession) -> Bool {
        guard let other = sessions.first(where: { $0 !== s && $0.serverKey == key }) else { return false }
        let wasPicker = pickerSession === s
        remove(s); s.end()
        if other.workspace != nil { show(other); home.clearBanner() }
        if wasPicker { pickerSession = other.isIn ? nil : other }
        return true
    }

    private func remove(_ s: ViewerSession) {
        sessions.removeAll { $0 === s }
        s.workspace?.remove(s)
        if pickerSession === s { pickerSession = nil; home.clearBanner() }
        if let key = s.serverKey?.hex, home.attempts[key] == .connecting { home.setAttempt(key, nil) }
        sessionsChanged()
    }

    /// Disconnect from a Mac for good (its tab closed, Disconnect chosen, or its window closed).
    func close(_ s: ViewerSession) {
        s.end()
        remove(s)
        rebuildTargetMenu()
    }

    /// Cancel, on Home: give up the connection being made there. A Mac that is already open and
    /// only wants its code again keeps its place (the code can still be typed from its picture).
    func cancelPending() {
        guard let s = pickerSession else { home.clearBanner(); return }
        if s.workspace == nil { close(s) } else { pickerSession = nil; home.clearBanner() }
    }

    /// How far a connection being made has got, for Home if that is where it is being watched.
    func connecting(_ s: ViewerSession, _ text: String) { if pickerSession === s { home.showProgress(text) } }

    /// The code was sent: the two Macs are now proving to each other that they hold the same one.
    func pairing(_ s: ViewerSession) { if pickerSession === s { home.showPairing() } }

    /// A Mac is showing a pairing code. One being connected to from Home asks for it there; one
    /// already open only gets the question ready on Home, and says over its own picture that it
    /// is waiting (see `enterCode`), so the person is not pulled away from what they are looking at.
    func askForCode(_ s: ViewerSession, server: String) {
        pickerSession = s
        home.askForCode(server: server)
        if s.workspace == nil { showHome(); home.focusCode() }
    }

    /// Enter Code…, over the picture of an open Mac that wants its code again.
    func enterCode(for s: ViewerSession) {
        pickerSession = s
        home.askForCode(server: s.displayName)
        showHome()
        home.focusCode()
    }

    func pairingEnded(_ s: ViewerSession) { if pickerSession === s { home.hideCode() } }

    /// In: the first time, it gets its place (the main window's sidebar, or a window of its own) and
    /// comes to the front. After a reconnect it stays where it is.
    func sessionAdmitted(_ s: ViewerSession) {
        if pickerSession === s {
            pickerSession = nil
            home.clearBanner()
        }
        if let key = s.serverKey?.hex { home.setAttempt(key, nil) }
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

    /// A Mac that never got in was refused, or not reached. The reason goes on Home, where the
    /// attempt was started, and beside that Mac in its list; the other Macs stay open. Home is
    /// only brought to the front when no Mac is being looked at: someone working on another Mac
    /// is told over its picture instead, and can go and look when it suits them.
    func sessionFailed(_ s: ViewerSession, _ f: ConnectionFailure) {
        let key = s.serverKey?.hex, name = s.displayName
        let retry = s.choice.map { choice in { [weak self] in self?.choose(choice); return } }
        remove(s); s.end()
        if opt("link") != nil && sessions.isEmpty && !main.window.isVisible {
            let a = NSAlert(); a.messageText = f.title; a.informativeText = f.text; a.runModal(); NSApp.terminate(nil); return
        }
        if let key { home.setAttempt(key, .failed(f.title)) }
        home.showError(f, retry: retry)
        if let front = keySession ?? main.selectedSession {
            front.flash(HUDMessage(symbol: f.symbol, tint: f.tint, text: "Could not connect to \(name)", detail: "\(f.title). Home has the details."))
        } else if case .favorite? = main.selected, main.window.isVisible {
            // Chosen from the sidebar: its page there says what went wrong.
        } else {
            showHome()
        }
    }

    /// A Mac that was open has failed for good. It keeps its place, with the reason over its
    /// picture; if another Mac is the one being looked at, that one's picture mentions it.
    func sessionFailedInPlace(_ s: ViewerSession, _ f: ConnectionFailure) {
        if pickerSession === s { pickerSession = nil; home.clearBanner() }
        sessionsChanged()
        if keySession === s { rebuildTargetMenu() }
        if let front = keySession ?? main.selectedSession, front !== s {
            front.flash(HUDMessage(symbol: f.symbol, tint: f.tint, text: "\(s.displayName) disconnected", detail: f.title))
        }
    }

    /// Home marks the Macs that are open; the menu bar icon reads the sessions when its menu opens.
    func sessionsChanged() {
        home.connected = Set(sessions.filter(\.isIn).compactMap(\.serverKey))
        workspaces.forEach { $0.savedChanged() }
        if !quitting && opt("exit-after") == nil { saveOpenServers(sessions.filter(\.isIn).compactMap { $0.serverKey?.hex }) }
    }

    @objc func showSetup() { setup.show() }
    @objc func showSharing() { SharingService.installed ? sharing.show() : sharing.show(.overview) }
    @objc func showSettings() { settings.show() }
    /// Connect to a Mac… (⌘K): Home, with the address field ready.
    @objc func showPicker() { sessionsChanged(); showHome(); home.focusAddress() }

    // MARK: system shortcuts

    /// Control > Send System Shortcuts to Target, and the same in Settings.
    @objc func toggleSystemShortcuts() {
        ViewerSettings.current.systemShortcuts.toggle()
        updateSystemShortcuts()
    }

    /// The shortcuts macOS keeps for itself (⌘Tab, ⌘Space, Mission Control and Spaces, the
    /// screenshot keys) go to the target while it has the keyboard, and are this Mac's again the
    /// moment it does not: after the ⌃⌥⌘ escape, on Home, in another window or another app, or
    /// once control is given up. Called whenever any of that may have changed.
    @objc func updateSystemShortcuts() {
        let s = keySession
        let grab = ViewerSettings.current.systemShortcuts && NSApp.isActive && s?.haveControl == true && s?.hasKeyboard == true
        SystemShortcuts.held = grab
        // The event tap is a second net under the same shortcuts, for any the window server still
        // keeps. It needs the Accessibility permission, which is used here when it has been given,
        // never asked for: the shortcuts work without it.
        if grab, eventTap == nil, AXIsProcessTrusted() { installEventTap() }
        if !ViewerSettings.current.systemShortcuts, let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap); eventTap = nil
        }
    }

    private func installEventTap() {
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<AppDelegate>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = me.eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            // Only while the shortcuts are the target's; otherwise the Mac behaves normally.
            guard SystemShortcuts.held, let s = me.keySession, s.haveControl, s.hasKeyboard, let ns = NSEvent(cgEvent: event) else {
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
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleSystemShortcuts) { item.state = ViewerSettings.current.systemShortcuts ? .on : .off }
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
        app.submenu!.addItem(withTitle: "Check for Updates…", action: #selector(UpdateController.checkForUpdates), keyEquivalent: "").target = MainActor.assumeIsolated { UpdateController.shared }
        app.submenu!.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        app.submenu!.addItem(.separator())
        app.submenu!.addItem(withTitle: "Connect to a Mac…", action: #selector(showPicker), keyEquivalent: "k")
        app.submenu!.addItem(withTitle: "Sharing…", action: #selector(showSharing), keyEquivalent: "i")
        app.submenu!.addItem(.separator())
        app.submenu!.addItem(withTitle: "Quit Matrix", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        // Edit, for the text fields on Home (a pairing code or link is usually pasted). While a
        // target has the keyboard these shortcuts never get this far: the picture sends them on.
        let edit = NSMenuItem(); main.addItem(edit)
        let em = NSMenu(title: "Edit"); edit.submenu = em
        em.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = em.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        em.addItem(.separator())
        em.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        em.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        em.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        em.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        // Control, Power, Target and the capture commands are also in the toolbar, built from the
        // same lists (`ViewerMenus`). The shortcuts given here act while the keyboard is on this Mac
        // (Home, or after the ⌃⌥⌘ escape): with it on a target they are the target's, bar ⇧⌘V.
        let control = NSMenuItem(); main.addItem(control)
        let m = NSMenu(title: "Control"); control.submenu = m
        // One command that says what it will do: Take Control, Take Control from Another Viewer, or Release Control.
        let take = m.addItem(withTitle: "Take Control", action: #selector(ViewerSession.toggleControl), keyEquivalent: "c")
        take.keyEquivalentModifierMask = [.command, .shift]
        m.addItem(withTitle: "Capture Pointer (Relative Mouse)", action: #selector(ViewerSession.togglePointerCapture), keyEquivalent: "")
        m.addItem(withTitle: "Send System Shortcuts to Target", action: #selector(toggleSystemShortcuts), keyEquivalent: "")
        m.addItem(.separator())
        let paste = m.addItem(withTitle: "Type Clipboard on Target", action: #selector(ViewerSession.pasteClipboard), keyEquivalent: "v")
        paste.keyEquivalentModifierMask = [.command, .shift]
        m.addItem(withTitle: "Stop Typing", action: #selector(ViewerSession.cancelPaste), keyEquivalent: "")
        m.addItem(withTitle: "Put Clipboard on Target's Clipboard (needs the daemon)", action: #selector(ViewerSession.sendClipboard), keyEquivalent: "")
        m.addItem(.separator())
        // Combinations macOS keeps for itself, or that would be dangerous to press locally, and the keys firmware asks for.
        let keys = m.addItem(withTitle: "Send Keys", action: nil, keyEquivalent: "")
        keys.submenu = NSMenu(title: "Send Keys")
        if let sub = keys.submenu { ViewerMenus.sendKeys(into: sub, target: nil) }
        m.addItem(.separator())
        let sound = m.addItem(withTitle: "Play Target Audio", action: #selector(ViewerSession.toggleAudio), keyEquivalent: "a")
        sound.keyEquivalentModifierMask = [.command, .shift]
        let record = m.addItem(withTitle: "Start Recording", action: #selector(ViewerSession.toggleRecording), keyEquivalent: "r")
        record.keyEquivalentModifierMask = [.command, .shift]
        m.addItem(.separator())
        m.addItem(withTitle: "Disconnect", action: #selector(ViewerSession.disconnect), keyEquivalent: "")
        let power = NSMenuItem(); main.addItem(power)
        let pm = NSMenu(title: "Power"); power.submenu = pm
        ViewerMenus.power(into: pm, target: nil)
        let targets = NSMenuItem(); main.addItem(targets)
        targetMenu = NSMenu(title: "Target"); targets.submenu = targetMenu
        targetMenu?.delegate = self             // filled in as it opens: the targets and displays of the Mac in front
        let view = NSMenuItem(); main.addItem(view)
        let vm = NSMenu(title: "View"); view.submenu = vm
        let sidebar = vm.addItem(withTitle: "Show Sidebar", action: #selector(NSSplitViewController.toggleSidebar(_:)), keyEquivalent: "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        vm.addItem(.separator())
        // How the picture of the Mac on show is scaled; remembered for each Mac.
        vm.addItem(withTitle: "Scale to Fit", action: #selector(ViewerSession.scaleToFit), keyEquivalent: "")
        vm.addItem(withTitle: "Actual Size", action: #selector(ViewerSession.scaleActualSize), keyEquivalent: "")
        vm.addItem(withTitle: "Resize Window to Fit", action: #selector(ViewerSession.resizeWindowToFit), keyEquivalent: "")
        vm.addItem(.separator())
        qualityMenu = NSMenu(title: "Picture Quality")
        vm.addItem(withTitle: "Picture Quality", action: nil, keyEquivalent: "").submenu = qualityMenu
        qualityMenu?.delegate = self            // filled in as it opens, for the Mac in front
        vm.addItem(.separator())
        ViewerMenus.capture(into: vm, target: nil, shortcuts: true)
        vm.addItem(.separator())
        let quality = vm.addItem(withTitle: "Connection Quality", action: #selector(Workspace.showQuality(_:)), keyEquivalent: "i")
        quality.keyEquivalentModifierMask = [.command, .option]
        vm.addItem(withTitle: "Customize Toolbar…", action: #selector(NSWindow.runToolbarCustomizationPalette(_:)), keyEquivalent: "")
        vm.addItem(.separator())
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
    private var qualityMenu: NSMenu?

    /// ⌘` and ⇧⌘`: the next (or previous) open Mac, across every window, in sidebar order.
    @objc func nextSession() { stepSession(1) }
    @objc func previousSession() { stepSession(-1) }
    private func stepSession(_ by: Int) {
        let open = workspaces.flatMap(\.orderedSessions)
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

    /// The Target menu lists the targets of the Mac in front and, where the one on show has
    /// several, its displays (⌥⌘1…⌥⌘9).
    func rebuildTargetMenu() {
        guard let menu = targetMenu else { return }
        menu.removeAllItems()
        guard let s = keySession, s.isIn else {
            menu.addItem(withTitle: "No Mac in Front", action: nil, keyEquivalent: "").isEnabled = false
            return
        }
        ViewerMenus.targets(into: menu, of: s)
        if s.displays.count > 1 {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Displays"))
            ViewerMenus.displays(into: menu, of: s, shortcuts: true)
        }
        menu.addItem(.separator())
        let keyboard = menu.addItem(withTitle: "Keyboard Layout", action: nil, keyEquivalent: "")
        keyboard.submenu = NSMenu(title: "Keyboard Layout")
        ViewerMenus.keyboard(into: keyboard.submenu!, of: s)
        let resolution = menu.addItem(withTitle: "Display Resolution", action: nil, keyEquivalent: "")
        resolution.submenu = NSMenu(title: "Display Resolution")
        ViewerMenus.displayResolution(into: resolution.submenu!, of: s)
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === targetMenu { rebuildTargetMenu() }
        if menu === qualityMenu {
            menu.removeAllItems()
            guard let s = keySession, s.isIn else { menu.addItem(withTitle: "No Mac in Front", action: nil, keyEquivalent: "").isEnabled = false; return }
            ViewerMenus.quality(into: menu, of: s)
        }
    }
}

// After an install at quit, the update helper runs the new version this way once (see
// `runUpdateSelfTestAndExit`). Here, once every global above has its value.
if args.contains(UpdateHelper.selfTestFlag) { MainActor.assumeIsolated { runUpdateSelfTestAndExit() } }
if Bundle.main.bundleIdentifier == MatrixID.app { MatrixID.adoptPreferences() }
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()

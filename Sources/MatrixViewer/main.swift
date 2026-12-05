import AppKit
import AVFoundation
import MatrixProtocol
import MatrixCrypto
import MatrixTransport
import MatrixMedia
import MatrixHID
import MatrixClient

// Matrix Viewer: native macOS client.
//   MatrixViewer --link 'matrix://host:port?pk=..&token=..'    first run (pairs and remembers the server)
//   MatrixViewer                                               later runs
//   --audio                                                    start with the target's sound on
// Test hooks: --exit-after <seconds> prints statistics as JSON and quits; --audio-volume 0 plays silently.

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: "--" + name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

struct SavedServer: Codable {
    var host: String; var port: UInt16; var serverKey: String; var tls: Bool?
    /// Only set for a server reached through a relay.
    var path: String?; var verifyCertificate: Bool?
}
let stateDir = URL(fileURLWithPath: ((opt("state-dir") ?? "~/.matrix/viewer") as NSString).expandingTildeInPath)
let savedURL = stateDir.appendingPathComponent("server.json")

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
    var onReleaseCapture: (() -> Void)?
    var onFocusLost: (() -> Void)?
    var onClick: (() -> Void)?
    private var heldModifiers = Set<UInt16>()
    private var heldKeys = Set<UInt16>()            // ordinary keys currently down, as HID usages
    private var buttons: UInt8 = 0
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer!.backgroundColor = NSColor.black.cgColor
        display.videoGravity = .resizeAspect
        layer!.addSublayer(display)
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
    override func resetCursorRects() { if hidesCursor { addCursorRect(videoRect, cursor: VideoView.invisibleCursor) } }

    override var acceptsFirstResponder: Bool { true }
    override func resignFirstResponder() -> Bool { onFocusLost?(); return true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(t); tracking = t
    }

    // Keyboard: physical keys, never characters.
    override func keyDown(with e: NSEvent) {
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
        // Command+Shift+V and Command+Q stay with the viewer; everything else goes to the target.
        let chars = e.charactersIgnoringModifiers?.lowercased()
        if e.modifierFlags.contains(.command) && (chars == "q" || (chars == "v" && e.modifierFlags.contains(.shift))) { return false }
        keyDown(with: e); return true
    }
    override func flagsChanged(with e: NSEvent) {
        guard let usage = KeyMaps.macVirtualKey[e.keyCode] else { return }
        if e.keyCode == 0x39 { onKey?(usage, true); onKey?(usage, false); return }      // Caps Lock toggles: send a tap
        // Control+Option+Command together gives a captured pointer back, as nothing else can be clicked.
        if relativeMode && e.modifierFlags.isSuperset(of: [.control, .option, .command]) { onReleaseCapture?() }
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
    override func mouseMoved(with e: NSEvent) { pointer(e) }
    override func mouseDragged(with e: NSEvent) { pointer(e) }
    override func rightMouseDragged(with e: NSEvent) { pointer(e) }
    override func otherMouseDragged(with e: NSEvent) { pointer(e) }
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); onClick?(); button(e, true) }
    override func mouseUp(with e: NSEvent) { button(e, false) }
    override func rightMouseDown(with e: NSEvent) { button(e, true) }
    override func rightMouseUp(with e: NSEvent) { button(e, false) }
    override func otherMouseDown(with e: NSEvent) { button(e, true) }
    override func otherMouseUp(with e: NSEvent) { button(e, false) }
    override func scrollWheel(with e: NSEvent) {
        // Trackpads report points; wheels report lines. Both become 1/120ths of a detent.
        let scale: CGFloat = e.hasPreciseScrollingDeltas ? 12 : 120
        let dy = Int16(max(-3000, min(3000, e.scrollingDeltaY * scale))), dx = Int16(max(-3000, min(3000, -e.scrollingDeltaX * scale)))
        if dy != 0 || dx != 0 { onWheel?(dy, dx) }
    }
    /// Forget everything held. Called whenever the target is told to release all, so local
    /// bookkeeping cannot disagree with it (a modifier released in another app, for example).
    func resetInputState() { buttons = 0; heldModifiers.removeAll(); heldKeys.removeAll() }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    let view = VideoView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
    var client: MatrixClient?
    var builder: SampleBufferBuilder?
    var target: TargetInfo?
    var streamInfo: StreamInfo?
    var haveControl = false
    var serverName = ""
    var frames = 0, enqueueErrors = 0, framesThisSecond = 0, lastSeq: UInt32?, gaps = 0
    var latency = [Double](), allLatency = [Double]()      // per-second window, and the whole run for the exit report
    var clockOffset: Double = 0          // server clock minus local clock, microseconds
    var haveOffset = false
    // Network-queue state: the current stream and its statistics (`streamInfo`, `builder`, `lastSeq`,
    // `frames`, `latency`, `clockOffset`, …) are only touched from the client's queue.
    var videoTid: Int?
    var bestRoundTrip = Double.infinity
    /// The audio player as seen by the network queue (set and cleared through that queue).
    var audioForNetworkQueue: AudioPlayer?
    /// Stream number from the server's latest `audio` message (network queue).
    var audioStream: Int?
    /// Main-queue copy of "frames arrived in the last second", refreshed by `tick`.
    var receivingVideo = false
    var noSignal = false, noSignalText: String?
    /// An error after which reconnecting is pointless ("unauthorized", "version").
    var finalRefusal: String?
    /// Text waiting for the answer to its dry run, with the target it was meant for.
    var pendingPaste: (tid: Int, text: String)?
    var wantedAudio = args.contains("--audio")       // turn sound on once connected (and again after a reconnect)
    var ticks = 0

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMenu()
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Matrix"
        window.contentView = view
        window.delegate = self
        window.contentAspectRatio = NSSize(width: 16, height: 9)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.acceptsMouseMovedEvents = true
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
        wireInput()
        // Key-ups that AppKit withholds while Command is down (Cmd+C would otherwise leave C held on the target).
        NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] e in
            guard let self, e.modifierFlags.contains(.command), self.window.isKeyWindow, self.window.firstResponder === self.view else { return e }
            self.view.keyUp(with: e)
            return nil
        }
        connect()
        if let s = opt("exit-after").flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { self.reportAndExit() }
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in self.tick() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func windowDidResignKey(_ notification: Notification) { setPointerCapture(false); releaseEverything() }

    // MARK: pointer capture and system shortcuts

    var pointerCaptured = false
    func setPointerCapture(_ on: Bool) {
        if !on { wantsCapture = false }
        guard on != pointerCaptured else { return }
        pointerCaptured = on; view.relativeMode = on
        if on, let screen = window.screen ?? NSScreen.main {
            // Park the pointer in the middle of the picture first: it stays where it is once dissociated,
            // and movement is only reported while it is over the view.
            let r = view.videoRect
            let inWindow = view.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
            let onScreen = window.convertPoint(toScreen: inWindow)
            let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
            CGWarpMouseCursorPosition(CGPoint(x: onScreen.x, y: primaryHeight - onScreen.y))    // Quartz counts from the top
        }
        CGAssociateMouseAndMouseCursorPosition(on ? 0 : 1)
        if on { NSCursor.hide() } else { NSCursor.unhide() }
        captureItem?.state = on ? .on : .off
        updateTitle()
    }
    /// Capture was asked for before control was held; it engages when control is granted.
    var wantsCapture = false
    @objc func togglePointerCapture() {
        if pointerCaptured { setPointerCapture(false); return }
        if haveControl { setPointerCapture(true) } else { wantsCapture = true; takeControl() }
    }

    var captureItem: NSMenuItem?, shortcutsItem: NSMenuItem?, audioItem: NSMenuItem?
    var audio: AudioPlayer?

    /// Sound is off until asked for: a machine room's audio starting by itself would be a surprise.
    @objc func toggleAudio() { setAudio(audio == nil) }
    /// - Parameter byUser: the person asked for this, so it is what a reconnect should restore.
    func setAudio(_ on: Bool, byUser: Bool = true) {
        guard let t = target else { return }
        if byUser { wantedAudio = on }
        if on {
            guard audio == nil else { return }
            guard t.audio else {
                let a = NSAlert(); a.messageText = "This target has no audio"; a.informativeText = "Add an \"audio\" entry for it in the server's configuration."
                a.beginSheetModal(for: window)
                wantedAudio = false
                return
            }
            let player = AudioPlayer()
            if let v = opt("audio-volume").flatMap(Float.init) { player.volume = v }
            do { try player.start() } catch { print("cannot start audio output: \(error)"); return }
            audio = player
            client?.queue.async { self.audioForNetworkQueue = player; self.audioStream = nil }
            client?.send(.audioSubscribe(TargetRef(tid: t.tid)))
        } else {
            guard let old = audio else { return }
            client?.send(.audioUnsubscribe(TargetRef(tid: t.tid)))        // for the target it was subscribed on: call before switching
            audio = nil
            client?.queue.async { self.audioForNetworkQueue = nil; self.audioStream = nil; old.stop() }
        }
        audioItem?.state = audio != nil ? .on : .off
    }
    var eventTap: CFMachPort?

    /// Route shortcuts macOS normally keeps (Command+Tab, Command+Space, Mission Control keys) to the
    /// target while this window is active. Needs the Accessibility permission, which macOS asks for.
    @objc func toggleSystemShortcuts() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap); eventTap = nil
            shortcutsItem?.state = .off
            return
        }
        let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        guard trusted else {
            let a = NSAlert()
            a.messageText = "Accessibility permission is needed"
            a.informativeText = "To send Command+Tab and similar shortcuts to the target, allow Matrix Viewer under System Settings > Privacy & Security > Accessibility, then choose this menu item again."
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
            // Only while this window is in front and controlling; otherwise the Mac behaves normally.
            guard me.haveControl, me.window.isKeyWindow, me.window.firstResponder === me.view, let ns = NSEvent(cgEvent: event) else {
                return Unmanaged.passUnretained(event)
            }
            // Keep the viewer's own two shortcuts local.
            if ns.type == .keyDown || ns.type == .keyUp, ns.modifierFlags.contains(.command) {
                let c = ns.charactersIgnoringModifiers?.lowercased()
                if c == "q" || (c == "v" && ns.modifierFlags.contains(.shift)) { return Unmanaged.passUnretained(event) }
            }
            switch ns.type {
            case .keyDown: me.view.keyDown(with: ns)
            case .keyUp: me.view.keyUp(with: ns)
            case .flagsChanged: me.view.flagsChanged(with: ns)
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
        shortcutsItem?.state = .on
    }

    // MARK: connection

    func connect() {
        let identity: NoiseKeyPair
        do { identity = try ClientIdentity.load(path: stateDir.appendingPathComponent("identity.key").path) }
        catch { fatal("Cannot create the viewer's identity key.", "\(error)") }
        let name = Host.current().localizedName ?? "Mac"
        var options: MatrixClient.Options
        if let link = opt("link") {
            guard let o = MatrixClient.Options(link: link, name: name, kind: "native", identity: identity) else {
                fatal("The pairing link is not valid.", "Use the complete link printed by matrix-server.")
            }
            options = o
        } else if let data = try? Data(contentsOf: savedURL), let s = try? JSONDecoder().decode(SavedServer.self, from: data), let key = Data(hex: s.serverKey) {
            options = .init(host: s.host, port: s.port, name: name, kind: "native", identity: identity, pinnedServerKey: key, tls: s.tls ?? false,
                            path: s.path ?? "/", verifyCertificate: s.verifyCertificate ?? false)
        } else {
            fatal("No server configured.", "Start the viewer once with --link '<pairing link printed by matrix-server>'.")
        }
        let saved = SavedServer(host: options.host, port: options.port, serverKey: options.pinnedServerKey?.hex ?? "", tls: options.tls,
                                path: options.path, verifyCertificate: options.verifyCertificate)
        // Video and audio are handled on the client's own queue: going through the main run loop
        // costs tens of milliseconds per frame. Only interface state lives on the main queue.
        let c = MatrixClient(options: options)
        c.onWelcome = { [weak self] w in
            // Paired: remember the server so the next launch needs no link.
            if let data = try? JSONEncoder().encode(saved) { try? data.write(to: savedURL, options: .atomic) }
            DispatchQueue.main.async { self?.welcomed(w) }
        }
        c.onControl = { [weak self] m in self?.control(m) }
        c.onVideo = { [weak self] f in self?.video(f) }
        c.onAudio = { [weak self] p in
            // Only the stream the server announced: packets of a stream being torn down may still be in flight.
            guard let self, let stream = self.audioStream, Int(p.stream) == stream else { return }
            self.audioForNetworkQueue?.play(p.payload)
        }
        c.onClose = { [weak self] reason in DispatchQueue.main.async { self?.disconnected(reason) } }
        client = c
        c.connect()
    }

    func fatal(_ title: String, _ detail: String) -> Never {
        print("error: \(title) \(detail)")
        if opt("exit-after") == nil {
            let a = NSAlert(); a.messageText = title; a.informativeText = detail; a.runModal()
        }
        exit(2)
    }

    func welcomed(_ w: Welcome) {
        serverName = w.server
        // After a reconnect, stay on the target that was being worked on.
        let wanted = target?.id ?? opt("target")
        guard let t = w.targets.first(where: { $0.id == wanted }) ?? w.targets.first(where: { opt("target") == nil || $0.id == opt("target") }) else { fatal("The server offers no target.", "Targets: \(w.targets.map(\.id))") }
        buildTargetMenu(w.targets)
        select(t)
        if wantedAudio && t.audio { setAudio(true, byUser: false) }
    }

    func select(_ t: TargetInfo) {
        if let old = target {
            // Leave the old target tidy: nothing held down on it, and free for others to control.
            if haveControl {
                client?.send(.releaseAll, tid: old.tid)
                client?.send(.controlRelease(TargetRef(tid: old.tid)))
            }
            client?.send(.unsubscribe(TargetRef(tid: old.tid)))
        }
        // Sound belongs to the target it was started for; `target` still names that one here.
        setAudio(false, byUser: false)
        setPointerCapture(false); view.resetInputState(); view.hidesCursor = false
        target = t; haveControl = false
        noSignal = t.video == nil; noSignalText = nil
        pendingPaste = nil
        client?.queue.async {
            self.streamInfo = nil; self.builder = nil                           // the old target's stream is gone
            // And its last picture with it: showing one machine while typing into another would be dangerous.
            self.view.display.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
        client?.send(.subscribe(Subscribe(tid: t.tid, codecs: [.hevc422, .hevc, .h264])))
        client?.send(.ping(Ping(id: 1, ts: Double(hostMicros()))))
        updateTitle()
    }

    func disconnected(_ reason: String) {
        setPointerCapture(false); haveControl = false; view.hidesCursor = false; view.resetInputState()
        // The player stops with the connection; `wantedAudio` keeps the person's choice for the reconnect.
        let old = audio; audio = nil; audioItem?.state = .off
        client?.queue.async { self.audioForNetworkQueue = nil; self.audioStream = nil; old?.stop() }
        window.title = "Matrix: disconnected (\(reason))"
        if opt("exit-after") != nil { return }
        // Some refusals are final: trying again every two seconds would only repeat them.
        let refusal = finalRefusal ?? (reason.contains("pinned") ? "pinned" : nil)
        if let refusal {
            let a = NSAlert(); a.alertStyle = .warning
            a.messageText = refusal == "version" ? "This viewer and the server speak different protocol versions"
                : refusal == "pinned" ? "The server's key is not the one in the pairing link"
                : "This viewer is not paired with the server"
            a.informativeText = refusal == "unauthorized"
                ? "The pairing link may have been used already or have expired. Get a new link from the server (kill -USR1 <its pid> prints one) and start the viewer with --link."
                : refusal == "pinned" ? "Something between this Mac and the server answered in its place, or the server's identity has changed. Pair again only if you know why."
                : "Update whichever of the two is older."
            a.runModal()
            NSApp.terminate(nil)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.connect() }      // keep trying
    }

    // MARK: messages (client queue)

    /// Runs on the network queue. Stream set-up and clock sync are handled right here, next to the
    /// video path they belong to; everything that touches the user interface goes to the main queue.
    func control(_ m: ControlMessage) {
        switch m {
        case .stream(let s):
            streamInfo = s
            builder = SampleBufferBuilder(codec: s.codec)
            lastSeq = nil
            videoTid = s.tid
            // Flushed here, in order with the frames: done later from the main queue it could throw away
            // the new stream's keyframe, which arrives right behind this message.
            view.display.sampleBufferRenderer.flush()
            DispatchQueue.main.async {
                self.view.videoSize = CGSize(width: s.width, height: s.height)
                self.window.contentAspectRatio = NSSize(width: s.width, height: s.height)
            }
        case .audio(let a):
            audioStream = a.stream
        case .pong(let p):
            // The estimate assumes the trip took equally long each way, which is only close to true
            // for a quick exchange. A reply stuck behind a large video frame would skew it by tens of
            // milliseconds, so only the quickest exchanges are believed.
            let now = Double(hostMicros()), rtt = now - p.ts
            if !haveOffset || rtt <= bestRoundTrip * 1.25 {
                if rtt < bestRoundTrip * 0.8 { allLatency.removeAll(keepingCapacity: true) }     // earlier figures used a worse estimate
                clockOffset = p.st - (p.ts + rtt / 2); haveOffset = true
                bestRoundTrip = min(bestRoundTrip, rtt)
            }
            bestRoundTrip *= 1.02          // let the reference drift up slowly, in case the path has changed
        default:
            DispatchQueue.main.async { self.controlOnMain(m) }
        }
    }

    func controlOnMain(_ m: ControlMessage) {
        switch m {
        case .control(let c):
            guard c.tid == target?.tid else { return }
            haveControl = c.you; view.hidesCursor = c.you
            if c.you && wantsCapture { wantsCapture = false; setPointerCapture(true) }
            if !c.you { setPointerCapture(false); view.resetInputState() }   // someone else took over: give the pointer back
            updateTitle()
        case .target(let t):
            if let i = knownTargets.firstIndex(where: { $0.tid == t.tid }) { knownTargets[i] = t }
            if t.tid == target?.tid {
                target = t
                noSignal = t.video == nil
                if noSignal { window.subtitle = "No signal" }
            }
        case .pasteResult(let r):
            pasteResult(r)
        case .clipboard(let c):
            guard haveControl, c.tid == target?.tid else { return }      // never overwrite the Mac's clipboard from a target we are only watching
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(c.text, forType: .string)
        case .error(let e):
            print("server error: \(e.code): \(e.message)")
            switch e.code {
            case "unauthorized", "version":
                finalRefusal = e.code                     // the server hangs up next; `disconnected` explains
            case "no_audio":
                setAudio(false)                         // it will not start: do not leave the menu saying it is on
                window.subtitle = e.message
            case "no_signal":
                // No picture yet (no signal, or the server is still waiting for camera access): keep asking,
                // for as long as this is still the target on show and it has produced nothing.
                guard let asked = target else { break }
                noSignal = true; noSignalText = e.message
                window.subtitle = e.message
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, let t = self.target, t.tid == asked.tid, self.noSignal else { return }
                    self.client?.send(.subscribe(Subscribe(tid: t.tid, codecs: [.hevc422, .hevc, .h264])))
                }
            default:
                // Everything else is the answer to something the person just did, so say it where they will see it.
                pendingPaste = nil
                let a = NSAlert(); a.messageText = "The server could not do that"; a.informativeText = e.message
                a.beginSheetModal(for: window)          // a sheet, not a modal loop: the picture keeps running behind it
            }
        default: break
        }
    }

    func video(_ f: VideoFrame) {
        guard let builder, let info = streamInfo, f.stream == UInt16(info.stream) else { return }
        if let l = lastSeq, f.seq != l &+ 1 { gaps += 1 }
        lastSeq = f.seq
        let renderer = view.display.sampleBufferRenderer
        if renderer.status == .failed {
            // The decoder gave up (for example after a corrupt frame): start again from a keyframe.
            enqueueErrors += 1
            renderer.flush()
            if let tid = videoTid { client?.send(.keyframe(TargetRef(tid: tid))) }
            if !f.isKeyframe { return }
        }
        do {
            let (sample, _) = try builder.makeSampleBuffer(annexB: f.payload, ptsMicros: f.ptsMicros)
            // Show every frame the moment it is decoded; there is no playback clock.
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            renderer.enqueue(sample)
            frames += 1; framesThisSecond += 1
            if haveOffset {
                let ms = (Double(hostMicros()) + clockOffset - Double(f.ptsMicros)) / 1000
                latency.append(ms)
                if allLatency.count < 100_000 { allLatency.append(ms) }
            }
        } catch {
            enqueueErrors += 1
            if let tid = videoTid { client?.send(.keyframe(TargetRef(tid: tid))) }
        }
    }

    // MARK: input

    func wireInput() {
        view.onKey = { [weak self] usage, down in self?.send(down ? .keyDown(usage: usage) : .keyUp(usage: usage)) }
        view.onPointer = { [weak self] x, y in self?.send(.mouseAbs(x: x, y: y)) }
        view.onButtons = { [weak self] mask in self?.send(.mouseButtons(mask: mask)) }
        view.onWheel = { [weak self] dy, dx in self?.send(.wheel(dy: dy, dx: dx)) }
        view.onRelative = { [weak self] dx, dy in self?.send(.mouseRel(dx: dx, dy: dy)) }
        view.onReleaseCapture = { [weak self] in self?.setPointerCapture(false) }
        view.onFocusLost = { [weak self] in self?.releaseEverything() }
        view.onClick = { [weak self] in
            guard let self, let t = self.target, !self.haveControl else { return }
            self.client?.send(.controlRequest(ControlRequest(tid: t.tid, force: false)))
        }
    }

    func send(_ e: InputEvent) { if let t = target, haveControl { client?.send(e, tid: t.tid) } }
    func releaseEverything() { view.resetInputState(); send(.releaseAll) }

    func tap(_ usages: [UInt16]) {
        for u in usages { send(.keyDown(usage: u)) }
        for u in usages.reversed() { send(.keyUp(usage: u)) }
    }

    // MARK: menus and status

    func buildMenu() {
        let main = NSMenu()
        let app = NSMenuItem(); main.addItem(app)
        app.submenu = NSMenu()
        app.submenu!.addItem(withTitle: "Quit Matrix Viewer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let control = NSMenuItem(); main.addItem(control)
        let m = NSMenu(title: "Control"); control.submenu = m
        m.addItem(withTitle: "Take Control", action: #selector(takeControl), keyEquivalent: "")
        m.addItem(withTitle: "Release Control", action: #selector(releaseControl), keyEquivalent: "")
        captureItem = m.addItem(withTitle: "Capture Pointer (Relative Mouse)", action: #selector(togglePointerCapture), keyEquivalent: "")
        shortcutsItem = m.addItem(withTitle: "Send System Shortcuts to Target", action: #selector(toggleSystemShortcuts), keyEquivalent: "")
        m.addItem(withTitle: "Toggle Full Screen", action: #selector(toggleFullScreen), keyEquivalent: "")
        audioItem = m.addItem(withTitle: "Play Target Audio", action: #selector(toggleAudio), keyEquivalent: "")
        m.addItem(.separator())
        let paste = m.addItem(withTitle: "Type Clipboard on Target", action: #selector(pasteClipboard), keyEquivalent: "v")
        paste.keyEquivalentModifierMask = [.command, .shift]
        m.addItem(withTitle: "Stop Typing", action: #selector(cancelPaste), keyEquivalent: "")
        m.addItem(withTitle: "Put Clipboard on Target's Clipboard (needs the daemon)", action: #selector(sendClipboard), keyEquivalent: "")
        m.addItem(.separator())
        // Combinations macOS keeps for itself, or that would be dangerous to press locally.
        m.addItem(withTitle: "Send Ctrl+Alt+Delete", action: #selector(sendCtrlAltDel), keyEquivalent: "")
        m.addItem(withTitle: "Send Alt+Tab", action: #selector(sendAltTab), keyEquivalent: "")
        m.addItem(withTitle: "Send GUI (Windows/Command) Key", action: #selector(sendGui), keyEquivalent: "")
        m.addItem(withTitle: "Send GUI+Tab", action: #selector(sendGuiTab), keyEquivalent: "")
        m.addItem(withTitle: "Send GUI+Space", action: #selector(sendGuiSpace), keyEquivalent: "")
        m.addItem(withTitle: "Send Print Screen", action: #selector(sendPrintScreen), keyEquivalent: "")
        let power = NSMenuItem(); main.addItem(power)
        let pm = NSMenu(title: "Power"); power.submenu = pm
        pm.addItem(withTitle: "Press Power Button", action: #selector(powerPress), keyEquivalent: "")
        pm.addItem(withTitle: "Hold Power Button (Force Off)…", action: #selector(powerHold), keyEquivalent: "")
        pm.addItem(withTitle: "Press Reset Button…", action: #selector(powerReset), keyEquivalent: "")
        let targets = NSMenuItem(); main.addItem(targets); targets.submenu = NSMenu(title: "Target")
        NSApp.mainMenu = main
    }

    func buildTargetMenu(_ targets: [TargetInfo]) {
        guard let menu = NSApp.mainMenu?.items.last?.submenu else { return }
        menu.removeAllItems()
        for t in targets {
            let item = menu.addItem(withTitle: t.name, action: #selector(pickTarget(_:)), keyEquivalent: "")
            item.representedObject = t.tid; item.target = self
        }
        knownTargets = targets
    }
    var knownTargets = [TargetInfo]()

    @objc func pickTarget(_ sender: NSMenuItem) {
        // Sound was asked for on the target being left; the new one starts quiet.
        if let tid = sender.representedObject as? Int, let t = knownTargets.first(where: { $0.tid == tid }) { wantedAudio = false; select(t) }
    }
    @objc func toggleFullScreen() { window.toggleFullScreen(nil) }

    func power(_ action: String, confirm: String?) {
        guard let t = target else { return }
        guard t.power else {
            let a = NSAlert(); a.messageText = "This target's power buttons are not connected"
            a.informativeText = "Wire the HID bridge's power and reset lines to the target's front-panel header and set \"power\": true for it in the server's configuration."
            a.beginSheetModal(for: window); return
        }
        let go = { [weak self] in
            guard let self else { return }
            if !self.haveControl { self.client?.send(.controlRequest(ControlRequest(tid: t.tid, force: true))) }
            self.client?.send(.power(PowerAction(tid: t.tid, action: action)))
        }
        guard let confirm else { go(); return }
        let a = NSAlert(); a.alertStyle = .warning
        a.messageText = confirm; a.informativeText = "\(t.name) will lose whatever it has not saved."
        a.addButton(withTitle: "Cancel"); a.addButton(withTitle: action == "hold" ? "Force Off" : "Reset")
        a.beginSheetModal(for: window) { if $0 == .alertSecondButtonReturn { go() } }
    }
    @objc func powerPress() { power("press", confirm: nil) }
    @objc func powerHold() { power("hold", confirm: "Hold the power button until the machine switches off?") }
    @objc func powerReset() { power("reset", confirm: "Press the reset button?") }
    @objc func takeControl() { if let t = target { client?.send(.controlRequest(ControlRequest(tid: t.tid, force: true))) } }
    @objc func releaseControl() { if let t = target { releaseEverything(); client?.send(.controlRelease(TargetRef(tid: t.tid))) } }
    @objc func sendCtrlAltDel() { tap([0xE0, 0xE2, 0x4C]) }
    @objc func sendAltTab() { tap([0xE2, 0x2B]) }
    @objc func sendGui() { tap([0xE3]) }
    @objc func sendGuiTab() { tap([0xE3, 0x2B]) }
    @objc func sendGuiSpace() { tap([0xE3, 0x2C]) }
    @objc func sendPrintScreen() { tap([0x46]) }
    /// Exact transfer, any characters, but only where matrix-clipd runs on the target.
    @objc func sendClipboard() {
        guard let t = target, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        if !haveControl { client?.send(.controlRequest(ControlRequest(tid: t.tid, force: true))) }
        client?.send(.clipboardSet(ClipboardText(tid: t.tid, text: text)))
    }
    @objc func cancelPaste() { if let t = target { client?.send(.pasteCancel(TargetRef(tid: t.tid))) } }

    /// Check first what the target's layout cannot type, and only then type.
    @objc func pasteClipboard() {
        guard let t = target, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        guard pendingPaste == nil else { return }               // one at a time: the answer must match its question
        pendingPaste = (t.tid, text)
        client?.send(.paste(Paste(tid: t.tid, text: text, dryRun: true)))
    }

    func pasteResult(_ r: PasteResult) {
        guard r.dryRun, let pending = pendingPaste, pending.tid == r.tid else { return }
        pendingPaste = nil
        guard let t = target, t.tid == r.tid else { return }    // the target changed meanwhile: do not type it elsewhere
        let text = pending.text
        let go = { [weak self] in
            guard let self, self.target?.tid == t.tid else { return }
            if !self.haveControl { self.client?.send(.controlRequest(ControlRequest(tid: t.tid, force: true))) }
            self.client?.send(.paste(Paste(tid: t.tid, text: text, dryRun: false)))
        }
        guard !r.unmappable.isEmpty else { go(); return }
        let a = NSAlert()
        a.messageText = "\(r.unmappable.count) character\(r.unmappable.count == 1 ? "" : "s") cannot be typed with the target's \(t.layout.uppercased()) layout"
        a.informativeText = "These will be skipped: \(r.unmappable.joined(separator: " "))"
        a.addButton(withTitle: "Type the Rest"); a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { go() } }
    }

    func updateTitle() {
        guard let t = target else { return }
        window.title = "\(t.name) on \(serverName)" + (pointerCaptured ? " (pointer captured: press ⌃⌥⌘ to release)" : haveControl ? "" : " (view only: click to control)")
    }

    func tick() {
        client?.queue.async {
            let fps = self.framesThisSecond; self.framesThisSecond = 0
            let sorted = self.latency.sorted(); self.latency.removeAll(keepingCapacity: true)
            let p50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
            let info = self.streamInfo
            DispatchQueue.main.async {
                self.receivingVideo = fps > 0
                if fps > 0 { self.noSignal = false; self.noSignalText = nil }
                // "No signal" stays up for as long as it is true; a still screen (0 fps) is something else.
                if self.noSignal { self.window.subtitle = self.noSignalText ?? "No signal"; return }
                self.window.subtitle = info.map { "\($0.codec.rawValue) \($0.width)x\($0.height)  \(fps) fps  \(String(format: "%.1f", p50)) ms" } ?? ""
            }
            self.ticks += 1
            // Often at first, to find a clean exchange quickly; then now and then to keep the clock offset fresh.
            if self.ticks < 10 || self.ticks % 5 == 0 { self.client?.send(.ping(Ping(id: 1, ts: Double(hostMicros())))) }
        }
    }

    func reportAndExit() {
        client?.queue.async {
            let status = self.view.display.sampleBufferRenderer.status
            let err = self.view.display.sampleBufferRenderer.error.map { "\($0)" } ?? ""
            let sorted = self.allLatency.sorted()
            if let a = self.audioForNetworkQueue?.stats { print("audio: \(a.packets) packets received, \(a.played) buffers played, \(a.dropped) dropped") }
            print("{\"frames\":\(self.frames),\"gaps\":\(self.gaps),\"enqueueErrors\":\(self.enqueueErrors),\"rendererStatus\":\(status.rawValue),\"rendererError\":\"\(err)\",\"codec\":\"\(self.streamInfo?.codec.rawValue ?? "")\",\"latencyP50Ms\":\(sorted.isEmpty ? -1 : sorted[sorted.count / 2])}")
            exit(self.frames > 0 && status != .failed ? 0 : 1)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()

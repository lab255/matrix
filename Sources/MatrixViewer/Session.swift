import AppKit
import AVFoundation
import CoreMedia
import MatrixClient
import MatrixProtocol
import MatrixCrypto
import MatrixMedia
import MatrixTransport
import MatrixHID

/// One connection to one Matrix server: the picture, control of its targets, sound, typing and
/// power buttons. The viewer keeps as many as the person opens, one per server, each shown in a
/// `Workspace` window (all in one, listed in its sidebar, or a window each), and each can hold
/// control of its server at the same time; the keyboard goes to the one on show in the key window.
///
/// Menu commands reach the session on show through its window (see `WorkspaceWindow`), so the
/// menu bar always acts on the machine being looked at.
final class ViewerSession: NSObject, NSMenuItemValidation {
    unowned let app: AppDelegate
    /// The window it is shown in; nil until the server has let it in.
    weak var workspace: Workspace?
    var window: NSWindow? { view.window }
    /// What the window's title and subtitle say while this Mac is on show.
    private(set) var title = "" { didSet { if title != oldValue { workspace?.sessionChanged(self) } } }
    private(set) var subtitle = "" { didSet { if subtitle != oldValue { workspace?.sessionChanged(self) } } }
    let view = VideoView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
    var client: MatrixClient?
    var builder: SampleBufferBuilder?
    var target: TargetInfo?
    var streamInfo: StreamInfo?
    var haveControl = false { didSet { if haveControl != oldValue { controlEpoch += 1; keyboardMoved() } } }
    /// Counts every change of control, so that an offer made while in control can tell it has lapsed.
    private var controlEpoch = 0
    /// Where macOS's own shortcuts go follows the keyboard and control (see `SystemShortcuts`).
    private func keyboardMoved() { (NSApp.delegate as? AppDelegate)?.updateSystemShortcuts() }
    /// The server's name once it has let this viewer in; empty before and while reconnecting.
    var serverName = ""
    /// The name to show before the server has said its own.
    var displayName: String
    var framesAtSelect = 0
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
    var noSignal = false, noSignalText: String?
    /// The server refused the last subscription for want of a picture, so none is in place: the
    /// next word that the display has one (a wake brought it back) asks again at once.
    var subscribeRefused = false
    /// An error after which reconnecting is pointless ("unauthorized", "version").
    var finalRefusal: String?
    /// The message that came with the last refusal.
    var refusalMessage: String?
    /// Text waiting for the answer to its dry run, with the target it was meant for.
    var pendingPaste: (tid: Int, text: String)?
    var wantedAudio = args.contains("--audio")       // turn sound on once connected (and again after a reconnect)
    var audio: AudioPlayer?
    /// The server being connected to.
    var options: MatrixClient.Options
    /// Other ways to reach it (its other addresses; without TLS for a typed address), tried in turn
    /// while none has got as far as the encrypted handshake.
    var fallbacks: [MatrixClient.Options]
    /// The current connection got as far as the encrypted handshake.
    var handshook = false
    /// Bumped whenever the connection is replaced or ended, so the old one's callbacks are ignored.
    var generation = 0
    /// Ended for good: closed by the person, or refused.
    private(set) var ended = false
    var knownTargets = [TargetInfo]()
    var ticks = 0
    /// What Home was asked for that started this connection, so Try Again can ask for it again.
    var choice: HomeView.Choice?
    /// It was open and has failed for good: the reason stays over its picture until it is closed or tried again.
    private(set) var failure: ConnectionFailure?
    /// The Mac wants a pairing code again (it has unpaired this one) while its picture is on show.
    private(set) var awaitingCode = false
    /// Reconnecting: which attempt this is (1 for the first after the drop), and when it is due.
    private(set) var reconnectAttempt = 0
    private var retryAt: Date?
    private var retryWork: DispatchWorkItem?
    /// The current target has shown a picture since it was selected.
    private var pictureSeen = false
    /// A paste being typed on the target right now: where, and how many characters.
    private var typing: (tid: Int, count: Int)?
    /// What the bottom of the picture last said about who has the keyboard and pointer.
    private var announcedState: InputState?
    /// The display of each target last chosen here, by the target's id, for as long as this Mac stays open.
    private var chosenDisplay = [String: String]()
    /// Another viewer holds control of the target on show.
    private(set) var heldByOther = false
    /// The stream on show as last measured (once a second); empty while there is none.
    private(set) var stats = StreamStats() { didSet { if stats != oldValue { workspace?.sessionChanged(self) } } }
    // Network-queue state behind `stats`.
    var bytesThisSecond = 0, lastP50: Double?, lastP95: Double?, gapHistory = [Int]()
    /// A still being taken of the picture (network queue); nil nearly always.
    var grab: FrameGrab?
    /// Whether the picture was last said to be recorded, and which step of a power cycle was last read out.
    private var announcedRecording = false
    private var announcedPowerStep: String?
    /// A rectangle is being dragged over the picture, to copy the text in it.
    private var selection: SelectionOverlay?
    /// What the subtitle says about the stream on show (its size and speed, or that there is no signal).
    private var streamLine = ""

    /// The server's key: known from the start for a saved or found server, learnt in the handshake otherwise.
    var serverKey: Data? { options.pinnedServerKey }
    var isIn: Bool { !serverName.isEmpty }

    init(app: AppDelegate, options: MatrixClient.Options, fallbacks: [MatrixClient.Options], name: String) {
        self.app = app; self.options = options; self.fallbacks = fallbacks; self.displayName = name
        super.init()
        title = name
        view.setAccessibilityLabel("Screen of \(name)")
        wireInput()
    }

    // MARK: window

    /// Bring this Mac to the front: its window, and selected in it.
    func showWindow() { app.show(self) }

    /// Another Mac (or Home) is being put on show, or the window stopped being key: nothing may stay
    /// held down on this one, and a captured pointer is let go.
    func leaveFront() { setPointerCapture(false); releaseEverything() }

    /// The sidebar's second line for this Mac, and the colour of its dot.
    var sidebarStatus: String {
        let what = target.map { knownTargets.count > 1 ? "\($0.name) · " : "" } ?? ""
        if failure != nil { return "Disconnected" }
        if awaitingCode { return "Needs a pairing code" }
        if !isIn { return "Reconnecting…" }
        if noSignal { return what + "No signal" }
        return what + (haveControl ? "In control" : "Viewing") + (isRecording ? " · Recording" : "")
    }

    // MARK: displays

    var displays: [DisplayInfo] { target?.displays ?? [] }
    /// The display on show: the one chosen here if the target still has it, otherwise its first.
    /// Nil for a target that does not list its displays (an older server).
    var currentDisplay: DisplayInfo? {
        guard let t = target, let all = t.displays, !all.isEmpty else { return nil }
        return all.first { $0.id == chosenDisplay[t.id] } ?? all[0]
    }
    /// The signal of what is on show; nil when it has none.
    private var watchedVideo: VideoInfo? {
        if let d = currentDisplay { return d.video }
        return target?.video
    }
    /// What is on show is being recorded on the server, by whoever started it.
    var isRecording: Bool {
        if let d = currentDisplay { return d.recording == true }
        return target?.recording == true
    }
    /// What the person is looking at, in words: "Build server", or "Left monitor of Build server".
    private var watchedName: String {
        guard let t = target else { return displayName }
        if displays.count > 1, let d = currentDisplay { return "\(d.name) of \(t.name)" }
        return t.name
    }

    /// The window's subtitle while this Mac is in: "Recording" first while that is true, so that it
    /// is always said somewhere that does not cover the picture, then the stream's figures.
    private func showStreamLine(_ line: String) {
        streamLine = line
        subtitle = [isRecording ? "Recording" : "", line].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The person may do more than watch the target on show, as far as the server has said.
    var mayControl: Bool { target?.hid == true && target?.viewOnly != true }
    /// Another viewer has the target's keyboard and pointer, and would lose them to this one.
    var otherInControl: Bool { heldByOther && !haveControl }

    private func subscribe(_ t: TargetInfo) {
        // Out of sight: nothing is asked for until it can be seen again (`visibilityChanged`).
        guard !pause.paused else { return }
        // A display is only named once one was chosen: without, the server shows the first.
        let display = t.displays?.first { $0.id == chosenDisplay[t.id] }?.id
        // Quality and resolution first, so that the stream starts as it is wanted.
        if takesQuality, quality != .automatic || askedQuality.contains(t.tid) { sendQuality(t) }
        applyDisplayWish()
        client?.send(.subscribe(Subscribe(tid: t.tid, codecs: [.hevc422, .hevc, .h264], display: display)))
    }

    // MARK: pausing what cannot be seen

    /// Whether the stream is given up because the picture is out of sight (see `VideoPause`).
    private var pause = VideoPause()
    var videoPaused: Bool { pause.paused }
    /// Test hooks that count frames (`--exit-after`), or `--keep-streaming`, keep every picture running.
    static let pausesHiddenVideo = opt("exit-after") == nil && !args.contains("--keep-streaming")

    /// Whether the picture can be seen right now: called on every change the app hears of, and
    /// once a second besides. Gives up the stream a while after it went out of sight, and asks for
    /// it again as soon as it is back.
    func visibilityChanged(_ visible: Bool) {
        guard ViewerSession.pausesHiddenVideo, isIn, let t = target else { return }
        switch pause.update(visible: visible, now: Date()) {
        case .pause?:
            // The last picture stays up behind it; what the server keeps (control, sound) is untouched.
            client?.send(.unsubscribe(TargetRef(tid: t.tid)))
            client?.queue.async { self.dropGrab() }
        case .resume?:
            subscribe(t)
        case nil: break
        }
    }

    /// The server takes `view.rate` (said in its welcome), and the rate last asked of it for the
    /// target on show (`.some(nil)`: every frame; nil: nothing asked yet on this target).
    private var serverTakesRate = false
    private var askedRate: Double??

    /// Ask the server for as many frames a second as the picture is worth now (see `FrameRatePolicy`).
    func frameRateChanged(inFront: Bool, lowPower: Bool) {
        watching = (inFront, lowPower)
        guard serverTakesRate, isIn, let t = target else { return }
        // The test hooks that count frames get what was chosen, and nothing less.
        let seen = ViewerSession.pausesHiddenVideo ? watching : (inFront: true, lowPower: false)
        let wanted = FrameRatePolicy.wanted(inFront: seen.inFront, lowPower: seen.lowPower, atMost: quality.fps)
        guard askedRate != .some(wanted) else { return }
        askedRate = .some(wanted)
        client?.send(.viewRate(ViewRate(tid: t.tid, maxFps: wanted)))
    }

    private var watching = (inFront: true, lowPower: false)

    // MARK: picture quality

    /// How good a picture is asked of this Mac; kept with it.
    private(set) var quality = PictureQuality.automatic
    /// The targets this connection has asked a quality of.
    private var askedQuality = Set<Int>()
    var takesQuality: Bool { client?.welcome?.supports(ViewQuality.feature) == true }
    /// The size of the screen on show, whatever size its picture is sent at.
    var screenSize: (width: Int, height: Int)? { watchedVideo.map { ($0.width, $0.height) } }

    private func sendQuality(_ t: TargetInfo) {
        askedQuality.insert(t.tid)
        client?.send(.viewQuality(quality.request(tid: t.tid)))
    }

    /// - Parameter new: the quality already in use has the server try the best of it again at once.
    func setQuality(_ new: PictureQuality) {
        guard let t = target, isIn, takesQuality else { return }
        quality = new
        if let key = serverKey?.hex { saveQuality(key: key, new) }
        sendQuality(t)
        frameRateChanged(inFront: watching.inFront, lowPower: watching.lowPower)
        workspace?.sessionChanged(self)
    }
    @objc func pickQuality(_ sender: NSMenuItem) {
        if let q = sender.representedObject as? PictureQuality { setQuality(q) }
    }
    @objc func retryQuality() { setQuality(quality) }

    // MARK: the shared display's resolution

    /// What was chosen for each display ("target/display"), for as long as this Mac stays open. The
    /// server puts a display back when nobody watches it, so this is asked again with each subscription.
    private var displayWishes = [String: DisplayWish]()
    /// This Mac's displays follow the window; kept with it.
    private var matchesWindow = false
    private var matchWork: DispatchWorkItem?
    private var displayKey: String? { target.map { "\($0.id)/\(currentDisplay?.id ?? "")" } }
    var displayWish: DisplayWish? { displayKey.flatMap { displayWishes[$0] } ?? (matchesWindow ? .matchWindow : nil) }
    /// The resolutions the display on show can be set to; empty if it cannot be set from here.
    var displayModes: [DisplayMode] {
        guard isIn, target?.viewOnly != true, client?.welcome?.supports(DisplayModeRequest.feature) == true else { return [] }
        return currentDisplay?.modes ?? []
    }

    func setDisplayWish(_ wish: DisplayWish?) {
        guard let t = target, let key = displayKey, !displayModes.isEmpty else { return }
        displayWishes[key] = wish
        matchesWindow = wish == .matchWindow
        if let k = serverKey?.hex { saveMatchesWindow(key: k, matchesWindow) }
        if otherInControl {
            flash(HUDMessage(symbol: "display", tint: .systemOrange, text: "Someone else is in control", detail: "The resolution of \(watchedName) is theirs to choose."), for: 5)
        } else if wish == nil {
            client?.send(.displayMode(DisplayModeRequest(tid: t.tid, display: currentDisplay?.id, mode: nil)))
        } else {
            applyDisplayWish()
            flash(HUDMessage(symbol: "display", text: wish == .matchWindow ? "Its display follows this window" : "Changing the resolution of \(watchedName)",
                             detail: "It goes back to its own when you leave."), for: 4)
        }
        workspace?.sessionChanged(self)
    }
    @objc func pickDisplayWish(_ sender: NSMenuItem) { setDisplayWish(sender.representedObject as? DisplayWish) }

    private func applyDisplayWish() {
        // Someone else at work there must not have the screen change under them.
        guard let t = target, let wish = displayWish, !otherInControl, !pause.paused, let d = currentDisplay, !displayModes.isEmpty else { return }
        let mode: DisplayMode?
        switch wish {
        case .mode(let m): mode = m
        case .matchWindow: mode = view.window == nil ? nil : DisplayWish.nearest(to: view.bounds.size, in: displayModes)
        }
        guard let mode, mode != d.mode else { return }
        client?.send(.displayMode(DisplayModeRequest(tid: t.tid, display: d.id, mode: mode)))
    }

    /// The window has another size. A display takes a moment to change, so only once it has settled.
    private func viewResized() {
        matchWork?.cancel(); matchWork = nil
        guard displayWish == .matchWindow else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.view.inLiveResize { self.viewResized() } else { self.applyDisplayWish() }
        }
        matchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// Show another display of the target on show.
    func showDisplay(_ id: String) {
        guard let t = target, let d = t.displays?.first(where: { $0.id == id }), d.id != currentDisplay?.id else { return }
        chosenDisplay[t.id] = id
        pause.reset()
        noSignal = d.video == nil; noSignalText = nil; pictureSeen = false
        client?.queue.async {
            // Nothing of the old display stays up: a pointer position means something else on the new one.
            self.streamInfo = nil; self.builder = nil
            self.dropGrab()                                                     // a still of the display being left
            self.framesAtSelect = self.frames
            self.view.display.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
        subscribe(t)
        stats = StreamStats()
        updateTitle()
        refreshStatus()
        noteRecording(arriving: true)
        flash(HUDMessage(symbol: "display.2", text: "Showing \(d.name)"))
    }
    @objc func pickDisplay(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { showDisplay(id) }
    }

    // MARK: recording

    /// Start or stop the server's recording of what is on show. Everyone watching is told by the
    /// server (see `noteRecording`), this viewer included: nothing is assumed here.
    @objc func toggleRecording() {
        guard let t = target, t.canRecord == true else { return }
        client?.send(.record(RecordRequest(tid: t.tid, on: !isRecording, display: displays.count > 1 ? currentDisplay?.id : nil)))
    }

    /// Keep the mark over the picture in step with the server, and say when recording starts or
    /// stops. Whoever started it, everyone watching is to know.
    /// - Parameter arriving: the picture has just been switched to (a target or display that may
    ///   have been recorded for hours), rather than a recording starting under the person's eyes.
    private func noteRecording(arriving: Bool = false) {
        let on = isRecording
        view.hud.setBadge(on ? "Recording" : nil)
        if isIn { showStreamLine(streamLine) }
        if arriving { announcedRecording = false }
        guard on != announcedRecording else { return }
        announcedRecording = on
        if on {
            flash(HUDMessage(symbol: "record.circle.fill", tint: .systemRed, text: arriving ? "\(watchedName) is being recorded" : "Recording started",
                             detail: "The server keeps a recording of everything this screen shows.",
                             announcement: arriving ? "\(watchedName) is being recorded." : "Recording of \(watchedName) started."))
        } else {
            flash(HUDMessage(symbol: "stop.circle", text: "Recording stopped", announcement: "Recording of \(watchedName) stopped."))
        }
    }

    /// Read out each step of a power cycle (the pill along the bottom shows it), and say when it is over.
    private func notePowerStep() {
        let step = target?.powerStep
        guard step != announcedPowerStep else { return }
        let was = announcedPowerStep
        announcedPowerStep = step
        updateSticky()
        guard workspace?.selectedSession === self else { return }
        // Every step is read out from here (the pill itself stays silent, however often it is put back up).
        if let step, let t = target { HUD.announce((was == nil ? "Power cycling \(t.name). " : "") + PowerCycle.announcement(step: step, canStop: canStopCycle), in: view) }
        if step == nil { flash(HUDMessage(symbol: "power", text: "Power cycle ended")) }
    }
    /// The state as a small mark beside the name: each has its own shape as well as its own colour.
    var indicator: StatusIndicator {
        if failure != nil { return .failed }
        if !isIn { return .reconnecting }
        if noSignal { return .noSignal }
        return haveControl ? .inControl : .viewing
    }

    /// Leave the server for good (the window is closing, or the session is being replaced).
    func end() {
        guard !ended else { return }
        ended = true
        dropConnection()
    }

    private func dropConnection() {
        generation += 1
        retryWork?.cancel(); retryWork = nil; retryAt = nil
        typing = nil; pendingPaste = nil; awaitingCode = false
        if let t = target, haveControl { client?.send(.releaseAll, tid: t.tid) }
        let old = client, player = audio
        audio = nil
        old?.close(); client = nil
        old?.queue.async { self.audioForNetworkQueue = nil; self.audioStream = nil; player?.stop(); self.dropGrab() }
        target = nil; haveControl = false; heldByOther = false; serverName = ""
        stats = StreamStats(); view.hud.setBadge(nil); endSelection()
        setPointerCapture(false); view.resetInputState()
    }

    // MARK: connection

    func connect() {
        guard !ended else { return }
        let options = self.options
        let saved = SavedServer(host: options.host, port: options.port, serverKey: options.pinnedServerKey?.hex ?? "", tls: options.tls,
                                path: options.path, verifyCertificate: options.verifyCertificate)
        let unpinned = options.pinnedServerKey == nil
        // Video and audio are handled on the client's own queue: going through the main run loop
        // costs tens of milliseconds per frame. Only interface state lives on the main queue.
        let c = MatrixClient(options: options)
        let gen = generation
        c.onWelcome = { [weak self] w in
            // Paired: remember the server so the next launch needs no code.
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                // Proved (or trusted already): reconnecting to this key needs no code.
                self.options.trustsServerKey = true
                var s = saved
                s.serverKey = self.options.pinnedServerKey?.hex ?? s.serverKey
                s.name = w.server; s.lastUsed = Date()
                if !s.serverKey.isEmpty { rememberServer(s) }
                self.welcomed(w)
            }
        }
        c.onHandshake = { [weak self] key in
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                self.handshook = true
                guard unpinned else { return }
                // From now on this server, and only this one, is the one being paired with.
                self.options.pinnedServerKey = key
                // Reached by address, and it turns out to be a Mac already open in another window: use that one.
                if self.app.alreadyOpen(key: key, except: self) { return }
                self.app.connecting(self, "Reached \(saved.host)…")
            }
        }
        // A connection being left behind may still deliver a little; only the current one counts.
        c.onControl = { [weak self] m in if self?.generation == gen { self?.control(m) } }
        c.onVideo = { [weak self] f in if self?.generation == gen { self?.video(f) } }
        c.onAudio = { [weak self] p in
            // Only the stream the server announced: packets of a stream being torn down may still be in flight.
            guard let self, let stream = self.audioStream, Int(p.stream) == stream else { return }
            self.audioForNetworkQueue?.play(p.payload)
        }
        c.onClose = { [weak self] reason in DispatchQueue.main.async { if self?.generation == gen { self?.disconnected(reason) } } }
        client = c
        c.connect()
    }

    func welcomed(_ w: Welcome) {
        let reconnected = reconnectAttempt > 0
        serverName = w.server; displayName = w.server
        serverTakesRate = w.supports(ViewRate.feature); askedRate = nil
        failure = nil; awaitingCode = false; reconnectAttempt = 0; retryAt = nil; pictureSeen = false
        view.setAccessibilityLabel("Screen of \(w.server)")
        // How this Mac's picture was last scaled.
        if let key = serverKey?.hex, let saved = loadSavedServers().first(where: { $0.serverKey == key }) { view.scaling = saved.scaling ?? .fit; quality = saved.quality ?? .automatic; matchesWindow = saved.matchesWindow ?? false }
        askedQuality = []
        app.sessionAdmitted(self)
        refreshStatus()
        justReconnected = reconnected
        // After a reconnect, stay on the target that was being worked on.
        let wanted = target?.id ?? opt("target")
        guard let t = w.targets.first(where: { $0.id == wanted }) ?? w.targets.first(where: { opt("target") == nil || $0.id == opt("target") }) else {
            // Asked for by name on the command line: that is the caller's mistake, and it should hear of it.
            if opt("target") != nil { fatal("The server offers no target.", "Targets: \(w.targets.map(\.id))") }
            // Otherwise it is the server's doing, and one server must not be able to take the other windows down.
            fail(ConnectionFailure(title: "\(w.server.prefix(80)) has nothing to show", text: "It offers no screen or target to this Mac. Check what it shares in Matrix there, under Sharing."))
            return
        }
        knownTargets = w.targets
        if app.keySession === self { app.rebuildTargetMenu() }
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
        target = t; haveControl = false; heldByOther = t.controller != nil
        pause.reset()                                                          // a new subscription follows
        askedRate = nil                                                        // and this target has not been asked for a rate
        noSignal = watchedVideo == nil; noSignalText = nil
        pendingPaste = nil; typing = nil; pictureSeen = false; announcedState = nil
        stats = StreamStats(); announcedPowerStep = t.powerStep; streamLine = ""
        endSelection()
        updateSticky()
        client?.queue.async {
            self.streamInfo = nil; self.builder = nil                           // the old target's stream is gone
            self.dropGrab()                                                     // and a still being taken of it
            self.framesAtSelect = self.frames
            // And its last picture with it: showing one machine while typing into another would be dangerous.
            self.view.display.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
        subscribe(t)
        client?.send(.ping(Ping(id: 1, ts: Double(hostMicros()))))
        updateTitle()
        refreshStatus()
        noteRecording(arriving: true)
    }

    func disconnected(_ reason: String) {
        setPointerCapture(false); haveControl = false; view.hidesCursor = false; view.resetInputState()
        // The player stops with the connection; `wantedAudio` keeps the person's choice for the reconnect.
        let old = audio; audio = nil
        client?.queue.async { self.audioForNetworkQueue = nil; self.audioStream = nil; old?.stop(); self.dropGrab() }
        let wasIn = isIn
        serverName = ""
        heldByOther = false; stats = StreamStats(); view.hud.setBadge(nil); endSelection()
        app.pairingEnded(self)
        if !handshook && !wasIn, !fallbacks.isEmpty {
            var o = fallbacks.removeFirst()
            if o.pinnedServerKey == nil { o.pinnedServerKey = options.pinnedServerKey }
            dropConnection(); options = o
            app.connecting(self, "Trying \(o.host)…")
            connect(); return
        }
        fallbacks = []
        if opt("exit-after") != nil { return }
        let place = options.host, name = displayName
        typing = nil; pendingPaste = nil; awaitingCode = false
        view.hud.setSticky(nil)
        // Some refusals are final: trying again every few seconds would only repeat them.
        let refusal = finalRefusal ?? (reason.contains("pinned") ? "pinned" : nil)
        if let refusal {
            finalRefusal = nil
            let f: ConnectionFailure
            switch refusal {
            case "bad_code":
                f = .init(title: "That was not the code", text: "Try again to have \(name) show a new one.")
            case "unverified_server":
                f = .init(title: "This may not be \(name)", text: "The Mac that answered could not prove it is the one showing the code. Something on this network may be pretending to be \(name). Do not connect to it from this network.", security: true)
            case "code_mismatch":
                f = .init(title: "The code did not match", text: "If you typed the code exactly as \(name) showed it, another device may be intercepting the connection: do not pair on this network. If it was a slip of the fingers, try again for a new code.", security: true)
            case "busy":
                f = .init(title: "\(name) is busy pairing", text: "Someone else is pairing with it right now. Try again in a moment.")
            case "rate_limited":
                let why = refusalMessage?.replacingOccurrences(of: "too many failed pairing attempts; ", with: "too many failed attempts. ") ?? "too many failed attempts."
                f = .init(title: "\(name) is not taking pairing requests for now", text: why.capitalizingFirst)
            case "version":
                f = .init(title: "Different versions of Matrix", text: "This Mac and \(name) run different versions. Update the older one.")
            case "pinned":
                f = .init(title: "This is not the \(name) you paired with", text: "Something other than the expected Mac answered at \(place). If \(name) was reinstalled, forget it on Home and pair again. Otherwise do not connect to it from this network.", security: true)
            default:
                f = .init(title: "Not paired with \(name)", text: refusalMessage.map { "\($0.capitalizingFirst). Try again to pair with a code." } ?? "Try again to pair with a code.")
            }
            fail(f)
            return
        }
        workspace?.sessionChanged(self)
        if !wasIn && workspace == nil {
            // Never got in (unreachable, or dropped while pairing): say so in the list rather than retrying unseen.
            // A handshake that breaks off part-way is almost always the other end speaking another
            // protocol generation (one of the two Macs has not had the post-quantum update).
            if reason.contains("handshake failed") && (reason.contains("truncated") || reason.contains("decryptFailed") || reason.contains("badKey")) {
                fail(.init(title: "Different versions of Matrix", text: "\(name) runs a different version. Install the same version on both Macs, then pair again."))
            } else {
                fail(.init(title: "Cannot reach \(name)", text: "Check that Matrix is running there, or try its address. (\(place): \(reason.tidiedReason))"))
            }
            return
        }
        // It was working: keep trying, less and less often, and say so over the picture.
        reconnectAttempt += 1
        let delay = ReconnectBackoff.delay(attempt: reconnectAttempt)
        retryAt = Date().addingTimeInterval(delay)
        subtitle = "Reconnecting…"
        refreshStatus()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.ended, self.client != nil else { return }
            self.retryAt = nil; self.refreshStatus()
            self.connect()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Try Now, over the picture while reconnecting: do not wait out the rest of the delay.
    func retryNow() {
        guard !ended, !isIn, failure == nil else { return }
        retryWork?.cancel(); retryWork = nil; retryAt = nil
        // An attempt may be under way: leave it behind, so that its ending is not taken for this one's.
        generation += 1
        client?.close()
        refreshStatus()
        connect()
    }

    /// The connection is over and trying again by itself would not help. A Mac that was open
    /// keeps its place and says why over its picture; one that never got in is reported by the app.
    private func fail(_ f: ConnectionFailure) {
        guard workspace != nil else { app.sessionFailed(self, f); return }
        dropConnection()
        failure = f
        subtitle = "Disconnected"
        refreshStatus()
        workspace?.sessionChanged(self)
        app.sessionFailedInPlace(self, f)
    }

    /// Try Again, over the picture of a Mac that failed: connect afresh.
    func reconnectAfterFailure() {
        guard failure != nil, !ended else { return }
        failure = nil; handshook = false; reconnectAttempt = 0
        subtitle = "Connecting…"
        refreshStatus()
        workspace?.sessionChanged(self)
        connect()
    }

    /// The Mac asked for its pairing code. A Mac already open says so over its picture, and the
    /// code is typed on Home when the person chooses to go there; otherwise Home is where this started.
    func askedForCode(server: String) {
        if workspace != nil { awaitingCode = true; refreshStatus(); workspace?.sessionChanged(self) }
        app.askForCode(self, server: server)
    }

    /// The person typed the code the server showed. Each end proves to the other, a bit at a time,
    /// that it holds the same code over this very session, so a device in between cannot pair (`Passkey`).
    func submitCode(_ typed: String) {
        guard let client else { return }
        switch client.submitPairingCode(typed) {
        case .sent: awaitingCode = false; refreshStatus(); app.pairing(self)
        case .notACode: break                       // Home only sends six digits
        case .alreadyTried:
            // A Mac never shows the same code twice. Someone asking for it again may be trying to learn it.
            fail(.init(title: "That code was already used", text: "A Mac shows a new code each time. If \(displayName) is showing this one again, something on this network may be intercepting the connection: do not pair here. Otherwise try again and type the new code.", security: true))
        }
    }

    // MARK: messages (client queue)

    /// Runs on the network queue. Stream set-up and clock sync are handled right here, next to the
    /// video path they belong to; everything that touches the user interface goes to the main queue.
    func control(_ m: ControlMessage) {
        switch m {
        case .pairPrompt(let p):
            DispatchQueue.main.async { self.askedForCode(server: p.server) }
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
                self.view.screenSize = self.watchedVideo.map { CGSize(width: $0.width, height: $0.height) }
                // What the server shows is what counts: it may not have had the display asked for.
                if let t = self.target, t.tid == s.tid, let d = s.display, d != self.currentDisplay?.id, t.displays?.contains(where: { $0.id == d }) == true {
                    self.chosenDisplay[t.id] = d
                    self.noteRecording(arriving: true)
                    self.workspace?.sessionChanged(self)
                }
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
            // Control went to another viewer (the server names who holds it), rather than being given up here.
            takenByOther = !c.you && c.holder != nil
            heldByOther = takenByOther
            updateTitle()
            app.sessionsChanged()
            if c.you { noteKeyboard(); applyDisplayWish() }
        case .target(let t):
            if let i = knownTargets.firstIndex(where: { $0.tid == t.tid }) { knownTargets[i] = t }
            if t.tid == target?.tid {
                target = t
                noSignal = watchedVideo == nil
                view.screenSize = watchedVideo.map { CGSize(width: $0.width, height: $0.height) }
                if noSignal { showStreamLine("No signal") }
                // Its picture is back (a wake, say) while no subscription is in place: ask now rather
                // than at the next retry, which, with the signal back, would not be made at all.
                else if subscribeRefused { subscribeRefused = false; subscribe(t) }
                refreshStatus()
                noteRecording()
                notePowerStep()
                noteKeyboard()
                workspace?.sessionChanged(self)
            }
        case .pasteResult(let r):
            pasteResult(r)
        case .clipboard(let c):
            guard haveControl, c.tid == target?.tid else { return }      // never overwrite the Mac's clipboard from a target we are only watching
            // Offered, not written: the target is not trusted with this Mac's clipboard (software on
            // it could swap a command or an address the person copied here). Copy puts it there.
            let epoch = controlEpoch, tid = c.tid, text = c.text
            let preview = String(text.replacingOccurrences(of: "\n", with: " ⏎ ").prefix(80)) + (text.count > 80 ? "…" : "")
            flash(HUDMessage(symbol: "doc.on.clipboard", text: "\(target?.name ?? displayName) copied \(text.count) characters",
                             detail: preview, buttons: [.init(title: "Copy") { [weak self] in
                guard let self, self.haveControl, self.controlEpoch == epoch, self.target?.tid == tid else { return }
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
            }]), for: 10)
        case .error(let e):
            print("server error: \(e.code): \(e.message)")
            // "busy" before being let in means another viewer is pairing; afterwards it answers a
            // paste sent while one is still being typed, and is no reason to expect a hang-up.
            let refusals = ["unauthorized", "version", "bad_code", "code_mismatch", "unverified_server", "rate_limited"] + (isIn ? [] : ["busy"])
            switch e.code {
            case _ where refusals.contains(e.code):
                finalRefusal = e.code; refusalMessage = e.message   // the server hangs up next; `disconnected` explains
            case "no_audio":
                setAudio(false)                         // it will not start: do not leave the menu saying it is on
                flash(HUDMessage(symbol: "speaker.slash", text: "No sound from \(target?.name ?? displayName)", detail: e.message.capitalizingFirst))
            case "no_display":
                // The display asked for is gone (the server's configuration changed): back to the one on show.
                if let t = target { chosenDisplay[t.id] = nil }
                flash(HUDMessage(symbol: "display.trianglebadge.exclamationmark", text: "That display is not available", detail: e.message.capitalizingFirst))
                workspace?.sessionChanged(self)
            case "no_wake":
                flash(HUDMessage(symbol: "exclamationmark.triangle.fill", tint: .systemOrange, text: "\(target?.name ?? displayName) could not be woken", detail: e.message.capitalizingFirst))
            case "app_blocked", "app_approval":
                // The server's app rules (Sharing > App Rules there). Said over the picture, not in a
                // sheet: the next click, in another app, is fine.
                flash(HUDMessage(symbol: e.code == "app_blocked" ? "nosign" : "hand.raised", tint: .systemOrange,
                                 text: e.code == "app_blocked" ? "Not allowed here" : "Waiting for approval", detail: e.message.capitalizingFirst), for: 6)
            case "layout":
                flash(HUDMessage(symbol: "keyboard", tint: .systemOrange, text: "The keyboard layout was not used", detail: e.message.capitalizingFirst), for: 6)
                if PasteErrors.endsPaste(e.code) { pendingPaste = nil; if typing != nil { typing = nil; updateSticky() } }
            case "display_mode":
                // Not asked for again by itself: it would fail the same way with each reconnect.
                if let key = displayKey, case .mode? = displayWishes[key] { displayWishes[key] = nil }
                flash(HUDMessage(symbol: "display", tint: .systemOrange, text: "The resolution was not changed", detail: e.message.capitalizingFirst), for: 6)
            case "no_recording":
                flash(HUDMessage(symbol: "record.circle", text: "The recording was not changed", detail: e.message.capitalizingFirst), for: 6)
            case "recording_stopped":
                // The server gave it up (its disk is full, or will not be written). Said to everyone
                // watching, and left up long enough to read: a recording that ends unnoticed is worse than none.
                flash(HUDMessage(symbol: "exclamationmark.triangle.fill", tint: .systemOrange, text: "Recording stopped", detail: e.message.capitalizingFirst), for: 10)
            case "no_signal":
                // No picture yet (no signal, or the server is still waiting for camera access): keep asking,
                // for as long as this is still the target on show and it has produced nothing.
                guard let asked = target else { break }
                noSignal = true; noSignalText = e.message; subscribeRefused = true
                showStreamLine(e.message)
                refreshStatus()
                workspace?.sessionChanged(self)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, let t = self.target, t.tid == asked.tid, self.noSignal else { return }
                    self.subscribeRefused = false
                    self.subscribe(t)
                }
            default:
                // Everything else is the answer to something the person just did, so say it where they will see it.
                // Only an answer about a paste ends one: an error about something else (a power
                // button, say) arriving while text is being typed leaves it typing, and its Stop with it.
                if PasteErrors.endsPaste(e.code) {
                    pendingPaste = nil
                    if typing != nil { typing = nil; updateSticky() }  // the paste it was typing (or about to) is over
                }
                let a = NSAlert(); a.messageText = "\(displayName) could not do that"
                // The server's words say what to do; who has control instead is known here.
                a.informativeText = e.code == "no_control" && otherInControl
                    ? "Another viewer is in control of \(target?.name ?? displayName). Take control from them first (Control > \(controlTitle))."
                    : e.message.capitalizingFirst
                sheet(a)          // a sheet, not a modal loop: the picture keeps running behind it
            }
        default: break
        }
    }

    func video(_ f: VideoFrame) {
        guard let builder, let info = streamInfo, f.stream == UInt16(info.stream) else { return }
        if let l = lastSeq, f.seq != l &+ 1 { gaps += 1 }
        lastSeq = f.seq
        bytesThisSecond += f.payload.count
        grab?.offer(f)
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
        view.onKeyEvent = { [weak self] e in self?.send(e) }
        view.keyEvent = { [weak self] e in self?.sendsCharacters == true ? ThisKeyboard.event(for: e) : nil }
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged), name: ThisKeyboard.changed, object: nil)
        view.onResized = { [weak self] in self?.viewResized() }
        view.onPointer = { [weak self] x, y in self?.send(.mouseAbs(x: x, y: y)) }
        view.onButtons = { [weak self] mask in self?.send(.mouseButtons(mask: mask)) }
        view.onWheel = { [weak self] dy, dx in self?.send(.wheel(dy: dy, dx: dx)) }
        view.onRelative = { [weak self] dx, dy in self?.send(.mouseRel(dx: dx, dy: dy)) }
        view.onEscape = { [weak self] in self?.escape() }
        view.onCancelKey = { [weak self] in self?.stopTyping() ?? false }
        view.onFocusLost = { [weak self] in self?.setPointerCapture(false); self?.releaseEverything(); self?.updateTitle(); self?.keyboardMoved() }
        view.onFocusGained = { [weak self] in self?.updateTitle(); self?.keyboardMoved() }
        view.onClick = { [weak self] in
            guard let self, let t = self.target, !self.haveControl, t.viewOnly != true else { return }
            self.client?.send(.controlRequest(ControlRequest(tid: t.tid, force: false)))
        }
    }

    // MARK: keyboard layouts

    /// The server finds characters on the target's layout, and the person has not asked for positions.
    var sendsCharacters: Bool { client?.welcome?.supports(InputEvent.keyCharFeature) == true && ViewerSettings.current.keys == .characters }
    var canSetLayout: Bool { client?.welcome?.supports(LayoutChoice.feature) == true && target?.viewOnly != true }
    var layoutsOffered: [String] { client?.welcome?.layouts ?? [] }

    @objc func pickLayout(_ sender: NSMenuItem) {
        guard let t = target, canSetLayout else { return }
        client?.send(.layoutSet(LayoutChoice(tid: t.tid, layout: sender.representedObject as? String)))
    }
    @objc private func keyboardChanged() { noteKeyboard() }

    /// Say once how this keyboard and the target's go together, where they differ: when control is
    /// taken, and when either is switched to another layout.
    func noteKeyboard() {
        guard haveControl, let t = target, client?.welcome?.supports(InputEvent.keyCharFeature) == true else { return }
        let match = KeyboardMatch.state(host: ThisKeyboard.layout, target: t.layout, source: t.layoutSource, translates: sendsCharacters)
        let what = "\(t.id) \(t.layout) \(ThisKeyboard.layout?.name ?? "") \(match)"
        guard what != notedKeyboard else { return }
        notedKeyboard = what
        let here = ThisKeyboard.layout?.name ?? "another", there = LayoutName.title(t.layout)
        switch match {
        case .same: break
        case .translated:
            flash(HUDMessage(symbol: "keyboard", text: "Typing matches this Mac’s keyboard", detail: "\(here) here, \(there) on \(t.name). You can change this in Settings."), for: 5)
        case .positions:
            flash(HUDMessage(symbol: "keyboard", tint: .systemOrange, text: "The keyboards differ", detail: "\(here) here, \(there) on \(t.name): keys type what \(t.name)’s keyboard has there."), for: 6)
        case .unknown:
            flash(HUDMessage(symbol: "keyboard", tint: .systemOrange, text: "\(t.name)’s keyboard layout is not known", detail: "If letters come out wrong, choose it under Target > Keyboard Layout."), for: 8)
        }
    }

    /// ⌃⌥⌘ pressed and released on its own: the keyboard and pointer come back to this Mac. Nothing
    /// stays held on the target, a captured pointer is let go, and input stops until the picture is
    /// clicked again. Control of the target is kept (nobody else gets it by this).
    func escape() {
        setPointerCapture(false)
        releaseEverything()
        window?.makeFirstResponder(nil)
        updateTitle()
    }

    func send(_ e: InputEvent) { if let t = target, haveControl { client?.send(e, tid: t.tid) } }
    func releaseEverything() { view.resetInputState(); send(.releaseAll) }

    func tap(_ usages: [UInt16]) {
        for u in usages { send(.keyDown(usage: u)) }
        for u in usages.reversed() { send(.keyUp(usage: u)) }
    }

    /// The view has the keyboard: keys go to this session's target.
    var hasKeyboard: Bool { window?.isKeyWindow == true && view.hasFocus }

    // MARK: pointer capture

    private var notedKeyboard = ""
    var pointerCaptured = false
    func setPointerCapture(_ on: Bool) {
        if !on { wantsCapture = false }
        guard on != pointerCaptured else { return }
        pointerCaptured = on; view.relativeMode = on
        if on, let window, let screen = window.screen ?? NSScreen.main {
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
        updateTitle()
    }
    /// Capture was asked for before control was held; it engages when control is granted.
    var wantsCapture = false
    @objc func togglePointerCapture() {
        if pointerCaptured { setPointerCapture(false); return }
        if haveControl { setPointerCapture(true) } else { wantsCapture = true; takeControl() }
    }

    // MARK: audio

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
                sheet(a)
                wantedAudio = false
                return
            }
            let player = AudioPlayer()
            if let v = opt("audio-volume").flatMap(Float.init) { player.volume = v }
            do { try player.start() } catch {
                print("cannot start audio output: \(error)")
                if byUser { wantedAudio = false }
                flash(HUDMessage(symbol: "speaker.slash", text: "Cannot play sound on this Mac", detail: "Check the output device in System Settings > Sound."))
                return
            }
            audio = player
            client?.queue.async { self.audioForNetworkQueue = player; self.audioStream = nil }
            client?.send(.audioSubscribe(TargetRef(tid: t.tid)))
            workspace?.sessionChanged(self)
        } else {
            guard let old = audio else { return }
            client?.send(.audioUnsubscribe(TargetRef(tid: t.tid)))        // for the target it was subscribed on: call before switching
            audio = nil
            client?.queue.async { self.audioForNetworkQueue = nil; self.audioStream = nil; old.stop() }
            workspace?.sessionChanged(self)
        }
    }

    // MARK: menu commands (reached through the responder chain while this window is in front)

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(togglePointerCapture): item.state = pointerCaptured ? .on : .off
        case #selector(toggleAudio):
            item.state = audio != nil ? .on : .off
            return isIn && target?.audio == true
        case #selector(toggleControl):
            item.title = controlTitle
            return isIn && target?.hid != false && target?.viewOnly != true
        case #selector(pasteClipboard), #selector(sendClipboard): return isIn && target?.viewOnly != true
        case #selector(pickTarget(_:)): item.state = (item.representedObject as? Int) == target?.tid ? .on : .off
        case #selector(pickDisplay(_:)): item.state = (item.representedObject as? String) == currentDisplay?.id ? .on : .off
        case #selector(sendKeys(_:)): return isIn && haveControl
        case #selector(powerPress), #selector(powerHold), #selector(powerReset), #selector(powerCycle):
            return isIn && target?.power == true && target?.powerStep == nil && target?.viewOnly != true
        case #selector(powerWake): return isIn && target?.wake == true && target?.viewOnly != true
        case #selector(powerCancel): return canStopCycle
        case #selector(toggleRecording):
            item.title = isRecording ? "Stop Recording" : "Start Recording"
            return isIn && target?.canRecord == true
        case #selector(saveScreenshot), #selector(copyScreenshot), #selector(copyTextFromScreen): return canCapture
        case #selector(scaleToFit): item.state = view.scaling == .fit ? .on : .off
        case #selector(scaleActualSize): item.state = view.scaling == .actual ? .on : .off
        case #selector(resizeWindowToFit): return isIn && window?.styleMask.contains(.fullScreen) == false
        case #selector(cancelPaste): return typing != nil
        default: break
        }
        return isIn || item.action == #selector(disconnect)
    }

    // MARK: scaling

    @objc func scaleToFit() { setScaling(.fit) }
    @objc func scaleActualSize() { setScaling(.actual) }
    /// The choice is kept with the Mac, so its picture comes back the same way next time.
    func setScaling(_ mode: ScalingMode) {
        view.scaling = mode
        if let key = serverKey?.hex { saveScaling(key: key, mode) }
    }

    /// Make the window just large enough for the picture, with nothing around it: at actual size
    /// the picture's own size, otherwise the height that matches the window's width. The top left
    /// corner stays where it is, as far as the screen allows.
    @objc func resizeWindowToFit() {
        guard let window, let screen = window.screen ?? NSScreen.main, !window.styleMask.contains(.fullScreen) else { return }
        view.superview?.layoutSubtreeIfNeeded()
        let chrome = CGSize(width: window.frame.width - view.bounds.width, height: window.frame.height - view.bounds.height)
        let room = screen.visibleFrame
        let picture = view.geometry.snugViewSize(limit: CGSize(width: room.width - chrome.width, height: room.height - chrome.height))
        guard picture.width > 0, picture.height > 0 else { return }
        var frame = window.frame
        let size = CGSize(width: max(picture.width + chrome.width, window.minSize.width), height: max(picture.height + chrome.height, window.minSize.height))
        frame.origin.y += frame.height - size.height
        frame.size = size
        frame.origin.x = max(room.minX, min(frame.minX, room.maxX - frame.width))
        frame.origin.y = max(room.minY, min(frame.minY, room.maxY - frame.height))
        window.setFrame(frame, display: true, animate: !HUD.reduceMotion)
    }

    @objc func pickTarget(_ sender: NSMenuItem) {
        // Sound was asked for on the target being left; the new one starts quiet.
        if let tid = sender.representedObject as? Int, let t = knownTargets.first(where: { $0.tid == tid }) { wantedAudio = false; select(t) }
    }
    @objc func toggleFullScreen() { window?.toggleFullScreen(nil) }
    @objc func disconnect() { app.close(self) }

    /// An alert as a sheet on this Mac's window (the picture keeps running behind it), or on its own
    /// while there is no window yet.
    func sheet(_ a: NSAlert, then done: ((NSApplication.ModalResponse) -> Void)? = nil) {
        if let window { a.beginSheetModal(for: window) { done?($0) } } else { done?(a.runModal()) }
    }

    // MARK: power

    /// Press one of the target's buttons, or start or stop a power cycle. The buttons belong to
    /// whoever is in control, so control that nobody holds is taken with them, as the person
    /// asking has just said what they want. Control that another viewer holds is taken only if
    /// the person was asked, in the sheet that confirmed the action.
    /// - Parameter takingOver: the person was told another viewer is in control, and went ahead.
    private func sendPower(_ action: String, to t: TargetInfo, confirmed: Bool = false, takingOver: Bool = false) {
        guard target?.tid == t.tid else { return }              // the target was switched while the question was up
        if !haveControl { client?.send(.controlRequest(ControlRequest(tid: t.tid, force: takingOver))) }
        client?.send(.power(PowerAction(tid: t.tid, action: action, confirm: confirmed ? true : nil)))
    }

    /// Ask before anything that cuts the target's power, or may: it loses what it has not saved.
    /// The button that does it is marked destructive and is not the default, so neither Return nor
    /// a stray click on the menu item is enough.
    /// - Parameter question: what to ask, given whether another viewer is in control; nil from it
    ///   means there is nothing to ask and the button is pressed at once.
    private func confirmPower(_ action: String, _ question: (TargetInfo, Bool) -> PowerQuestion.Sheet?) {
        guard let t = target else { return }
        guard t.power else {
            let a = NSAlert(); a.messageText = "This target's power buttons are not connected"
            a.informativeText = "Wire the HID bridge's power and reset lines to the target's front-panel header and set \"power\": true for it in the server's configuration."
            sheet(a); return
        }
        let other = otherInControl
        guard let q = question(t, other) else { sendPower(action, to: t); return }
        let a = NSAlert(); a.alertStyle = .critical
        a.messageText = q.title; a.informativeText = q.text
        let go = a.addButton(withTitle: q.button)
        go.hasDestructiveAction = true; go.keyEquivalent = ""
        a.addButton(withTitle: "Cancel")
        sheet(a) { [weak self] in if $0 == .alertFirstButtonReturn { self?.sendPower(action, to: t, confirmed: action == "cycle", takingOver: other) } }
    }

    /// The target on show is sending a picture, so the machine is running.
    private var showsPicture: Bool { watchedVideo != nil && !noSignal }

    /// A short press: what a person at the machine does to start it, wake it or ask it to shut
    /// down. Starting and waking need no question; a press on a machine that is running does.
    @objc func powerPress() {
        let running = showsPicture
        confirmPower("press") { t, other in PowerQuestion.press(target: t.name, showingPicture: running, heldByOther: other) }
    }
    @objc func powerHold() { confirmPower("hold") { t, other in PowerQuestion.hold(target: t.name, heldByOther: other) } }
    @objc func powerReset() { confirmPower("reset") { t, other in PowerQuestion.reset(target: t.name, heldByOther: other) } }
    @objc func powerCycle() { confirmPower("cycle") { t, other in PowerQuestion.cycle(target: t.name, heldByOther: other) } }

    /// A running cycle can be stopped from here: there is something left to stop, and this viewer
    /// may press the target's buttons without taking them from someone else.
    var canStopCycle: Bool {
        guard isIn, let t = target, let step = t.powerStep else { return false }
        return PowerCycle.stopTitle(step: step) != nil && t.viewOnly != true && !otherInControl
    }
    /// Stop a power cycle before it switches the machine on again, which leaves the machine off
    /// (see `PowerCycle.stopTitle`).
    @objc func powerCancel() { if let t = target, canStopCycle { sendPower("cancel", to: t) } }
    /// Wake the target: Wake-on-LAN, sent by the server on its own network, or for the server's
    /// own Mac its displays woken as a person at it would. It needs no control of the target, and
    /// harms nothing.
    @objc func powerWake() {
        guard let t = target, t.wake == true, t.viewOnly != true else { return }
        client?.send(.power(PowerAction(tid: t.tid, action: "wake")))
        let sent = WakeStatus.sent(t.name)
        flash(HUDMessage(symbol: "sunrise", text: sent.text, detail: sent.detail))
    }

    /// What the picture says about waking the target on show.
    var wakeState: WakeStatus.State {
        guard let t = target else { return .none }
        return WakeStatus.state(waking: t.waking == true, showingPicture: !noSignal && pictureSeen,
                                canWake: t.wake == true && t.viewOnly != true, noSignal: noSignal)
    }

    // MARK: control

    /// What the control command does now, which is also what it is called.
    var controlTitle: String { haveControl ? "Release Control" : heldByOther ? "Take Control from Another Viewer…" : "Take Control" }
    /// Take control, or give it up. Taking it from another viewer is said in the command's name
    /// (`controlTitle`) and asked about first (`takeControl`).
    @objc func toggleControl() { if haveControl { releaseControl() } else { takeControl() } }
    /// Take control of the target on show. Control nobody holds is simply taken. From another
    /// viewer it is taken only once the person has said so: the other loses the keyboard and
    /// pointer in the middle of whatever they were doing.
    @objc func takeControl() {
        guard let t = target, t.viewOnly != true else { return }
        guard heldByOther else { client?.send(.controlRequest(ControlRequest(tid: t.tid, force: false))); return }
        let a = NSAlert()
        a.messageText = "Take control of \(t.name) from another viewer?"
        a.informativeText = "Someone else is using its keyboard and pointer. They lose both at once, part-way through whatever they are doing, and are told that another viewer took control."
        a.addButton(withTitle: "Take Control"); a.addButton(withTitle: "Cancel")
        sheet(a) { [weak self] in
            guard let self else { return }
            guard $0 == .alertFirstButtonReturn, self.target?.tid == t.tid, !self.haveControl else { self.wantsCapture = false; return }
            self.client?.send(.controlRequest(ControlRequest(tid: t.tid, force: true)))
        }
    }

    /// Something that needs control was asked for while another viewer has it. Control is not
    /// taken from them for it on the quiet: say who has it, and offer the question.
    /// - Returns: true if that is so, and the thing asked for should not go ahead.
    private func heldBack(from what: String) -> Bool {
        guard otherInControl, let t = target else { return false }
        flash(HUDMessage(symbol: "person.2", text: "Another viewer is in control of \(t.name)", detail: "Take control to \(what).",
                         buttons: [.init(title: "Take Control…") { [weak self] in self?.view.hud.endFlash(); self?.takeControl() }]), for: 8)
        return true
    }
    @objc func releaseControl() { if let t = target { setPointerCapture(false); releaseEverything(); client?.send(.controlRelease(TargetRef(tid: t.tid))) } }

    /// The Send Keys menu: combinations macOS keeps for itself or that would be dangerous to press
    /// here, and the keys firmware wants during start-up, when there is no time to find them.
    /// HID usages, pressed in order and released in reverse; nil is a separator.
    static let keysToSend: [(title: String, usages: [UInt16])?] = [
        ("Ctrl+Alt+Delete", [0xE0, 0xE2, 0x4C]), ("Alt+Tab", [0xE2, 0x2B]), ("GUI (Windows/Command) Key", [0xE3]),
        ("GUI+Tab", [0xE3, 0x2B]), ("GUI+Space", [0xE3, 0x2C]), ("Print Screen", [0x46]), nil,
        ("Esc", [0x29]), ("Delete", [0x4C]), ("F2", [0x3B]), ("F12", [0x45]),
    ]
    @objc func sendKeys(_ sender: NSMenuItem) {
        guard Self.keysToSend.indices.contains(sender.tag), let keys = Self.keysToSend[sender.tag] else { return }
        tap(keys.usages)
    }
    /// Exact transfer, any characters, but only where matrix-clipd runs on the target.
    @objc func sendClipboard() {
        guard let t = target, !heldBack(from: "send it the clipboard") else { return }
        guard let text = clipboardText() else { return }
        if !haveControl { client?.send(.controlRequest(ControlRequest(tid: t.tid, force: false))) }
        client?.send(.clipboardSet(ClipboardText(tid: t.tid, text: text)))
    }

    /// The text on this Mac's clipboard; if there is none, says so over the picture.
    private func clipboardText() -> String? {
        if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty { return text }
        flash(HUDMessage(symbol: "clipboard", text: "The clipboard has no text"))
        return nil
    }

    @objc func cancelPaste() { if let t = target { client?.send(.pasteCancel(TargetRef(tid: t.tid))) } }

    /// Esc while a paste is being typed stops it. False if there is nothing to stop.
    func stopTyping() -> Bool {
        guard typing != nil else { return false }
        cancelPaste()
        return true
    }

    /// Typing more than this is asked about first: it takes a while, and lands wherever the target's cursor is.
    static let longPaste = 2000

    /// Check first what the target's layout cannot type, and only then type.
    @objc func pasteClipboard() {
        guard let t = target, !heldBack(from: "type the clipboard"), let text = clipboardText() else { return }
        guard pendingPaste == nil, typing == nil else { return }               // one at a time: the answer must match its question
        let ask = { [weak self] in
            guard let self, self.target?.tid == t.tid, self.pendingPaste == nil else { return }
            self.pendingPaste = (t.tid, text)
            self.client?.send(.paste(Paste(tid: t.tid, text: text, dryRun: true)))
        }
        guard text.count > Self.longPaste else { ask(); return }
        let a = NSAlert()
        a.messageText = "Type \(text.count.formatted()) characters on \(t.name)?"
        a.informativeText = "The clipboard is typed key by key, which takes a while for this much text. Esc stops it."
        a.addButton(withTitle: "Type"); a.addButton(withTitle: "Cancel")
        sheet(a) { if $0 == .alertFirstButtonReturn { ask() } }
    }

    func pasteResult(_ r: PasteResult) {
        guard r.dryRun else {
            // The typing has ended: all of it typed, or stopped part of the way.
            guard let was = typing, was.tid == r.tid else { return }
            typing = nil; updateSticky()
            flash(r.cancelled ? HUDMessage(symbol: "stop.circle", text: "Typing stopped")
                              : HUDMessage(symbol: "checkmark.circle.fill", text: "Typed \(r.typed.formatted()) character\(r.typed == 1 ? "" : "s")"))
            return
        }
        guard let pending = pendingPaste, pending.tid == r.tid else { return }
        pendingPaste = nil
        guard let t = target, t.tid == r.tid else { return }    // the target changed meanwhile: do not type it elsewhere
        let text = pending.text
        let go = { [weak self] in
            guard let self, self.target?.tid == t.tid else { return }
            // Control nobody holds is taken with it. If another viewer took it meanwhile the server
            // refuses the paste, which is said, rather than typing into the middle of their work.
            if !self.haveControl { self.client?.send(.controlRequest(ControlRequest(tid: t.tid, force: false))) }
            self.client?.send(.paste(Paste(tid: t.tid, text: text, dryRun: false)))
            self.typing = (t.tid, r.typed); self.updateSticky()
        }
        guard !r.unmappable.isEmpty else { go(); return }
        let a = NSAlert()
        a.messageText = "\(r.unmappable.count) character\(r.unmappable.count == 1 ? "" : "s") cannot be typed with the target's \(t.layout.uppercased()) layout"
        a.informativeText = "These will be skipped: \(r.unmappable.joined(separator: " "))"
        a.addButton(withTitle: "Type the Rest"); a.addButton(withTitle: "Cancel")
        sheet(a) { if $0 == .alertFirstButtonReturn { go() } }
    }

    // MARK: screenshots and text

    /// There is a picture to take a still of.
    var canCapture: Bool { isIn && target != nil && !noSignal && pictureSeen && !pause.paused }
    /// For the test hooks: the picture has arrived.
    var hasPicture: Bool { pictureSeen }

    /// A still of the picture on show, at the size it has on the target; nil if none could be had.
    /// The server is asked for a keyframe, which is decoded here a second time (see `FrameGrab`).
    func grabFrame(_ done: @escaping (CGImage?) -> Void) {
        guard canCapture, let client, let t = target else { done(nil); return }
        client.queue.async { [weak self, weak client] in
            guard let self, let client else { DispatchQueue.main.async { done(nil) }; return }
            if let g = self.grab { g.add(done); return }
            guard let info = self.streamInfo, info.tid == t.tid else { DispatchQueue.main.async { done(nil) }; return }
            // Let go of on the queue it is kept on, which outlives the connection: a still that ends
            // after the connection has gone must not stay behind and answer for every later one.
            let queue = client.queue
            let g = FrameGrab(codec: info.codec, done: done) { [weak self] g in
                queue.async { if self?.grab === g { self?.grab = nil } }
            }
            self.grab = g
            // The server answers keyframe requests only every so often: ask again until one has come.
            for delay in [0, 0.4, 0.8, 1.6] {
                client.queue.asyncAfter(deadline: .now() + delay) { [weak self, weak client, weak g] in
                    guard let self, let g, self.grab === g, !g.sawKeyframe else { return }
                    client?.send(.keyframe(TargetRef(tid: t.tid)))
                }
            }
        }
    }

    /// Give up the still being taken (network queue): the stream it was to come from is gone, with
    /// the connection, the target or the display. Whoever asked for it is told there is none.
    private func dropGrab() {
        let g = grab
        grab = nil
        g?.cancel()
    }

    private func noPicture() {
        flash(HUDMessage(symbol: "exclamationmark.triangle.fill", tint: .systemOrange, text: "No picture to capture", detail: "Try again once \(target?.name ?? displayName) shows one."))
    }

    /// The names a screenshot's file carries: the Mac, and what of it is in the picture.
    private var captureNames: (server: String, target: String?) {
        guard let t = target else { return (displayName, nil) }
        let display = displays.count > 1 ? currentDisplay?.name : nil
        let what = [knownTargets.count > 1 || t.name != serverName ? t.name : nil, display].compactMap { $0 }.joined(separator: " ")
        return (serverName, what.isEmpty ? nil : what)
    }

    /// Save the picture as a PNG on the Desktop (or the folder chosen in Settings).
    @objc func saveScreenshot() { saveScreenshotFile(then: nil) }
    /// - Parameter done: for the test hook: where it went.
    func saveScreenshotFile(then done: ((URL?) -> Void)?) {
        let names = captureNames
        grabFrame { [weak self] image in
            guard let self else { return }
            guard let image else { self.noPicture(); done?(nil); return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = Result { try Screenshot.save(image, server: names.server, target: names.target) }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    switch result {
                    case .success(let url):
                        self.flash(HUDMessage(symbol: "camera.viewfinder", text: "Screenshot saved", detail: url.lastPathComponent,
                                              buttons: [.init(title: "Show in Finder") { [weak self] in
                                                  NSWorkspace.shared.activateFileViewerSelecting([url]); self?.view.hud.endFlash()
                                              }], announcement: "Screenshot saved."), for: 6)
                        done?(url)
                    case .failure(let error):
                        let a = NSAlert(); a.messageText = "The screenshot could not be saved"
                        a.informativeText = "\(error.localizedDescription) Choose another folder in Settings, or copy the screenshot instead."
                        if done == nil { self.sheet(a) }
                        done?(nil)
                    }
                }
            }
        }
    }

    @objc func copyScreenshot() {
        grabFrame { [weak self] image in
            guard let self else { return }
            guard let image, Screenshot.copy(image) else { self.noPicture(); return }
            self.flash(HUDMessage(symbol: "doc.on.clipboard", text: "Screenshot copied", detail: "\(image.width) × \(image.height)", announcement: "Screenshot copied."))
        }
    }

    /// Copy Text from Screen: drag a rectangle over the picture (or Return for all of it), and the
    /// text found in it goes to this Mac's clipboard.
    @objc func copyTextFromScreen() {
        guard canCapture, selection == nil else { return }
        TextRecognition.warmUp()
        let overlay = SelectionOverlay(frame: view.bounds)
        overlay.picture = { [weak self] in self?.view.videoRect ?? .zero }
        let hadKeyboard = view.hasFocus
        overlay.onFinish = { [weak self, weak overlay] rect in
            guard let self, let overlay, self.selection === overlay else { return }
            let stillHere = overlay.window?.firstResponder === overlay
            let pixels = rect.flatMap { self.view.geometry.pixelRect(for: $0) }
            self.endSelection()
            // Back to how it was: typing into the target, or not.
            if stillHere { self.window?.makeFirstResponder(hadKeyboard ? self.view : nil) }
            if let pixels { self.copyText(in: pixels, of: self.view.videoSize) }
        }
        // Under the HUD, which says what to do; clicks pass through that to the overlay.
        view.addSubview(overlay, positioned: .below, relativeTo: view.hud)
        selection = overlay
        setPointerCapture(false)
        window?.makeFirstResponder(overlay)
        updateSticky()
    }

    private func endSelection() {
        guard let overlay = selection else { return }
        selection = nil
        overlay.onFinish = nil
        overlay.removeFromSuperview()
        updateSticky()
    }

    /// Recognise the text in part of the picture and put it on the clipboard.
    /// - Parameters:
    ///   - pixels: the part, in picture pixels from the top left.
    ///   - size: the picture's size when the part was chosen (the still may come at another).
    ///   - done: for the test hook, which gets the text found instead of the clipboard getting it.
    func copyText(in pixels: CGRect, of size: CGSize, then done: ((String?) -> Void)? = nil) {
        view.hud.flash(HUDMessage(spinner: true, text: "Reading text…", announcement: ""), for: 60)
        grabFrame { [weak self] image in
            guard let self else { return }
            guard let image else { self.view.hud.endFlash(); self.noPicture(); done?(nil); return }
            var part = pixels
            if size.width > 0, size.height > 0, CGSize(width: image.width, height: image.height) != size {
                let sx = CGFloat(image.width) / size.width, sy = CGFloat(image.height) / size.height
                part = CGRect(x: pixels.minX * sx, y: pixels.minY * sy, width: pixels.width * sx, height: pixels.height * sy).integral
            }
            guard let cropped = image.cropping(to: part) else { self.view.hud.endFlash(); self.noPicture(); done?(nil); return }
            TextRecognition.recognise(cropped) { [weak self] text in
                guard let self else { return }
                self.view.hud.endFlash()
                if let done { done(text); return }
                guard !text.isEmpty else {
                    self.flash(HUDMessage(symbol: "text.viewfinder", text: "No text found", detail: "Try a larger selection, or Actual Size for small text."))
                    return
                }
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                let first = lines.first.map { $0.count > 60 ? String($0.prefix(60)) + "…" : String($0) } ?? ""
                self.flash(HUDMessage(symbol: "text.viewfinder", text: lines.count == 1 ? "Text copied" : "\(lines.count) lines of text copied", detail: first,
                                      announcement: lines.count == 1 ? "Text copied: \(first)" : "\(lines.count) lines of text copied."), for: 4)
            }
        }
    }

    // MARK: status

    func updateTitle() {
        guard let t = target else { return }
        // The server's name first: with several Macs open, it is what tells the windows apart.
        // Only the names: who has the keyboard and pointer is said over the picture, when it changes.
        title = knownTargets.count > 1 || t.name != serverName ? "\(serverName) — \(t.name)" : serverName
        workspace?.sessionChanged(self)
        announceInputState()
    }

    /// Who has the keyboard and pointer, as far as the person needs telling.
    private enum InputState { case captured, viewOnly, keyboardHere, controlling }
    /// Control was lost to another viewer rather than given up here.
    private var takenByOther = false
    /// Back in after the connection dropped, and nothing has been said about it yet.
    private var justReconnected = false

    /// Say along the bottom of the picture what just changed: control gained or lost, the keyboard
    /// here or there, the pointer captured. Each passes after a moment, except the captured pointer,
    /// which keeps its way out on show for as long as it lasts.
    private func announceInputState() {
        guard isIn, let t = target else { return }
        let state: InputState = pointerCaptured ? .captured : !haveControl ? .viewOnly : !view.hasFocus ? .keyboardHere : .controlling
        updateSticky()
        // Dragging a selection borrows the keyboard for a moment: that is not news.
        guard selection == nil, state != announcedState else { return }
        let was = announcedState
        announcedState = state
        switch state {
        case .captured: break                       // the sticky message says it
        case .viewOnly:
            // After a reconnect this is the first thing said, so it carries that news too.
            let text = justReconnected ? "Reconnected to \(serverName)" : takenByOther ? "Another viewer took control" : "View only"
            flash(HUDMessage(symbol: justReconnected ? "checkmark.circle" : "eye", text: text, detail: t.viewOnly == true ? "This Mac may only watch \(t.name)." : "Click the picture to take control."))
            justReconnected = false
        case .keyboardHere:
            flash(HUDMessage(symbol: "keyboard", text: "Keyboard and pointer are on this Mac", detail: "Click the picture to use them on \(t.name)."))
        case .controlling:
            let text = was == .captured ? "Pointer released" : was == .keyboardHere ? "Keyboard and pointer are on \(t.name)" : "You are in control of \(t.name)"
            flash(HUDMessage(symbol: "cursorarrow.rays", text: text, detail: "Press and release ⌃⌥⌘ to bring them back to this Mac.",
                             announcement: "\(text). Press and release Control, Option and Command together to bring them back to this Mac."))
        }
    }

    /// This Mac has just been put on show: say again who has the keyboard and pointer. With
    /// several Macs open, it is what tells the person which one their typing will reach.
    func cameOnShow() {
        announcedState = nil
        announceInputState()
        // The mark at the top of the picture says it to the eye; say it to VoiceOver too.
        if isRecording { HUD.announce("\(watchedName) is being recorded.", in: view) }
    }

    /// What stays along the bottom of the picture while it is true.
    private func updateSticky() {
        if selection != nil {
            view.hud.setSticky(HUDMessage(symbol: "text.viewfinder", text: "Drag over the text to copy", detail: "Return for the whole screen · Esc to cancel",
                                          announcement: "Drag over the text to copy. Press Return to copy all the text on the screen, or Escape to cancel."))
        } else if let typing {
            view.hud.setSticky(HUDMessage(spinner: true, text: "Typing \(typing.count.formatted()) character\(typing.count == 1 ? "" : "s")…", detail: "Esc to stop",
                                          buttons: [.init(title: "Stop") { [weak self] in self?.cancelPaste() }],
                                          announcement: "Typing \(typing.count) characters. Press Escape to stop."))
        } else if isIn, let t = target, let step = t.powerStep {
            // The way out is named for what it does, and offered only to whoever may press the
            // target's buttons without taking them from someone: stopping leaves the machine off.
            let stop = canStopCycle ? PowerCycle.stopTitle(step: step).map { [HUDMessage.Button(title: $0) { [weak self] in self?.powerCancel() }] } : nil
            view.hud.setSticky(HUDMessage(spinner: true, text: "Power cycling \(t.name)", detail: PowerCycle.describe(step: step), buttons: stop ?? [], announcement: ""))
        } else if pointerCaptured {
            view.hud.setSticky(HUDMessage(symbol: "cursorarrow.motionlines", text: "Pointer captured", detail: "Press and release ⌃⌥⌘ to release it.",
                                          announcement: "Pointer captured. Press and release Control, Option and Command together to release it."))
        } else {
            view.hud.setSticky(nil)
        }
    }

    /// A passing message along the bottom of the picture. One for a Mac that is not on show is
    /// dropped: it would be gone before the person looked.
    func flash(_ message: HUDMessage, for seconds: TimeInterval = HUD.flash) {
        guard workspace?.selectedSession === self else { return }
        view.hud.flash(message, for: seconds)
    }

    /// The message in the middle of the picture: why there is none, or why it has stopped.
    func refreshStatus() {
        let hud = view.hud
        let disconnect = HUDMessage.Button(title: "Disconnect") { [weak self] in self?.disconnect() }
        if let f = failure {
            hud.setStatus(HUDMessage(symbol: f.symbol, tint: f.tint, text: f.title, detail: f.text,
                                     buttons: [.init(title: "Close") { [weak self] in self?.disconnect() }, .init(title: "Try Again") { [weak self] in self?.reconnectAfterFailure() }]),
                          dimmed: true)
        } else if awaitingCode {
            hud.setStatus(HUDMessage(symbol: "lock.shield", text: "\(displayName) is asking for a pairing code", detail: "It no longer knows this Mac. The code is on its screen.",
                                     buttons: [disconnect, .init(title: "Enter Code…") { [weak self] in if let self { self.app.enterCode(for: self) } }]), dimmed: true)
        } else if !isIn {
            guard workspace != nil else { hud.setStatus(nil); return }
            guard reconnectAttempt > 0 else {
                hud.setStatus(HUDMessage(spinner: true, text: "Connecting to \(displayName)…", buttons: [disconnect]), dimmed: true)
                return
            }
            let wait = retryAt.map { max(1, Int($0.timeIntervalSinceNow.rounded(.up))) }
            hud.setStatus(HUDMessage(spinner: true, text: "Reconnecting to \(displayName)…",
                                     detail: wait.map { "Attempt \(reconnectAttempt) in \($0) s" } ?? "Attempt \(reconnectAttempt)…",
                                     buttons: [disconnect, .init(title: "Try Now") { [weak self] in self?.retryNow() }],
                                     announcement: "Connection to \(displayName) lost. Reconnecting."), dimmed: true)
        } else if wakeState == .waking, let t = target {
            hud.setStatus(HUDMessage(spinner: true, text: WakeStatus.wakingText(t.name), detail: WakeStatus.wakingDetail))
        } else if noSignal {
            let why = noSignalText.map(\.capitalizingFirst)
            let detail = why?.lowercased() == "no signal" ? nil : why
            if wakeState == .asleepOrOff {
                // The way out is right here, not only in the Power menu.
                hud.setStatus(HUDMessage(symbol: "display.trianglebadge.exclamationmark", text: "No signal", detail: detail ?? WakeStatus.asleepDetail,
                                         buttons: [.init(title: "Wake") { [weak self] in self?.powerWake() }]))
            } else {
                hud.setStatus(HUDMessage(symbol: "display.trianglebadge.exclamationmark", text: "No signal", detail: detail))
            }
        } else if !pictureSeen {
            hud.setStatus(HUDMessage(spinner: true, text: "Waiting for picture…", announcement: ""))
        } else {
            hud.setStatus(nil)
        }
    }

    func tick() {
        // The countdown to the next attempt, while reconnecting.
        if !isIn, retryAt != nil { refreshStatus() }
        // Nothing goes to the server before it has let this viewer in: a pairing request is still
        // waiting for its code, and anything else then would end it.
        guard client != nil, isIn else { return }
        client?.queue.async {
            let fps = self.framesThisSecond; self.framesThisSecond = 0
            let seen = self.frames > self.framesAtSelect
            let sorted = self.latency.sorted(); self.latency.removeAll(keepingCapacity: true)
            // A picture that stands still sends no frames, so there is nothing to time: the last figures stand.
            if let p50 = StreamStats.percentile(sorted, 0.5) { self.lastP50 = p50; self.lastP95 = StreamStats.percentile(sorted, 0.95) }
            self.gapHistory.append(self.gaps)
            if self.gapHistory.count > StreamStats.gapWindow + 1 { self.gapHistory.removeFirst() }
            let info = self.streamInfo
            var stats = StreamStats()
            if let info {
                stats.codec = info.codec.rawValue; stats.width = info.width; stats.height = info.height
                stats.reduced = info.reduced == true
                stats.fps = fps; stats.p50 = self.lastP50; stats.p95 = self.lastP95
                stats.bitsPerSecond = self.bytesThisSecond * 8
                stats.gaps = self.gaps; stats.recentGaps = self.gaps - (self.gapHistory.first ?? self.gaps)
                stats.decodeErrors = self.enqueueErrors
            }
            self.bytesThisSecond = 0
            DispatchQueue.main.async {
                if fps > 0 { self.noSignal = false; self.noSignalText = nil }
                guard self.isIn else { return }             // dropped since this second's count was taken
                guard !self.pause.paused else { return }    // out of sight: the last figures stand until it is back
                self.pictureSeen = seen
                self.refreshStatus()
                // "No signal" stays up for as long as it is true; a still screen (0 fps) is something else.
                if self.noSignal { self.stats = StreamStats(); self.showStreamLine(self.noSignalText ?? "No signal"); return }
                self.stats = stats
                // The codec and the rest are a click away, behind the signal bars.
                var parts = self.displays.count > 1 ? [self.currentDisplay?.name ?? ""] : []
                if info != nil { parts += ["\(stats.width) × \(stats.height)" + (stats.reduced ? " (reduced)" : ""), "\(fps) fps"] + (stats.p50.map { [StreamStats.milliseconds($0)] } ?? []) }
                self.showStreamLine(parts.filter { !$0.isEmpty }.joined(separator: " · "))
            }
            self.ticks += 1
            // Often at first, to find a clean exchange quickly; then now and then to keep the clock offset fresh.
            if self.ticks < 10 || self.ticks % 5 == 0 { self.client?.send(.ping(Ping(id: 1, ts: Double(hostMicros())))) }
        }
    }

    /// Statistics for the test hook, as one JSON line, and whether video arrived and decoded. Called back on the main queue.
    func report(_ done: @escaping (String, Bool) -> Void) {
        guard let client else {
            done("{\"server\":\"\(displayName)\",\"frames\":0}", false); return
        }
        client.queue.async {
            let status = self.view.display.sampleBufferRenderer.status
            let err = self.view.display.sampleBufferRenderer.error.map { "\($0)" } ?? ""
            let sorted = self.allLatency.sorted()
            if let a = self.audioForNetworkQueue?.stats { print("audio: \(a.packets) packets received, \(a.played) buffers played, \(a.dropped) dropped") }
            let line = "{\"server\":\"\(self.displayName)\",\"frames\":\(self.frames),\"gaps\":\(self.gaps),\"enqueueErrors\":\(self.enqueueErrors),\"rendererStatus\":\(status.rawValue),\"rendererError\":\"\(err)\",\"codec\":\"\(self.streamInfo?.codec.rawValue ?? "")\",\"latencyP50Ms\":\(sorted.isEmpty ? -1 : sorted[sorted.count / 2])}"
            let good = self.frames > 0 && status != .failed
            DispatchQueue.main.async { done(line, good) }
        }
    }
}

/// Why a connection ended for good, in words for the person: a short title and what to do about it.
struct ConnectionFailure {
    var title: String
    var text: String
    /// Something may be impersonating the Mac or intercepting the connection. Shown as a
    /// security warning, not as an ordinary failure.
    var security = false

    var symbol: String { security ? "exclamationmark.shield.fill" : "exclamationmark.triangle.fill" }
    var tint: NSColor { security ? .systemRed : .systemOrange }
}

func fatal(_ title: String, _ detail: String) -> Never {
    print("error: \(title) \(detail)")
    if opt("exit-after") == nil {
        let a = NSAlert(); a.messageText = title; a.informativeText = detail; a.runModal()
    }
    exit(2)
}

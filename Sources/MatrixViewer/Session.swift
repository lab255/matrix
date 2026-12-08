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
    var haveControl = false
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
        return what + (haveControl ? "In control" : "Viewing")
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
        old?.queue.async { self.audioForNetworkQueue = nil; self.audioStream = nil; player?.stop() }
        target = nil; haveControl = false; serverName = ""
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
        failure = nil; awaitingCode = false; reconnectAttempt = 0; retryAt = nil; pictureSeen = false
        view.setAccessibilityLabel("Screen of \(w.server)")
        // How this Mac's picture was last scaled.
        if let key = serverKey?.hex, let saved = loadSavedServers().first(where: { $0.serverKey == key }) { view.scaling = saved.scaling ?? .fit }
        app.sessionAdmitted(self)
        refreshStatus()
        justReconnected = reconnected
        // After a reconnect, stay on the target that was being worked on.
        let wanted = target?.id ?? opt("target")
        guard let t = w.targets.first(where: { $0.id == wanted }) ?? w.targets.first(where: { opt("target") == nil || $0.id == opt("target") }) else {
            // Asked for by name on the command line: that is the caller's mistake, and it should hear of it.
            if opt("target") != nil { fatal("The server offers no target.", "Targets: \(w.targets.map(\.id))") }
            // Otherwise it is the server's doing, and one server must not be able to take the other windows down.
            fail(ConnectionFailure(title: "\(w.server.prefix(80)) has nothing to show", text: "It offers no screen or target to this Mac. Check what it shares in Matrix Status there."))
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
        target = t; haveControl = false
        noSignal = t.video == nil; noSignalText = nil
        pendingPaste = nil; typing = nil; pictureSeen = false; announcedState = nil
        view.hud.setSticky(nil)
        client?.queue.async {
            self.streamInfo = nil; self.builder = nil                           // the old target's stream is gone
            self.framesAtSelect = self.frames
            // And its last picture with it: showing one machine while typing into another would be dangerous.
            self.view.display.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
        client?.send(.subscribe(Subscribe(tid: t.tid, codecs: [.hevc422, .hevc, .h264])))
        client?.send(.ping(Ping(id: 1, ts: Double(hostMicros()))))
        updateTitle()
        refreshStatus()
    }

    func disconnected(_ reason: String) {
        setPointerCapture(false); haveControl = false; view.hidesCursor = false; view.resetInputState()
        // The player stops with the connection; `wantedAudio` keeps the person's choice for the reconnect.
        let old = audio; audio = nil
        client?.queue.async { self.audioForNetworkQueue = nil; self.audioStream = nil; old?.stop() }
        let wasIn = isIn
        serverName = ""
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
            updateTitle()
            app.sessionsChanged()
        case .target(let t):
            if let i = knownTargets.firstIndex(where: { $0.tid == t.tid }) { knownTargets[i] = t }
            if t.tid == target?.tid {
                target = t
                noSignal = t.video == nil
                if noSignal { subtitle = "No signal" }
                refreshStatus()
                workspace?.sessionChanged(self)
            }
        case .pasteResult(let r):
            pasteResult(r)
        case .clipboard(let c):
            guard haveControl, c.tid == target?.tid else { return }      // never overwrite the Mac's clipboard from a target we are only watching
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(c.text, forType: .string)
            flash(HUDMessage(symbol: "doc.on.clipboard", text: "Clipboard copied from \(target?.name ?? displayName)"))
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
            case "no_signal":
                // No picture yet (no signal, or the server is still waiting for camera access): keep asking,
                // for as long as this is still the target on show and it has produced nothing.
                guard let asked = target else { break }
                noSignal = true; noSignalText = e.message
                subtitle = e.message
                refreshStatus()
                workspace?.sessionChanged(self)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, let t = self.target, t.tid == asked.tid, self.noSignal else { return }
                    self.client?.send(.subscribe(Subscribe(tid: t.tid, codecs: [.hevc422, .hevc, .h264])))
                }
            default:
                // Everything else is the answer to something the person just did, so say it where they will see it.
                pendingPaste = nil
                if typing != nil { typing = nil; updateSticky() }      // the paste it was typing (or about to) is over
                let a = NSAlert(); a.messageText = "\(displayName) could not do that"; a.informativeText = e.message.capitalizingFirst
                sheet(a)          // a sheet, not a modal loop: the picture keeps running behind it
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
        view.onEscape = { [weak self] in self?.escape() }
        view.onCancelKey = { [weak self] in self?.stopTyping() ?? false }
        view.onFocusLost = { [weak self] in self?.setPointerCapture(false); self?.releaseEverything(); self?.updateTitle() }
        view.onFocusGained = { [weak self] in self?.updateTitle() }
        view.onClick = { [weak self] in
            guard let self, let t = self.target, !self.haveControl else { return }
            self.client?.send(.controlRequest(ControlRequest(tid: t.tid, force: false)))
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
        } else {
            guard let old = audio else { return }
            client?.send(.audioUnsubscribe(TargetRef(tid: t.tid)))        // for the target it was subscribed on: call before switching
            audio = nil
            client?.queue.async { self.audioForNetworkQueue = nil; self.audioStream = nil; old.stop() }
        }
    }

    // MARK: menu commands (reached through the responder chain while this window is in front)

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(togglePointerCapture): item.state = pointerCaptured ? .on : .off
        case #selector(toggleAudio): item.state = audio != nil ? .on : .off
        case #selector(pickTarget(_:)): item.state = (item.representedObject as? Int) == target?.tid ? .on : .off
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

    func power(_ action: String, confirm: String?) {
        guard let t = target else { return }
        guard t.power else {
            let a = NSAlert(); a.messageText = "This target's power buttons are not connected"
            a.informativeText = "Wire the HID bridge's power and reset lines to the target's front-panel header and set \"power\": true for it in the server's configuration."
            sheet(a); return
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
        sheet(a) { if $0 == .alertSecondButtonReturn { go() } }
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
        guard let t = target else { return }
        guard let text = clipboardText() else { return }
        if !haveControl { client?.send(.controlRequest(ControlRequest(tid: t.tid, force: true))) }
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
        guard let t = target, let text = clipboardText() else { return }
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
            if !self.haveControl { self.client?.send(.controlRequest(ControlRequest(tid: t.tid, force: true))) }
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
        guard state != announcedState else { return }
        let was = announcedState
        announcedState = state
        switch state {
        case .captured: break                       // the sticky message says it
        case .viewOnly:
            // After a reconnect this is the first thing said, so it carries that news too.
            let text = justReconnected ? "Reconnected to \(serverName)" : takenByOther ? "Another viewer took control" : "View only"
            flash(HUDMessage(symbol: justReconnected ? "checkmark.circle" : "eye", text: text, detail: "Click the picture to take control."))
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
    }

    /// What stays along the bottom of the picture while it is true.
    private func updateSticky() {
        if let typing {
            view.hud.setSticky(HUDMessage(spinner: true, text: "Typing \(typing.count.formatted()) character\(typing.count == 1 ? "" : "s")…", detail: "Esc to stop",
                                          buttons: [.init(title: "Stop") { [weak self] in self?.cancelPaste() }],
                                          announcement: "Typing \(typing.count) characters. Press Escape to stop."))
        } else if pointerCaptured {
            view.hud.setSticky(HUDMessage(symbol: "cursorarrow.motionlines", text: "Pointer captured", detail: "Press and release ⌃⌥⌘ to release it.",
                                          announcement: "Pointer captured. Press and release Control, Option and Command together to release it."))
        } else {
            view.hud.setSticky(nil)
        }
    }

    /// A passing message along the bottom of the picture. One for a Mac that is not on show is
    /// dropped: it would be gone before the person looked.
    func flash(_ message: HUDMessage) {
        guard workspace?.selectedSession === self else { return }
        view.hud.flash(message)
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
        } else if noSignal {
            let why = noSignalText.map(\.capitalizingFirst)
            hud.setStatus(HUDMessage(symbol: "display.trianglebadge.exclamationmark", text: "No signal", detail: why?.lowercased() == "no signal" ? nil : why))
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
            let p50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
            let info = self.streamInfo
            DispatchQueue.main.async {
                if fps > 0 { self.noSignal = false; self.noSignalText = nil }
                guard self.isIn else { return }             // dropped since this second's count was taken
                self.pictureSeen = seen
                self.refreshStatus()
                // "No signal" stays up for as long as it is true; a still screen (0 fps) is something else.
                if self.noSignal { self.subtitle = self.noSignalText ?? "No signal"; return }
                self.subtitle = info.map { "\($0.codec.rawValue) \($0.width)x\($0.height)  \(fps) fps  \(String(format: "%.1f", p50)) ms" } ?? ""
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

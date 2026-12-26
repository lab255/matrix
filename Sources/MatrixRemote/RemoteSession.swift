import Foundation
import CoreGraphics
import Observation
import MatrixProtocol
import MatrixCrypto
import MatrixTransport
import MatrixClient
import MatrixPlayback

/// How good a picture to ask for.
public enum PictureChoice: String, CaseIterable, Sendable {
    case automatic, sharpest, lowData

    func request(tid: Int) -> ViewQuality {
        switch self {
        case .automatic: return ViewQuality(tid: tid)
        case .sharpest: return ViewQuality(tid: tid, fixedSize: true)
        case .lowData: return ViewQuality(tid: tid, height: 720, bitrate: 4_000_000)
        }
    }
}

/// Seconds before each attempt to get back to a Mac that dropped, as the Mac app waits.
public enum Reconnect {
    static let schedule: [TimeInterval] = [2, 4, 8, 15]
    public static func delay(attempt: Int) -> TimeInterval { schedule[min(max(attempt, 1), schedule.count) - 1] }
}

/// One Mac being used from this device: the connection, what it shows, and who has its keyboard
/// and pointer. The interface reads its state and calls its methods; it draws nothing itself.
@MainActor @Observable public final class RemoteSession {
    public struct Failure: Equatable, Sendable {
        public var title: String, text: String
        /// Someone may be pretending to be the Mac: shown as a warning, not as an ordinary failure.
        public var security = false
    }
    public enum Phase: Equatable, Sendable {
        case connecting
        /// The Mac shows a code, to be typed here (`submit(code:)`).
        case code
        case connected
        /// It was connected; the attempt of this number is under way or due.
        case reconnecting(Int)
        case failed(Failure)
        /// Out of sight: iOS stops an app's connections in the background, so it is let go of properly.
        case suspended
        case ended
    }

    public private(set) var phase = Phase.connecting
    public private(set) var name: String
    public private(set) var targets = [TargetInfo]()
    public private(set) var target: TargetInfo?
    public private(set) var stream: StreamInfo?
    /// A picture of the target on show has arrived.
    public private(set) var hasPicture = false
    /// Why there is no picture, in the server's words.
    public private(set) var noSignal: String?
    public private(set) var haveControl = false
    public private(set) var otherInControl = false
    public private(set) var soundOn = false
    public private(set) var quality = PictureChoice.automatic
    /// Something to tell the person; `noticeCount` changes with each, also when it is said again.
    public private(set) var notice: String?
    public private(set) var noticeCount = 0
    public private(set) var pointer = RemotePointer()
    public private(set) var modifiers = StickyModifiers()
    /// Text the server is typing.
    public private(set) var typing = false

    public var viewOnly: Bool { target?.viewOnly == true }
    public var canControl: Bool { phase == .connected && target?.hid == true && !viewOnly }
    public var displays: [DisplayInfo] { target?.displays ?? [] }
    public var display: DisplayInfo? {
        let shown = target.flatMap { chosen[$0.id] } ?? stream?.display
        return displays.first { $0.id == shown } ?? displays.first
    }

    /// Called before sound starts, to set up the system's audio session.
    @ObservationIgnored public var prepareSound: () throws -> Void = {}
    @ObservationIgnored private let sink: PictureSink
    @ObservationIgnored private let saved: SavedMacs?
    @ObservationIgnored private var attempts: [MatrixClient.Options]
    @ObservationIgnored private var at = 0
    @ObservationIgnored private var client: MatrixClient?
    @ObservationIgnored private var pipe: StreamPipe?
    /// Counts connections; what an earlier one still delivers is ignored.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var reached = false
    @ObservationIgnored private var wasConnected = false
    @ObservationIgnored private var refusal: ErrorInfo?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var chosen = [String: String]()
    @ObservationIgnored private var keyboard = HardwareKeyboard()
    @ObservationIgnored private var scroll = ScrollAccumulator()
    @ObservationIgnored private var asksForQuality = false
    /// Sound was turned on here: a connection that comes back brings it along.
    @ObservationIgnored private var wantsSound = false
    @ObservationIgnored private var characters = false
    /// Seconds to reach an address before the next one is tried.
    @ObservationIgnored var reachWithin: TimeInterval = 8

    public init(name: String, attempts: [MatrixClient.Options], saved: SavedMacs?, sink: PictureSink) {
        self.name = name; self.attempts = attempts; self.saved = saved; self.sink = sink
    }

    // MARK: connection

    public func start() {
        guard !attempts.isEmpty else { phase = .failed(Failure(title: "Not an address", text: "Enter a pairing link, or an address such as mini.local or 192.168.1.20.")); return }
        at = 0; phase = wasConnected ? .reconnecting(1) : .connecting
        connect()
    }

    private func connect() {
        generation += 1
        let gen = generation, options = attempts[at]
        reached = false; refusal = nil
        let c = MatrixClient(options: options), p = StreamPipe(sink: sink, client: c)
        func main(_ work: @escaping @MainActor (RemoteSession) -> Void) {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { if let self, self.generation == gen { work(self) } }
            }
        }
        c.onHandshake = { key in main { $0.handshake(key) } }
        c.onWelcome = { w in main { $0.welcomed(w) } }
        c.onVideo = { p.video($0) }
        c.onAudio = { p.audio($0) }
        c.onControl = { m in
            switch m {
            case .stream(let s): p.begin(s)          // in order with the frames that follow it
            case .audio(let a): p.audioStream = a.stream
            case .audioEnd: p.audioStream = nil
            default: break
            }
            main { $0.received(m) }
        }
        c.onClose = { reason in main { $0.closed(reason) } }
        p.onPicture = { main { $0.hasPicture = true; $0.noSignal = nil } }
        client = c; pipe = p
        c.connect()
        let limit = reachWithin
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard let self, self.generation == gen, !self.reached else { return }
            self.client?.close()
            self.closed("no answer")
        }
    }

    private func handshake(_ key: Data) {
        reached = true
        // From now on this Mac, and only this one, is the one being connected to.
        if attempts[at].pinnedServerKey == nil { attempts[at].pinnedServerKey = key }
        attempts = [attempts[at]] + attempts.enumerated().filter { $0.offset != at && $0.element.pinnedServerKey == key }.map(\.element)
        at = 0
    }

    private func welcomed(_ w: Welcome) {
        name = w.server; targets = w.targets; wasConnected = true
        asksForQuality = w.supports(ViewQuality.feature); characters = w.supports(InputEvent.keyCharFeature)
        for i in attempts.indices { attempts[i].trustsServerKey = true; attempts[i].pairToken = nil; attempts[i].pairRequest = true }
        let o = attempts[at]
        if let key = o.pinnedServerKey {
            saved?.remember(SavedMac(id: key.hex, name: w.server, hosts: [o.host], port: o.port, tls: o.tls, path: o.path, lastUsed: Date()))
        }
        guard let t = w.targets.first(where: { $0.id == target?.id }) ?? w.targets.first else {
            fail(Failure(title: "Nothing to show", text: "\(w.server) offers this device no screen. Check Sharing in Matrix on that Mac.")); return
        }
        phase = .connected
        let sound = wantsSound
        target = nil                    // of the connection before this one
        show(t)
        if sound { setSound(true) }
    }

    private func closed(_ reason: String) {
        generation += 1
        forgetConnection()
        if let r = refusal { fail(Self.failure(r, name: name)); return }
        if reason.contains("pinned"), at + 1 >= attempts.count {
            fail(Failure(title: "This is not the \(name) you paired with",
                         text: "Something else answered at its address. If Matrix was reinstalled there, remove it from the list and pair again. Otherwise do not connect to it from this network.", security: true))
            return
        }
        if !reached, at + 1 < attempts.count { at += 1; connect(); return }
        at = 0
        guard wasConnected else {
            let versions = reason.contains("handshake failed")
            fail(versions ? Failure(title: "Different versions of Matrix", text: "Update Matrix on that Mac and on this device, then try again.")
                          : Failure(title: "Cannot reach \(name)", text: "Check that it is on, that Matrix is sharing it, and that this device is on the same network or VPN. If iOS asked about devices on your local network, it has to be allowed in Settings.")); return
        }
        var attempt = 1
        if case .reconnecting(let n) = phase { attempt = n + 1 }
        phase = .reconnecting(attempt)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Reconnect.delay(attempt: attempt)))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    private func forgetConnection() {
        retry?.cancel(); retry = nil
        let p = pipe
        client?.queue.async { p?.player?.stop(); p?.player = nil }
        client = nil; pipe = nil
        haveControl = false; otherInControl = false; typing = false; stream = nil; soundOn = false
        letGo()
    }

    private func fail(_ f: Failure) {
        let c = client
        generation += 1
        forgetConnection(); c?.close()
        phase = .failed(f)
    }

    public func submit(code: String) {
        switch client?.submitPairingCode(code) {
        case .sent?: phase = .connecting
        case .alreadyTried?:
            fail(Failure(title: "That code was already used", text: "A Mac shows a new code each time. If it is showing this one again, something on this network may be intercepting the connection: do not pair here.", security: true))
        case .notACode?, nil: break
        }
    }

    /// Try again now, whether it is waiting to or has given up.
    public func tryAgain() {
        switch phase {
        case .reconnecting, .failed, .suspended:
            generation += 1
            let c = client; forgetConnection(); c?.close()
            start()
        default: break
        }
    }

    /// The app is no longer in front. Nothing may stay held down on the Mac, and someone else may want it.
    public func suspend() {
        switch phase {
        case .connected, .reconnecting: break
        default: return                     // a code is looked up on the other screen; that must not end the pairing
        }
        leave(); phase = .suspended
    }
    public func resume() { if phase == .suspended { start() } }

    public func end() { leave(); phase = .ended }

    private func leave() {
        if let t = target, haveControl {
            client?.send(.releaseAll, tid: t.tid)
            client?.send(.controlRelease(TargetRef(tid: t.tid)))
        }
        generation += 1
        let c = client; forgetConnection()
        c?.close()
    }

    static func failure(_ e: ErrorInfo, name: String) -> Failure {
        switch e.code {
        case "bad_code": return Failure(title: "That was not the code", text: "Try again to have \(name) show a new one.")
        case "code_mismatch":
            return Failure(title: "The code did not match", text: "If you typed it exactly as \(name) showed it, another device may be intercepting the connection: do not pair on this network. If it was a slip, try again for a new code.", security: true)
        case "unverified_server":
            return Failure(title: "This may not be \(name)", text: "The Mac that answered could not prove that it is the one showing the code. Do not connect to it from this network.", security: true)
        case "busy": return Failure(title: "\(name) is busy pairing", text: "Someone else is pairing with it. Try again in a moment.")
        case "version": return Failure(title: "Different versions of Matrix", text: "Update Matrix on \(name) and on this device, then try again.")
        case "rate_limited": return Failure(title: "\(name) is not pairing right now", text: e.message.sentence)
        default: return Failure(title: "Not paired with \(name)", text: "\(e.message.sentence) Try again to pair with a code.")
        }
    }

    // MARK: messages

    private func received(_ m: ControlMessage) {
        switch m {
        case .pairPrompt(let p): name = p.server; phase = .code
        case .target(let t):
            if let i = targets.firstIndex(where: { $0.tid == t.tid }) { targets[i] = t }
            guard t.tid == target?.tid else { return }
            let video = display?.video ?? t.video
            target = t
            if t.viewOnly == true, haveControl { haveControl = false; letGo() }
            if (display?.video ?? t.video) == nil { noSignal = noSignal ?? "No signal" }
            else if noSignal != nil || video == nil { noSignal = nil; if stream == nil { subscribe() } }
        case .stream(let s): if s.tid == target?.tid { stream = s; noSignal = nil }
        case .streamEnd(let r): if r.tid == target?.tid { stream = nil }
        case .control(let c):
            guard c.tid == target?.tid else { return }
            let had = haveControl
            haveControl = c.you; otherInControl = !c.you && c.holder != nil
            if had && !c.you { letGo(); if otherInControl { say("Another viewer took control") } }
        case .pasteResult(let r):
            guard r.tid == target?.tid else { return }
            typing = false
            if !r.unmappable.isEmpty { say("Could not type \(r.unmappable.prefix(8).joined(separator: " "))") }
        case .error(let e): error(e)
        default: break
        }
    }

    private func error(_ e: ErrorInfo) {
        guard phase == .connected else { refusal = e; return }
        switch e.code {
        case "unauthorized", "version": refusal = e
        case "no_signal":
            noSignal = e.message.sentence; hasPicture = false
            let gen = generation, tid = target?.tid
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.generation == gen, self.target?.tid == tid, self.stream == nil else { return }
                self.subscribe()
            }
        case "no_audio": setSound(false); say(e.message.sentence)
        case "no_display": if let t = target { chosen[t.id] = nil }; say(e.message.sentence); subscribe()
        case "layout", "too_large", "busy", "hid_unavailable", "no_control", "app_blocked", "app_approval": typing = false; say(e.message.sentence)
        default: say(e.message.sentence)
        }
    }

    private func say(_ text: String) { notice = text; noticeCount += 1 }

    // MARK: what is on show

    public func show(_ t: TargetInfo) {
        if let old = target, old.tid != t.tid || stream != nil {
            releaseControl()
            client?.send(.unsubscribe(TargetRef(tid: old.tid)))
        }
        stopSound()
        target = t; haveControl = false; otherInControl = t.controller != nil
        pointer = RemotePointer(); letGo()
        blank(); subscribe()
    }

    public func show(display d: DisplayInfo) {
        guard let t = target, d.id != display?.id else { return }
        chosen[t.id] = d.id
        blank(); subscribe()
    }

    private func blank() {
        stream = nil; hasPicture = false; noSignal = nil
        let p = pipe
        client?.queue.async { p?.blank() }
    }

    private func subscribe() {
        guard let t = target else { return }
        if asksForQuality, quality != .automatic { client?.send(.viewQuality(quality.request(tid: t.tid))) }
        client?.send(.subscribe(Subscribe(tid: t.tid, codecs: [.hevc, .h264], display: chosen[t.id])))
    }

    public func setQuality(_ q: PictureChoice) {
        quality = q
        if asksForQuality, let t = target { client?.send(.viewQuality(q.request(tid: t.tid))) }
    }

    private func stopSound() {
        if soundOn, let t = target { client?.send(.audioUnsubscribe(TargetRef(tid: t.tid))) }
        soundOn = false
        let p = pipe
        client?.queue.async { p?.player?.stop(); p?.player = nil; p?.audioStream = nil }
    }

    public func setSound(_ on: Bool) {
        wantsSound = on
        stopSound()
        guard on, let t = target, t.audio, let client, let pipe else { return }
        let player = AudioPlayer()
        do { try prepareSound(); try player.start() } catch { soundOn = false; say("Cannot play sound on this device"); return }
        soundOn = true
        client.queue.async { pipe.player = player }
        client.send(.audioSubscribe(TargetRef(tid: t.tid)))
    }

    public func wake() { if let t = target, t.wake == true, !viewOnly { client?.send(.power(PowerAction(tid: t.tid, action: "wake"))) } }

    // MARK: control

    /// - Parameter force: take it from another viewer; the person was asked.
    public func takeControl(force: Bool = false) {
        guard canControl, let t = target else { return }
        client?.send(.controlRequest(ControlRequest(tid: t.tid, force: force)))
    }

    public func releaseControl() {
        guard haveControl, let t = target else { return }
        client?.send(.releaseAll, tid: t.tid)
        client?.send(.controlRelease(TargetRef(tid: t.tid)))
        haveControl = false; letGo()
    }

    /// Nothing is held down any more, as the server sees it.
    private func letGo() { keyboard.reset(); modifiers.clear(); pointer.released(); scroll.reset() }

    private func send(_ e: [InputEvent]) {
        guard haveControl, let t = target else { return }
        for x in e { client?.send(x, tid: t.tid) }
    }

    /// Keys and buttons held here are let go of there: this device's picture has lost the keyboard.
    public func releaseKeys() { guard haveControl else { return }; send([.releaseAll]); letGo() }

    // MARK: pointer

    public func movePointer(to p: CGPoint) { guard haveControl else { return }; send([pointer.move(to: p)]) }
    public func movePointer(by d: CGSize, picture: CGSize) { guard haveControl else { return }; send([pointer.move(by: d, picture: picture)]) }
    public func hold(buttons: UInt8) { guard haveControl else { return }; if let e = pointer.hold(buttons) { send([e]) } }
    /// Click where the pointer is, with the modifiers chosen over the keyboard.
    public func click(_ button: UInt8 = RemotePointer.left, count: Int = 1) {
        guard haveControl else { return }
        let held = modifiers.held
        var e = held.map { InputEvent.keyDown(usage: $0.rawValue) }
        for _ in 0..<count { e += pointer.click(button) }
        send(e + held.reversed().map { .keyUp(usage: $0.rawValue) })
        modifiers.used()
    }
    public func scroll(by d: CGSize) { guard haveControl else { return }; if let e = scroll.add(d) { send([e]) } }

    // MARK: keyboard

    public func tap(modifier: ModifierKey) { if haveControl { modifiers.tap(modifier) } }

    public func press(_ key: SpecialKey) { press(usage: key.rawValue, holding: modifiers.held) }
    /// A key combination, such as Command-Tab, which iOS would keep for itself.
    public func press(usage: UInt16, holding: [ModifierKey]) {
        guard haveControl else { return }
        send(Typing.press(usage, holding: holding)); modifiers.used()
    }

    /// Text from the on-screen keyboard, a dictation or a paste.
    public func type(_ text: String) {
        guard haveControl, let t = target, !text.isEmpty else { return }
        let text = Typing.plain(text)
        if text.count == 1, let e = Typing.press(text.first!, holding: modifiers.held, characters: characters) { send(e); modifiers.used(); return }
        if let e = Typing.keys(for: text, characters: characters) { send(e); return }
        typing = true
        client?.send(.paste(Paste(tid: t.tid, text: text, dryRun: false)))
    }
    public func stopTyping() { if typing, let t = target { client?.send(.pasteCancel(TargetRef(tid: t.tid))) } }

    public func keyDown(_ usage: UInt16, text: String, base: String) {
        guard haveControl else { return }
        send(keyboard.press(usage, text: text, base: base, characters: characters))
    }
    public func keyUp(_ usage: UInt16) { guard haveControl else { return }; send(keyboard.release(usage)) }
}

extension String {
    /// The server's messages are fragments: "no such display" becomes "No such display."
    var sentence: String {
        guard let first else { return self }
        let s = first.uppercased() + dropFirst()
        return s.hasSuffix(".") || s.hasSuffix("?") || s.hasSuffix("!") ? s : s + "."
    }
}

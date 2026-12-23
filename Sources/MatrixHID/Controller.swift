import Foundation
import MatrixProtocol

/// A byte pipe to the HID bridge microcontroller (a serial port, or a simulator in tests).
public protocol HIDLink: AnyObject {
    func write(_ data: Data)
    /// Bytes received from the device. Set by the controller; may be called from any thread.
    var onBytes: ((Data) -> Void)? { get set }
    /// How often the controller sends a heartbeat (seconds). A real bridge needs them often: its
    /// firmware lets go of every key when they stop. A link with no watchdog of its own can ask for fewer.
    var heartbeatInterval: TimeInterval { get }
}

extension HIDLink {
    public var heartbeatInterval: TimeInterval { 0.25 }
}

/// Turns input events and typing plans into serial frames, respecting the device's report queue.
/// All methods must be called on `queue`; callbacks are delivered on it.
public final class HIDController {
    private let link: HIDLink
    private let queue: DispatchQueue
    private var decoder = UARTStreamDecoder()
    private var seq: UInt8 = 0
    private var unacked = [UInt8: UInt64]()             // report frames sent and not yet ACKed or NAKed, with send time (ns)
    /// Upper bound on queued reports while the device is busy. Beyond it, pointer motion is discarded first.
    public var maxQueued = 512
    private var credits = 0
    private var lastSend = DispatchTime(uptimeNanoseconds: 0)
    private var lastHeard = DispatchTime(uptimeNanoseconds: 0)
    private var outgoing = [(type: UARTType, payload: Data)]()
    private var typing = [Data]()
    private var typingTotal = 0
    private var typingInterval: TimeInterval = 0.008
    private var typingTimerArmed = false
    private var typingDone: ((_ sentReports: Int, _ cancelled: Bool) -> Void)?
    private var keyboard = KeyboardState()
    private var buttons: UInt8 = 0
    private var lastAbs: (x: UInt16, y: UInt16)?
    private var relativeMode = false
    private var wheel = WheelAccumulator()
    private var heartbeat: DispatchSourceTimer?

    public private(set) var ready = false
    public private(set) var leds: UInt8 = 0
    public private(set) var naks = 0
    public var onReadyChanged: ((Bool) -> Void)?
    public var onLeds: ((UInt8) -> Void)?
    /// Data from the target-side daemon (vendor HID interface).
    public var onVendorData: ((Data) -> Void)?
    public var isTyping: Bool { typingDone != nil }

    public init(link: HIDLink, queue: DispatchQueue) {
        self.link = link; self.queue = queue
        // Always hop: links may call back from their own thread, or synchronously from inside `write`.
        link.onBytes = { [weak self] bytes in queue.async { self?.received(bytes) } }
    }

    /// - Parameter heartbeatInterval: nil for what the link asks for (`HIDLink.heartbeatInterval`).
    public func start(heartbeatInterval: TimeInterval? = nil) {
        let heartbeatInterval = heartbeatInterval ?? link.heartbeatInterval
        sendNow(.getInfo)
        let t = DispatchSource.makeTimerSource(queue: queue)
        // A little leeway lets the system fold these wake-ups in with others.
        t.schedule(deadline: .now(), repeating: heartbeatInterval, leeway: .milliseconds(Int(heartbeatInterval * 100)))
        t.setEventHandler { [weak self] in self?.beat(timeout: heartbeatInterval * 6) }
        heartbeat = t; t.resume()
    }

    public func stop() { heartbeat?.cancel(); heartbeat = nil; link.onBytes = nil }

    private func beat(timeout: TimeInterval) {
        sendNow(.heartbeat)
        let silent = Double(DispatchTime.now().uptimeNanoseconds - lastHeard.uptimeNanoseconds) / 1e9
        if ready && silent > timeout { becameUnavailable() }
    }

    /// The bridge stopped answering or the target is not listening. Forget everything pending:
    /// input replayed minutes later, when it comes back, would land somewhere unintended.
    private func becameUnavailable() {
        ready = false; credits = 0
        outgoing.removeAll(); unacked.removeAll(); vendorQueue.removeAll()
        keyboard.releaseAll(); buttons = 0
        finishTyping(cancelled: true)
        onReadyChanged?(false)
    }

    // MARK: input

    public func handle(_ event: InputEvent) {
        // Input for a bridge that is not connected to a listening target is dropped, not saved up.
        guard ready else { return }
        switch event {
        case .keyDown(let u), .keyChar(let u, _, _, _): if keyboard.press(u) { enqueue(.keyboard, keyboard.report) }
        case .keyUp(let u): if keyboard.release(u) { enqueue(.keyboard, keyboard.report) }
        case .mouseAbs(let x, let y):
            relativeMode = false; lastAbs = (x, y)
            enqueue(.mouseAbs, MouseReport.absolute(buttons: buttons, x: x, y: y), coalesce: true)
        case .mouseRel(let dx, let dy):
            relativeMode = true
            // One event may not turn into an arbitrarily long burst of reports.
            let cx = max(-1016, min(1016, Int(dx))), cy = max(-1016, min(1016, Int(dy)))
            for r in MouseReport.relative(buttons: buttons, dx: cx, dy: cy) { enqueue(.mouseRel, r) }
        case .mouseButtons(let mask):
            buttons = mask; pointerReport(wheel: 0, pan: 0)
        case .wheel(let dy, let dx):
            let w = wheel.add(dy: Int(dy), dx: Int(dx))
            if w.wheel != 0 || w.pan != 0 { pointerReport(wheel: w.wheel, pan: w.pan) }
        case .consumer(let usage, let down):
            let u = down ? usage : 0
            enqueue(.consumer, Data([UInt8(u & 0xff), UInt8(u >> 8)]))
        case .releaseAll: releaseAll()
        }
    }

    private func pointerReport(wheel: Int8, pan: Int8) {
        if !relativeMode, let p = lastAbs {
            enqueue(.mouseAbs, MouseReport.absolute(buttons: buttons, x: p.x, y: p.y, wheel: wheel, pan: pan))
        } else {
            enqueue(.mouseRel, MouseReport.relative(buttons: buttons, dx: 0, dy: 0, wheel: wheel, pan: pan)[0])
        }
    }

    /// Drop everything queued, cancel typing and tell the device to release all keys and buttons.
    public func releaseAll() {
        keyboard.releaseAll(); buttons = 0
        outgoing.removeAll()
        finishTyping(cancelled: true)
        sendNow(.releaseAll)
    }

    // MARK: typing

    /// Type a plan's reports one at a time, `interval` apart. Only one plan can run at once.
    /// - Returns: false if another plan is still running or the bridge is not ready; nothing is typed later in that case.
    @discardableResult
    public func type(_ plan: TypingPlan, interval: TimeInterval = 0.008, completion: @escaping (_ sentReports: Int, _ cancelled: Bool) -> Void) -> Bool {
        guard typingDone == nil, ready else { return false }
        typing = plan.reports; typingTotal = typing.count; typingInterval = interval; typingDone = completion
        if typing.isEmpty { finishTyping(cancelled: false) } else { pump() }
        return true
    }

    public func cancelTyping() {
        guard typingDone != nil else { return }
        let hadKeyDown = typing.count % 2 == 1          // a press went out without its release
        finishTyping(cancelled: true)
        if hadKeyDown { enqueue(.keyboard, keyboard.report) }
    }

    private func finishTyping(cancelled: Bool) {
        guard let done = typingDone else { return }
        let sent = typingTotal - typing.count
        typing.removeAll(); typingDone = nil
        done(sent, cancelled)
    }

    // MARK: sending

    private func enqueue(_ type: UARTType, _ payload: Data, coalesce: Bool = false) {
        // A newer absolute position replaces a queued one that has not been sent yet, if nothing else changed.
        if coalesce, let last = outgoing.last, last.type == .mouseAbs, last.payload[0] == payload[0], last.payload[5] == 0, last.payload[6] == 0 {
            outgoing[outgoing.count - 1].payload = payload
        } else {
            if outgoing.count >= maxQueued {
                // The device is not keeping up. Motion is the least harmful thing to lose.
                let victim = outgoing.firstIndex { $0.type == .mouseRel || $0.type == .mouseAbs } ?? 0
                outgoing.remove(at: victim)
            }
            outgoing.append((type, payload))
        }
        pump()
    }

    private func pump() {
        while credits > 0, !outgoing.isEmpty {
            let f = outgoing.removeFirst()
            credits -= 1; sendNow(f.type, f.payload, report: true)
        }
        guard outgoing.isEmpty, credits > 0, !typing.isEmpty, !typingTimerArmed else { return }
        credits -= 1
        sendNow(.keyboard, typing.removeFirst(), report: true)
        if typing.isEmpty { finishTyping(cancelled: false); return }
        typingTimerArmed = true
        queue.asyncAfter(deadline: .now() + typingInterval) { [weak self] in
            guard let self else { return }
            self.typingTimerArmed = false; self.pump()
        }
    }

    private func sendNow(_ type: UARTType, _ payload: Data = Data(), report: Bool = false) {
        seq &+= 1
        if report { unacked[seq] = DispatchTime.now().uptimeNanoseconds }
        lastSend = .now()
        link.write(UARTFrame(type: type, seq: seq, payload: payload).wire())
    }

    // MARK: receiving

    private func received(_ bytes: Data) {
        for f in decoder.feed(bytes) {
            lastHeard = .now()
            guard let type = UARTType(rawValue: f.type) else { continue }
            switch type {
            case .ack, .credit:
                guard let free = f.payload.first else { break }
                if type == .ack { unacked[f.seq] = nil }
                // The stream is ordered, so every frame still unacknowledged was sent after this
                // free count was taken and will use a slot of its own.
                credits = max(0, Int(free) - unacked.count)
                pump()
            case .nak:
                naks += 1
                unacked[f.seq] = nil
                if f.payload.first == UARTNakReason.queueFull.rawValue { credits = 0 }
            case .status:
                guard f.payload.count >= 4 else { break }
                let configured = f.payload[0] == 1
                if leds != f.payload[1] { leds = f.payload[1]; onLeds?(leds) }
                if configured && !ready { ready = true; onReadyChanged?(true) }
                else if !configured && ready { becameUnavailable() }
                // A report still unanswered after half a second was lost on the wire (or its reply was);
                // stop counting it, or the credit it holds would be gone for good.
                let now = DispatchTime.now().uptimeNanoseconds
                unacked = unacked.filter { now - $0.value < 500_000_000 }
                credits = configured ? max(0, Int(f.payload[3]) - unacked.count) : 0
                pump()
            case .info:
                break
            case .vendorIn:
                onVendorData?(f.payload)
            default: break
            }
        }
    }

    /// Send bytes to the target-side daemon through the vendor HID interface.
    /// Press a front-panel button on the target for `milliseconds` (line 0 is power, 1 is reset).
    public func pulse(line: UInt8, milliseconds: Int) {
        let ms = UInt16(max(1, min(10_000, milliseconds)))
        sendNow(.pulse, Data([line, UInt8(ms & 0xff), UInt8(ms >> 8)]))
    }

    /// The data is fed to the serial line a little at a time, at well under its capacity, so that
    /// heartbeats and input keep flowing; a large clipboard takes a while but never starves them.
    public func sendVendor(_ data: Data) {
        var rest = data
        while !rest.isEmpty {
            let chunk = rest.prefix(UARTFrame.maxPayload)
            vendorQueue.append(Data(chunk)); rest = rest.dropFirst(chunk.count)
        }
        if vendorQueue.count > 6000 { vendorQueue.removeFirst(vendorQueue.count - 6000) }
        pumpVendor()
    }

    private var vendorQueue = [Data]()
    private var vendorTimerArmed = false
    /// Frames of daemon data per 50 ms: about 5 kB/s of a 115200 baud line's 11.5 kB/s.
    public var vendorFramesPerTick = 4
    public var vendorBacklog: Int { vendorQueue.count }

    private func pumpVendor() {
        guard !vendorTimerArmed, !vendorQueue.isEmpty else { return }
        for _ in 0..<min(vendorFramesPerTick, vendorQueue.count) { sendNow(.vendorOut, vendorQueue.removeFirst()) }
        guard !vendorQueue.isEmpty else { return }
        vendorTimerArmed = true
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.vendorTimerArmed = false; self.pumpVendor()
        }
    }
}

/// In-process model of the bridge firmware, for tests and for targets without real hardware.
/// It mirrors firmware/core: a bounded report queue, ACK with free slots, NAK when full, status on heartbeat.
public final class SimulatedBridge: HIDLink {
    public struct Report: Equatable { public let type: UARTType; public let payload: Data }
    public var onBytes: ((Data) -> Void)?
    public let queueSize: Int
    /// When true, queued reports are "sent to the host" immediately. Otherwise call `drain`.
    public var autoDrain: Bool
    public private(set) var queued = [Report]()
    /// Reports delivered to the (imaginary) target, in order.
    public private(set) var delivered = [Report]()
    public private(set) var leds: UInt8 = 0
    /// Front-panel pulses requested, in order: (line, milliseconds).
    public private(set) var pulses = [(line: UInt8, milliseconds: Int)]()
    public var usbConfigured = true
    /// Called with each report as it is delivered to the (imaginary) target, outside the lock.
    public var onDeliver: ((Report) -> Void)?
    /// Keep delivered reports for `deliveredSnapshot`. Off for long-running use, where they would pile up.
    public var recordsDelivered = true
    private var decoder = UARTStreamDecoder()
    private let lock = NSLock()
    private var advertised = 0                 // free count the host last heard
    private var absSeen = false, absButtons: UInt8 = 0, absPosition = Data(count: 4), consumerDown = false

    public init(queueSize: Int = 16, autoDrain: Bool = true) { self.queueSize = queueSize; self.autoDrain = autoDrain }

    public func write(_ data: Data) {
        for f in decoder.feed(data) { handle(f) }
    }

    private func reply(_ type: UARTType, seq: UInt8, _ payload: [UInt8]) {
        if type == .ack || type == .credit { advertised = Int(payload[0]) }
        if type == .status { advertised = Int(payload[3]) }
        onBytes?(UARTFrame(type: type, seq: seq, payload: Data(payload)).wire())
    }

    private var free: UInt8 { UInt8(queueSize - queued.count) }

    private func handle(_ f: UARTFrame) {
        guard let type = UARTType(rawValue: f.type) else { reply(.nak, seq: f.seq, [UARTNakReason.unknownType.rawValue]); return }
        let expected: [UARTType: Int] = [.keyboard: 7, .mouseAbs: 7, .mouseRel: 5, .consumer: 2]
        switch type {
        case .keyboard, .mouseAbs, .mouseRel, .consumer:
            guard f.payload.count == expected[type] else { reply(.nak, seq: f.seq, [UARTNakReason.badLength.rawValue]); return }
            guard queued.count < queueSize else { reply(.nak, seq: f.seq, [UARTNakReason.queueFull.rawValue]); return }
            push(Report(type: type, payload: f.payload))
            if autoDrain { drain() }
            reply(.ack, seq: f.seq, [free])
        case .heartbeat:
            reply(.status, seq: f.seq, [usbConfigured ? 1 : 0, leds, 0, free])
        case .getInfo:
            reply(.info, seq: f.seq, [1, 0, 1, UInt8(queueSize)])
        case .releaseAll:
            // Drop everything pending and queue the reports that put the target back to "nothing held".
            lock.lock(); queued.removeAll(); lock.unlock()
            push(Report(type: .keyboard, payload: Data(count: 7)))
            push(Report(type: .mouseRel, payload: Data(count: 5)))
            if absSeen && absButtons != 0 { push(Report(type: .mouseAbs, payload: Data([0]) + absPosition + Data([0, 0]))) }
            if consumerDown { push(Report(type: .consumer, payload: Data(count: 2))) }
            if autoDrain { drain() }
            reply(.ack, seq: f.seq, [free])
        case .vendorOut:
            lock.lock(); delivered.append(Report(type: .vendorOut, payload: f.payload)); lock.unlock()
        case .pulse:
            let ms = f.payload.count == 3 ? Int(f.payload[1]) | Int(f.payload[2]) << 8 : 0
            guard f.payload.count == 3, f.payload[0] < 2, ms >= 1, ms <= 10_000 else { reply(.nak, seq: f.seq, [UARTNakReason.badLength.rawValue]); return }
            lock.lock(); pulses.append((f.payload[0], ms)); lock.unlock()
            reply(.ack, seq: f.seq, [free])
        default:
            reply(.nak, seq: f.seq, [UARTNakReason.unknownType.rawValue])
        }
    }

    private func push(_ r: Report) {
        lock.lock(); queued.append(r); lock.unlock()
        switch r.type {
        case .mouseAbs: absSeen = true; absButtons = r.payload[0]; absPosition = Data(r.payload[1...4])
        case .consumer: consumerDown = r.payload[0] | r.payload[1] != 0
        default: break
        }
    }

    /// Deliver up to `count` queued reports to the target, as USB polls would.
    public func drain(_ count: Int = .max) {
        lock.lock()
        let n = min(count, queued.count)
        let batch = Array(queued.prefix(n))
        if recordsDelivered { delivered.append(contentsOf: batch) }
        queued.removeFirst(n)
        lock.unlock()
        if let onDeliver { batch.forEach(onDeliver) }
        // The host believes the queue is full; tell it a slot opened instead of making it wait for a heartbeat.
        if n > 0 && advertised == 0 { reply(.credit, seq: 0, [free]) }
    }

    /// Thread-safe snapshot of the pulses requested.
    public func pulsesSnapshot() -> [(line: UInt8, milliseconds: Int)] { lock.lock(); defer { lock.unlock() }; return pulses }

    /// Thread-safe snapshot of delivered reports.
    public func deliveredSnapshot() -> [Report] { lock.lock(); defer { lock.unlock() }; return delivered }

    /// Simulate the target changing LED state (for example Caps Lock).
    public func setLeds(_ value: UInt8) { leds = value; reply(.status, seq: 0, [usbConfigured ? 1 : 0, leds, 0, free]) }

    /// Simulate data arriving from the target-side daemon.
    public func vendorInput(_ data: Data) { reply(.vendorIn, seq: 0, Array(data)) }

    /// Text the delivered keyboard reports would produce on a US-layout target (for assertions).
    public func typedText(layout: KeyboardLayout = Layouts.us) -> String {
        var reverse = [Chord: Character]()
        for (c, chords) in layout.direct where chords.count == 1 { reverse[chords[0]] = c }
        var out = ""
        for r in deliveredSnapshot() where r.type == .keyboard && r.payload[1] != 0 {
            if let c = reverse[Chord(r.payload[1], Modifiers(rawValue: r.payload[0]))] { out.append(c) }
        }
        return out
    }
}

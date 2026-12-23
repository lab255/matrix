import Foundation

/// How long a path has been clear, all told. Real paths have hiccups: one late frame on Wi-Fi says
/// little, so it costs some of the time counted and not all of it. (It used to start the count
/// again, and a stream that had been reduced once then stayed reduced for as long as it ran.)
struct ClearClock: Sendable {
    private(set) var micros: UInt64 = 0
    private var last: UInt64?

    enum Path { case clear, busy, congested }
    mutating func tick(_ path: Path, now: UInt64) {
        let passed = last.map { now > $0 ? now - $0 : 0 } ?? 0
        last = now
        switch path {
        case .clear: micros += passed
        case .busy: micros = micros > passed ? micros - passed : 0
        // A second for each look that finds it so: one spike costs little, and trouble that lasts takes it all.
        case .congested: micros = micros > 1_000_000 ? micros - 1_000_000 : 0
        }
    }
    mutating func reset() { micros = 0 }
}

/// Chooses an encoder's bitrate from how well its slowest viewer keeps up.
///
/// The signal is the viewer's delay: how long the oldest frame it has not yet acknowledged has
/// been in flight. Delay that stays high means the path cannot carry the stream. The bitrate is
/// then set just under the rate the viewer is actually receiving at, which converges in one step
/// instead of hunting downwards.
///
/// Once the path is clear again the bitrate goes back up: quickly to about where the trouble
/// began, since most trouble passes, and from there in small steps that grow while nothing goes
/// wrong. Where the path really is slow, trouble soon begins at a lower rate, and that is then
/// where the quick climb ends.
public struct BitrateController: Sendable {
    public let maximum: Int
    public let minimum: Int
    public private(set) var current: Int

    /// Delay in seconds above which the path counts as congested, and below which it counts as clear.
    public var congestedAbove = 0.12
    public var clearBelow = 0.04
    /// How long congestion must last before a cut, and the minimum time between cuts (microseconds).
    public var cutAfter: UInt64 = 300_000
    /// How long the path must be clear before each raise beyond the rate that last caused trouble.
    /// Twice that while the stream carries little: such a raise is a guess, though a cheap one.
    public var raiseAfter: UInt64 = 3_000_000
    /// The same below that rate, and before the first raise after a cut. That first wait doubles, up to
    /// `longestSettle`, each time trouble comes back, so that a path which stays slow is left in peace.
    public var recoverAfter: UInt64 = 1_500_000
    public var settleAfter: UInt64 = 4_000_000
    public var longestSettle: UInt64 = 20_000_000
    /// The same while still ramping up at the start, before any congestion has been seen.
    public var rampAfter: UInt64 = 400_000
    /// Fraction of the measured delivery rate to aim for, leaving room for the queue to drain.
    public var headroom = 0.8

    private var congestedSince: UInt64?
    private var clear = ClearClock()
    private var lastCut: UInt64?
    private var delayAtLastCut: Double?
    private var lastCutWasMeasured = false
    /// The bitrate at which trouble last began; nil if there has been none.
    private var troubleAt: Int?
    private var raisedSinceCut = true, stepsBeyond = 0
    /// Spells of trouble, each soon after the one before.
    private var relapses = 0
    /// True until the first congestion: the path's capacity is unknown, so climb quickly.
    public private(set) var ramping = true

    /// - Parameter start: where to begin. Starting below the maximum keeps the first seconds on
    ///   a slow path usable; on a fast path the ramp reaches the maximum within about a second.
    /// - Parameter ramping: false when the path's capacity is already known (for example when an
    ///   encoder is being replaced mid-stream), so the fast initial climb is skipped.
    public init(maximum: Int, minimum: Int = 1_000_000, start: Int = 6_000_000, ramping: Bool = true) {
        self.maximum = max(maximum, 1); self.minimum = min(minimum, self.maximum)
        current = min(self.maximum, max(self.minimum, start))
        self.ramping = ramping
    }

    /// - Parameters:
    ///   - delay: queueing delay of the slowest viewer that is being sent frames, in seconds.
    ///   - deliveryRate: bits per second that viewer has been receiving lately, if known.
    ///   - dropped: a viewer had to be paused since the last update because it fell too far behind.
    ///   - loaded: the encoder is actually producing close to the current bitrate. A quiet path
    ///     proves little about capacity, so without load the bitrate is raised more slowly.
    /// - Returns: the new bitrate when it changes.
    public mutating func update(delay: Double, deliveryRate: Double? = nil, dropped: Bool = false, loaded: Bool = true, nowMicros now: UInt64) -> Int? {
        if delay > congestedAbove || dropped {
            clear.tick(.congested, now: now)
            if congestedSince == nil { congestedSince = now }
            // A paused viewer is proof enough; otherwise wait for the delay to persist.
            let persisted = dropped || now - congestedSince! >= cutAfter
            if persisted { ramping = false }
            let spaced = lastCut.map { now - $0 >= cutAfter } ?? true
            guard persisted, spaced, current > minimum else { return nil }
            // A viewer paused shortly after a cut is still paying for the overload that caused the cut;
            // it says nothing against the new bitrate, so do not cut again on its account.
            // That only holds when the cut was to a measured rate; a blind cut may simply not have gone far enough.
            if dropped, delay <= congestedAbove, lastCutWasMeasured, let last = lastCut, now - last < 2_500_000 { return nil }
            // After a cut the queue needs time to drain. Cut again only if it is not shrinking.
            if !dropped, let before = delayAtLastCut, delay < before * 0.9 { delayAtLastCut = delay; lastCut = now; return nil }
            let cutBefore = lastCut
            lastCut = now; congestedSince = now; delayAtLastCut = delay
            var target = Double(current) * (dropped ? 0.5 : 0.7)
            // The delivery rate only shows what the path can carry if the stream was pushing against it.
            // A quiet stream's rate is just what little it sent; cutting to that would take minutes to undo.
            lastCutWasMeasured = false
            if loaded, let rate = deliveryRate, rate > 0 { target = min(Double(current) * 0.9, rate * headroom); lastCutWasMeasured = true }
            // Several cuts in a row are one spell of trouble, which began at the first.
            if raisedSinceCut {
                troubleAt = current; raisedSinceCut = false
                relapses = cutBefore.map { now - $0 < 60_000_000 } ?? false ? relapses + 1 : 0
            }
            stepsBeyond = 0
            clear.reset()
            current = max(minimum, Int(target.rounded()))
            return current
        }
        congestedSince = nil; delayAtLastCut = nil
        clear.tick(delay < clearBelow ? .clear : .busy, now: now)
        guard delay < clearBelow, current < maximum else { return nil }
        let recovering = troubleAt.map { Double(current) < Double($0) * 0.9 } ?? false
        let wait = !raisedSinceCut ? min(longestSettle, settleAfter << UInt64(min(relapses, 8))) : recovering ? recoverAfter : (ramping ? rampAfter * (loaded ? 1 : 5) : raiseAfter * (loaded ? 1 : 2))
        guard clear.micros >= wait else { return nil }
        clear.reset()
        raisedSinceCut = true
        var next = Double(current) * 1.6
        if recovering { next = min(Double(current) * 1.4, Double(troubleAt!) * 0.9) }
        else if !ramping { next = Double(current) * [1.15, 1.35, 1.6, 2][min(stepsBeyond, 3)]; stepsBeyond += 1 }
        current = min(maximum, max(current + 1, Int(next.rounded())))
        return current
    }
}

/// What one viewer asked for (`view.quality`), and so what sets one encoder apart from another of
/// the same codec: viewers who want the same share one.
struct StreamQuality: Hashable, Sendable {
    /// The largest picture wanted; nil for the display's own size.
    var width: Int?, height: Int?
    /// The most bits per second; nil for the server's own limit.
    var bitrate: Int?
    /// Keep the size when the path is slow, and give up frames instead.
    var fixedSize = false
    static let automatic = StreamQuality()
    var key: String { self == .automatic ? "" : "@\(width ?? 0)x\(height ?? 0),\(bitrate ?? 0)\(fixedSize ? ",fixed" : "")" }
}

/// The sizes a picture can be sent at: what the viewer wants, and smaller ones for slow paths.
enum PictureSize {
    /// Shares of the width and height. Each step takes the picture's keyframes and its bitrate
    /// down by about half.
    static let steps = [1.0, 0.75, 0.5, 0.35]

    static func size(of source: (width: Int, height: Int), _ quality: StreamQuality, step: Int) -> (width: Int, height: Int) {
        var share = 1.0
        if let w = quality.width { share = min(share, Double(w) / Double(max(1, source.width))) }
        if let h = quality.height { share = min(share, Double(h) / Double(max(1, source.height))) }
        share *= steps[min(max(step, 0), steps.count - 1)]
        // Encoders want even dimensions.
        return (max(2, Int((Double(source.width) * share).rounded()) & ~1), max(2, Int((Double(source.height) * share).rounded()) & ~1))
    }

    /// The bitrate each usable step needs to look right, given what 1920×1080 needs. A picture of
    /// twice the area needs less than twice the bits.
    static func needs(of source: (width: Int, height: Int), _ quality: StreamQuality, fullHD: Int) -> [Int] {
        var out = [Int]()
        for i in steps.indices {
            let s = size(of: source, quality, step: i)
            // Smaller than this nothing on a screen can be read.
            if i > 0, quality.fixedSize || s.width < (i == 3 ? 640 : 320) { break }
            out.append(Int(Double(fullHD) * pow(Double(s.width * s.height) / 2_073_600, 0.75)))
        }
        return out
    }
}

/// Chooses the size a picture is sent at, from the bitrate its path allows.
struct ResolutionController: Sendable {
    /// Index into `PictureSize.steps`.
    private(set) var step = 0
    private var lowSince: UInt64?
    private var clear = ClearClock()
    private var raisedAt: UInt64?
    /// How long to wait before a larger size, once one has not held; 0 for the usual time.
    private var backoff: UInt64 = 0
    static let longestWait: UInt64 = 120_000_000

    /// - Parameters:
    ///   - limit: the bitrate the path allows now, and `settled` whether that is known yet.
    ///   - needs: the bitrate each step needs (`PictureSize.needs`).
    ///   - pausing: viewers keep falling behind and being paused. Each pause ends with a keyframe, and
    ///     on a slow path a large one is enough to cause the next pause, so that loop is broken at once.
    ///   - lowAfter, clearAfter: how long the limit has to be too low, and the path clear, before a change.
    /// - Returns: the new step when it changes.
    mutating func update(limit: Int, settled: Bool, needs: [Int], pausing: Bool, path: ClearClock.Path, lowAfter: UInt64, clearAfter: UInt64, now: UInt64) -> Int? {
        guard !needs.isEmpty else { return nil }
        if step >= needs.count { step = needs.count - 1; return step }        // the picture itself became smaller
        clear.tick(path, now: now)
        if let raised = raisedAt, now > raised, now - raised > 30_000_000 { raisedAt = nil; backoff = 0 }       // it held
        if settled, step < needs.count - 1, limit < needs[step] * (pausing ? 2 : 1) {
            if !pausing {
                guard let since = lowSince else { lowSince = now; return nil }
                guard now - since >= lowAfter else { return nil }
            }
            // At once to the size that fits, not one step at a time: each change costs a keyframe.
            let fits = needs.firstIndex { $0 <= limit } ?? needs.count - 1
            step = max(step + 1, fits)
            if raisedAt != nil { backoff = min(Self.longestWait, max(backoff, clearAfter) * 2) }
            raisedAt = nil; lowSince = nil; clear.reset()
            return step
        }
        lowSince = nil
        // Twice what it needs: the new size begins with a large keyframe, which on a path that only
        // just carries the picture holds up everything behind it for a second or more.
        guard step > 0, path == .clear, clear.micros >= max(backoff, clearAfter),
              let better = needs.indices.first(where: { $0 < step && needs[$0] * 2 <= limit }) else { return nil }
        step = better; raisedAt = now; clear.reset()
        return step
    }
}

/// Per-viewer record of frames sent and not yet acknowledged, giving in-flight delay and delivery rate.
struct FlightTracker {
    private struct Sent { let stream: UInt16; let seq: UInt32; let time: UInt64; let bytes: Int }
    private var sent = [Sent]()                               // oldest first
    private var samples = [(time: UInt64, bytes: Int)]()      // cumulative acknowledged bytes over time
    private var ackedBytes = 0
    /// True once the client has acknowledged anything; until then the caller falls back to its own send backlog.
    private(set) var active = false

    mutating func recordSent(stream: UInt16, seq: UInt32, bytes: Int, now: UInt64) {
        sent.append(Sent(stream: stream, seq: seq, time: now, bytes: bytes))
        if sent.count > 2000 { sent.removeFirst(sent.count - 2000) }      // a client that never acknowledges
    }

    /// Smallest send-to-acknowledge time seen lately: the path's round trip with nothing queued.
    /// Taken over the last 10 to 20 seconds, so a route that became longer is not mistaken for a queue for ever.
    var baseline: Double { min(baselineNow, baselineBefore) }
    private var baselineNow = Double.infinity, baselineBefore = Double.infinity
    private var baselineRotated: UInt64 = 0

    mutating func acknowledge(stream: UInt16, seq: UInt32, now: UInt64) {
        active = true
        var freed = 0
        sent.removeAll { s in
            guard s.stream == stream, s.seq <= seq else { return false }
            if s.seq == seq, now >= s.time { baselineNow = min(baselineNow, Double(now - s.time) / 1e6) }
            freed += s.bytes; return true
        }
        if baselineRotated == 0 { baselineRotated = now }
        if now - baselineRotated > 10_000_000, baselineNow.isFinite { baselineBefore = baselineNow; baselineNow = .infinity; baselineRotated = now }
        guard freed > 0 else { return }
        ackedBytes += freed
        samples.append((now, ackedBytes))
        while let first = samples.first, now - first.time > 1_500_000, samples.count > 2 { samples.removeFirst() }
    }

    /// Forget a stream the viewer no longer receives.
    mutating func drop(stream: UInt16) { sent.removeAll { $0.stream == stream } }

    /// Seconds the oldest unacknowledged frame has been in flight; 0 when everything is acknowledged.
    func delay(now: UInt64) -> Double {
        guard let first = sent.first, now > first.time else { return 0 }
        return Double(now - first.time) / 1e6
    }

    /// Delay beyond the path's own round trip: time spent queued somewhere on the way.
    func queueDelay(now: UInt64) -> Double {
        let d = delay(now: now)
        return baseline.isFinite ? max(0, d - baseline) : d
    }

    /// Bits per second acknowledged over roughly the last second, or nil with too little data.
    func deliveryRate(now: UInt64) -> Double? {
        // Only the most recent stretch counts: an earlier quiet spell would dilute the figure.
        let recent = samples.filter { now >= $0.time && now - $0.time <= 700_000 }
        guard let first = recent.first, let last = recent.last, recent.count >= 4, last.time - first.time >= 150_000 else { return nil }
        return Double(last.bytes - first.bytes) * 8 / (Double(last.time - first.time) / 1e6)
    }
}

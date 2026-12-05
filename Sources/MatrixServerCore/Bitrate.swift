import Foundation

/// Chooses an encoder's bitrate from how well its slowest viewer keeps up.
///
/// The signal is the viewer's delay: how long the oldest frame it has not yet acknowledged has
/// been in flight. Delay that stays high means the path cannot carry the stream. The bitrate is
/// then set just under the rate the viewer is actually receiving at, which converges in one step
/// instead of hunting downwards. Once the delay has stayed low for a while the bitrate is raised
/// again in small steps to probe for more capacity.
public struct BitrateController: Sendable {
    public let maximum: Int
    public let minimum: Int
    public private(set) var current: Int

    /// Delay in seconds above which the path counts as congested, and below which it counts as clear.
    public var congestedAbove = 0.12
    public var clearBelow = 0.04
    /// How long congestion must last before a cut, and the minimum time between cuts (microseconds).
    public var cutAfter: UInt64 = 300_000
    /// How long the path must stay clear before a raise, and between raises, once capacity is known.
    public var raiseAfter: UInt64 = 4_000_000
    /// The same while still ramping up at the start, before any congestion has been seen.
    public var rampAfter: UInt64 = 400_000
    /// Fraction of the measured delivery rate to aim for, leaving room for the queue to drain.
    public var headroom = 0.8

    private var congestedSince: UInt64?
    private var clearSince: UInt64?
    private var lastCut: UInt64?
    private var delayAtLastCut: Double?
    private var lastCutWasMeasured = false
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
    /// - Returns: the new bitrate when it changes.
    ///   - loaded: the encoder is actually producing close to the current bitrate. Without load a
    ///     quiet path proves nothing about capacity, so the bitrate is not raised.
    public mutating func update(delay: Double, deliveryRate: Double? = nil, dropped: Bool = false, loaded: Bool = true, nowMicros now: UInt64) -> Int? {
        if delay > congestedAbove || dropped {
            clearSince = nil; ramping = false
            if congestedSince == nil { congestedSince = now }
            // A paused viewer is proof enough; otherwise wait for the delay to persist.
            let persisted = dropped || now - congestedSince! >= cutAfter
            let spaced = lastCut.map { now - $0 >= cutAfter } ?? true
            guard persisted, spaced, current > minimum else { return nil }
            // A viewer paused shortly after a cut is still paying for the overload that caused the cut;
            // it says nothing against the new bitrate, so do not cut again on its account.
            // That only holds when the cut was to a measured rate; a blind cut may simply not have gone far enough.
            if dropped, delay <= congestedAbove, lastCutWasMeasured, let last = lastCut, now - last < 2_500_000 { return nil }
            // After a cut the queue needs time to drain. Cut again only if it is not shrinking.
            if !dropped, let before = delayAtLastCut, delay < before * 0.9 { delayAtLastCut = delay; lastCut = now; return nil }
            lastCut = now; congestedSince = now; delayAtLastCut = delay
            var target = Double(current) * (dropped ? 0.5 : 0.7)
            // The delivery rate only shows what the path can carry if the stream was pushing against it.
            // A quiet stream's rate is just what little it sent; cutting to that would take minutes to undo.
            lastCutWasMeasured = false
            if loaded, let rate = deliveryRate, rate > 0 { target = min(Double(current) * 0.9, rate * headroom); lastCutWasMeasured = true }
            current = max(minimum, Int(target.rounded()))
            return current
        }
        congestedSince = nil; delayAtLastCut = nil
        guard delay < clearBelow, loaded else { clearSince = nil; return nil }
        guard let since = clearSince else { clearSince = now; return nil }
        guard now - since >= (ramping ? rampAfter : raiseAfter), current < maximum else { return nil }
        clearSince = now
        current = min(maximum, Int((Double(current) * (ramping ? 1.6 : 1.15)).rounded()))
        return current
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

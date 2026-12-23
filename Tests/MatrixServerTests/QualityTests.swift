import Testing
import Foundation
import MatrixProtocol
import MatrixMedia
import CoreVideo
@testable import MatrixServerCore
import MatrixClient

/// A stream over an imaginary path: what the server's watchdog does five times a second, against a
/// queue that fills when more is sent than the path carries, with the hiccups real paths have.
private struct Path {
    var capacity: Double
    /// The share of its limit the encoder uses: a desktop where little happens uses a fraction.
    var activity: (Int) -> Double = { _ in 1 }
    /// Every so many ticks one is late for no reason (Wi-Fi); 0 for never.
    var hiccupEvery = 0
    var source = (width: 2560, height: 1440)
    var bitrate = BitrateController(maximum: 20_000_000)
    var size = ResolutionController()
    private(set) var tick = 0, queue = 0.0, changes = [(tick: Int, step: Int)](), behind = 0
    var pauses = [Int]()

    init(capacity: Double) { self.capacity = capacity }

    mutating func run(seconds: Double) {
        for _ in 0..<Int(seconds * 5) {
            tick += 1
            let now = UInt64(tick) * 200_000, limit = Double(bitrate.current)
            let sent = limit * activity(tick)
            let dropped = queue / capacity > 0.4
            if dropped { behind += 1; pauses.append(tick) } else { queue += sent * 0.2 }
            pauses.removeAll { tick - $0 > 40 }
            queue = max(0, queue - capacity * 0.2)
            let delay = queue / capacity + (hiccupEvery > 0 && tick % hiccupEvery == 0 ? (tick % (2 * hiccupEvery) == 0 ? 0.15 : 0.07) : 0)
            _ = bitrate.update(delay: delay, deliveryRate: min(sent, capacity), dropped: dropped, loaded: sent > limit * 0.6, nowMicros: now)
            let path: ClearClock.Path = delay > bitrate.congestedAbove || dropped ? .congested : delay < bitrate.clearBelow ? .clear : .busy
            let before = size.step
            if let s = size.update(limit: bitrate.current, settled: !bitrate.ramping, needs: PictureSize.needs(of: source, .automatic, fullHD: 2_800_000),
                                   pausing: pauses.count >= 2, path: path, lowAfter: 2_500_000, clearAfter: 8_000_000, now: now) {
                changes.append((tick, s)); pauses.removeAll()
                if s < before { queue += 2_000_000 / Double(1 << s) }          // the keyframe a new size begins with
            }
        }
    }
}

@Suite struct RecoveryTests {
    /// Mostly nothing happens, and every few seconds something does for a moment.
    static let desktop: @Sendable (Int) -> Double = { $0 % 25 < 3 ? 0.8 : 0.03 }

    @Test func aQuietDesktopOnAPathWithHiccupsGetsItsQualityBack() {
        var p = Path(capacity: 50_000_000)
        p.activity = Self.desktop; p.hiccupEvery = 11
        p.run(seconds: 10)
        #expect(p.size.step == 0 && p.bitrate.current == 20_000_000)
        p.capacity = 1_000_000                                       // somebody starts the microwave
        p.activity = { _ in 1 }
        p.run(seconds: 15)
        #expect(p.size.step > 0 && p.bitrate.current < 2_000_000)
        p.capacity = 50_000_000                                      // and it is done
        p.activity = Self.desktop
        p.run(seconds: 40)
        #expect(p.size.step == 0, "still at step \(p.size.step), \(p.bitrate.current) bit/s")
        p.run(seconds: 30)
        #expect(p.bitrate.current > 15_000_000)
    }

    @Test func aBusyPictureRecoversWithinSeconds() {
        var p = Path(capacity: 50_000_000)
        p.run(seconds: 5); p.capacity = 1_500_000; p.run(seconds: 15)
        #expect(p.size.step > 0)
        p.capacity = 50_000_000; p.run(seconds: 25)
        #expect(p.size.step == 0 && p.bitrate.current > 15_000_000)
    }

    @Test(arguments: [1_500_000.0, 2_500_000, 4_000_000]) func aPathThatStaysSlowIsNotTriedOverAndOver(_ capacity: Double) {
        var p = Path(capacity: capacity)
        p.hiccupEvery = 11
        p.run(seconds: 30)
        let settled = p.changes.count, behind = p.behind
        p.run(seconds: 300)
        #expect(p.changes.count - settled <= 8, "changed size \(p.changes.count - settled) times in five minutes")
        #expect(p.behind - behind < 1500 / 20, "fell behind in \(p.behind - behind) of 1500 ticks")
        #expect(Double(p.bitrate.current) > capacity * 0.4)
    }

    @Test func aQuietDesktopOnASlowPathIsNotDisturbedMuch() {
        // While little is sent the limit creeps up on trust, and the next burst shows it was too high.
        var p = Path(capacity: 2_500_000)
        p.activity = Self.desktop
        p.run(seconds: 30)
        let changes = p.changes.count, behind = p.behind
        p.run(seconds: 300)
        #expect(p.changes.count - changes <= 12, "changed size \(p.changes.count - changes) times in five minutes")
        #expect(p.behind - behind < 1500 / 20, "fell behind in \(p.behind - behind) of 1500 ticks")
    }

    @Test func theSizeFollowsWhatThePathCarries() {
        let needs = PictureSize.needs(of: (2560, 1440), .automatic, fullHD: 2_800_000)
        #expect(needs.count == 4 && needs == needs.sorted(by: >) && needs[1] == 2_800_000)      // three quarters of it is 1920×1080
        func step(for limit: Int) -> Int {
            var c = ResolutionController(), now: UInt64 = 0
            for _ in 0..<30 { now += 200_000; _ = c.update(limit: limit, settled: true, needs: needs, pausing: false, path: .clear, lowAfter: 2_500_000, clearAfter: 8_000_000, now: now) }
            return c.step
        }
        #expect(step(for: 20_000_000) == 0 && step(for: 4_000_000) == 1 && step(for: 1_600_000) == 2 && step(for: 1_000_000) == 3)
    }

    @Test func sizesFitWhatWasAskedFor() {
        let source = (width: 2560, height: 1440)
        #expect(PictureSize.size(of: source, StreamQuality(height: 720), step: 0) == (1280, 720))
        #expect(PictureSize.size(of: source, StreamQuality(width: 1000, height: 1000), step: 0) == (1000, 562))
        #expect(PictureSize.size(of: source, StreamQuality(height: 4000), step: 0) == source)              // never larger
        #expect(PictureSize.needs(of: source, StreamQuality(fixedSize: true), fullHD: 2_800_000).count == 1)
        #expect(PictureSize.needs(of: (640, 360), .automatic, fullHD: 2_800_000).count == 3)               // nothing unreadable
    }
}

/// A display whose resolution can be set, without there being one.
private final class FakeModes: DisplayModeSwitching, @unchecked Sendable {
    let own = DisplayMode(width: 640, height: 360)
    private let lock = NSLock(); private var now: DisplayMode, _asked = [DisplayMode?]()
    init() { now = own }
    var asked: [DisplayMode?] { lock.lock(); defer { lock.unlock() }; return _asked }
    func modes() -> [DisplayMode] { [own, DisplayMode(width: 480, height: 360), DisplayMode(width: 400, height: 300, hidpi: true)] }
    func current() -> DisplayMode? { lock.lock(); defer { lock.unlock() }; return now }
    func set(_ mode: DisplayMode?) { lock.lock(); now = mode ?? own; _asked.append(mode); lock.unlock() }
}

@Suite(.serialized) struct ViewerQualityTests {
    private func watch(_ h: Harness, _ name: String, quality: ViewQuality? = nil) async -> (MatrixClient, Seen) {
        let (c, seen) = h.client(name, token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        if let quality { c.send(.viewQuality(quality)) }
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.hevc])))
        #expect(await waitUntil { seen.frames.count >= 5 })
        return (c, seen)
    }

    @Test func eachViewerGetsTheSizeItAskedFor() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let (a, seenA) = await watch(h, "a")
        let (b, seenB) = await watch(h, "b", quality: ViewQuality(tid: 1, height: 180))
        #expect(seenA.first(welcome)?.supports(ViewQuality.feature) == true)
        #expect(seenA.last(stream)?.width == 640 && seenB.last(stream)?.width == 320)
        #expect(seenB.last(stream)?.reduced == nil)                  // it is what was asked for
        let before = seenA.control.compactMap(stream).count

        // Changed while watching; back to automatic is the stream the other one has.
        b.send(.viewQuality(ViewQuality(tid: 1, height: 270, bitrate: 1_000_000)))
        #expect(await waitUntil { seenB.last(stream)?.height == 270 })
        let s = UInt16(try #require(seenB.last(stream)).stream)
        #expect(await waitUntil { seenB.frames.contains { $0.stream == s && $0.isKeyframe } })
        b.send(.viewQuality(ViewQuality(tid: 1)))
        #expect(await waitUntil { seenB.last(stream)?.stream == seenA.last(stream)?.stream })
        #expect(seenA.control.compactMap(stream).count == before)     // nobody else noticed
        withExtendedLifetime((a, b)) {}
    }

    @Test func sayingItAgainTriesTheFullSizeAtOnce() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.configure { $0.downscaleBelow = 1_000_000_000; $0.downscaleAfter = 300_000; $0.fullSizeProbeAfter = 600_000_000 }
        let (c, seen) = await watch(h, "c")
        c.acknowledgesFrames = false
        #expect(await waitUntil(10) { seen.last(stream)?.reduced == true })
        c.acknowledgesFrames = true
        h.server.configure { $0.downscaleBelow = 2_800_000 }
        try await Task.sleep(nanoseconds: 500_000_000)
        c.send(.viewQuality(ViewQuality(tid: 1)))
        #expect(await waitUntil { seen.last(stream)?.width == 640 && seen.last(stream)?.reduced == nil })
    }

    @Test func aViewerThatKeepsUpAgainSharesTheStreamAgain() async throws {
        let h = try Harness(); defer { h.tearDown() }
        h.server.configure { $0.isolateAfter = 300_000; $0.rejoinAfter = 1_000_000 }
        let (a, seenA) = await watch(h, "a"); let (b, seenB) = await watch(h, "b")
        b.acknowledgesFrames = false
        #expect(await waitUntil(10) { seenB.last(stream)?.stream != seenA.last(stream)?.stream }, "never got a stream of its own")
        b.acknowledgesFrames = true
        #expect(await waitUntil(25) { seenB.last(stream)?.stream == seenA.last(stream)?.stream }, "never went back to the shared stream")
        let s = UInt16(try #require(seenA.last(stream)).stream)
        let n = seenB.frames.filter { $0.stream == s }.count
        #expect(await waitUntil { seenB.frames.filter { $0.stream == s }.count > n + 5 })
        withExtendedLifetime((a, b)) {}
    }

    @Test func theControllerSetsTheDisplaysResolutionAndItGoesBackAfterwards() async throws {
        let modes = FakeModes()
        let h = try Harness(source: { _ in let m = modes.current()!; return TestPatternSource(width: m.width, height: m.height, fps: 30, variants: 4) },
                            prepare: { s in s.displayModes = { _ in modes }; s.configure { $0.modeGrace = 500_000 } })
        defer { h.tearDown() }
        let (a, seenA) = await watch(h, "a"); let (b, seenB) = await watch(h, "b")
        let shown = try #require(seenA.first(welcome)?.targets[0].displays?[0])
        #expect(shown.modes?.count == 3 && shown.mode == modes.own && shown.modeChosen == nil)

        // While somebody else is in control it is not for this viewer to change.
        b.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { seenB.last(controlState)?.you == true })
        a.send(.displayMode(DisplayModeRequest(tid: 1, mode: modes.modes()[1])))
        #expect(await waitUntil { seenA.first(errorInfo)?.code == "no_control" })
        b.send(.controlRelease(TargetRef(tid: 1)))
        #expect(await waitUntil { seenA.last(controlState)?.holder == nil })

        a.send(.displayMode(DisplayModeRequest(tid: 1, mode: DisplayMode(width: 5, height: 5))))
        #expect(await waitUntil { seenA.last(errorInfo)?.code == "display_mode" })
        a.send(.displayMode(DisplayModeRequest(tid: 1, mode: modes.modes()[1])))
        #expect(await waitUntil { seenA.last(stream)?.width == 480 && seenB.last(stream)?.width == 480 })
        func display(_ m: ControlMessage) -> DisplayInfo? { if case .target(let t) = m { return t.displays?[0] }; return nil }
        #expect(await waitUntil { seenB.last(display)?.modeChosen == true && seenB.last(display)?.video?.width == 480 })

        a.close()                                                    // the one who asked for it leaves
        #expect(await waitUntil(10) { modes.asked.last == .some(nil) })
        #expect(await waitUntil { seenB.last(stream)?.width == 640 })
        withExtendedLifetime(b) {}
    }

    @Test func aDisplayThatChangesItsResolutionByItselfIsCapturedAfresh() async throws {
        final class Resizing: ResizingSource, @unchecked Sendable {
            let inner: TestPatternSource; var onResize: (() -> Void)?
            init(_ w: Int, _ h: Int) { inner = TestPatternSource(width: w, height: h, fps: 30, variants: 4) }
            var width: Int { inner.width }; var height: Int { inner.height }; var fps: Double { 30 }
            func start(_ handler: @escaping (CVPixelBuffer, UInt64) -> Void) throws { try inner.start(handler) }
            func stop() { inner.stop() }
        }
        final class Box: @unchecked Sendable { var made = [Resizing]() }
        let box = Box()
        let h = try Harness(source: { _ in let s = box.made.isEmpty ? Resizing(640, 360) : Resizing(480, 270); box.made.append(s); return s }); defer { h.tearDown() }
        let (c, seen) = await watch(h, "c")
        box.made[0].onResize?()
        #expect(await waitUntil(1.5) { seen.last(stream)?.width == 480 }, "it should not take a lost signal to notice")
        withExtendedLifetime(c) {}
    }
}

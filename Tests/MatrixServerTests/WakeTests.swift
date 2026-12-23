import Testing
import Foundation
import MatrixProtocol
import MatrixMedia
import MatrixHID
@testable import MatrixServerCore
import MatrixClient

/// Times the server asked macOS to wake its own displays, and why.
final class DisplayWakes: @unchecked Sendable {
    private let lock = NSLock(); private var reasons = [String]()
    func add(_ r: String) { lock.lock(); reasons.append(r); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return reasons }
}

/// Stands for a display that is asleep: it cannot be listed, and so not captured, until it has
/// been woken, and then only after a moment, as a real display takes to come back.
final class SleepingDisplay: @unchecked Sendable {
    private let lock = NSLock(); private var _awakeAt: Date?
    private var _builds = 0
    func wake(after seconds: Double) { lock.lock(); if _awakeAt == nil { _awakeAt = Date() + seconds }; lock.unlock() }
    var awake: Bool { lock.lock(); defer { lock.unlock() }; return _awakeAt.map { Date() >= $0 } ?? false }
    func built() { lock.lock(); _builds += 1; lock.unlock() }
    var builds: Int { lock.lock(); defer { lock.unlock() }; return _builds }
}

/// The server Mac's own displays ("screen" sources): a sleeping display is not woken by posted
/// input, and while it is dark ScreenCaptureKit sends nothing a server could tell from a still
/// screen. So the server wakes them itself, as Apple Remote Desktop does.
@Suite(.serialized) struct DisplayWakeTests {
    /// A "screen" target, built from a test pattern so that it runs anywhere.
    static func screenTarget(record: Bool = false) -> TargetConfig {
        TargetConfig(id: "mac", name: "This Mac", source: SourceConfig(kind: "screen", width: 320, height: 180, fps: 30, device: "main"), serial: "sim", record: record)
    }
    static let pattern: MatrixServer.SourceFactory = { _ in TestPatternSource(width: 320, height: 180, fps: 30, variants: 4) }

    @Test func aViewerArrivingWakesThisMacAndIsToldUntilThePictureIsBack() async throws {
        let wakes = DisplayWakes()
        let h = try Harness(targets: [Self.screenTarget()], source: Self.pattern, prepare: { $0.displayWaker = { wakes.add($0); return true } })
        defer { h.tearDown() }
        let (c, seen) = h.client("laptop", token: h.server.createPairingToken())
        defer { c.close() }
        #expect(await waitUntil { seen.first(welcome) != nil })
        // Being welcomed wakes nothing: only watching does.
        let t = try #require(seen.first(welcome)).targets[0]
        #expect(t.wake == true && t.waking == nil && wakes.all.isEmpty)

        c.send(.subscribe(Subscribe(tid: 1, codecs: [.h264])))
        #expect(await waitUntil { !seen.frames.isEmpty })
        #expect(wakes.all.count == 1 && wakes.all[0].contains("connected"))
        // Viewers heard that it was waking, and then that it no longer is, once its picture moved.
        #expect(seen.control.compactMap(targetInfo).contains { $0.waking == true })
        #expect(await waitUntil { seen.last(targetInfo)?.waking == nil })
    }

    /// Input wakes the displays every second it goes on; the log hears of it only if they were dark.
    @Test(arguments: [true, false]) func onlyAWakeFromDarkIsLogged(dark: Bool) async throws {
        let log = LogLines()
        let h = try Harness(targets: [Self.screenTarget()], source: Self.pattern, prepare: {
            $0.displayWaker = { _ in true }; $0.displaysDark = { dark }; $0.log = { log.add($0) }
        })
        defer { h.tearDown() }
        let (c, seen) = h.client("laptop", token: h.server.createPairingToken())
        defer { c.close() }
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.h264])))
        #expect(await waitUntil { seen.control.compactMap(targetInfo).contains { $0.waking == true } })
        #expect(await waitUntil { seen.last(targetInfo)?.waking == nil })
        #expect(log.all.filter { $0.contains("picture is back") }.count == (dark ? 1 : 0))
    }

    @Test func wakeAsksMacOSAndNeedsNoNetworkAddress() async throws {
        let wakes = DisplayWakes(), log = LogLines()
        let h = try Harness(targets: [Self.screenTarget()], source: Self.pattern, prepare: { $0.displayWaker = { wakes.add($0); return true }; $0.log = { log.add($0) } })
        defer { h.tearDown() }
        let (c, seen) = h.client("laptop", token: h.server.createPairingToken())
        defer { c.close() }
        #expect(await waitUntil { seen.first(welcome) != nil })
        // No control needed, as for Wake-on-LAN; and no "no_wake" for want of a hardware address.
        c.send(.power(PowerAction(tid: 1, action: "wake")))
        #expect(await waitUntil { wakes.all.count == 1 })
        #expect(wakes.all[0].contains("wake asked for by") && log.all.contains { $0.contains("wake mac") })
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(errorCodes(seen).isEmpty)
    }

    @Test func aWakeMacOSRefusesIsReported() async throws {
        let h = try Harness(targets: [Self.screenTarget()], source: Self.pattern, prepare: { $0.displayWaker = { _ in false } })
        defer { h.tearDown() }
        let (c, seen) = h.client("laptop", token: h.server.createPairingToken())
        defer { c.close() }
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.power(PowerAction(tid: 1, action: "wake")))
        #expect(await waitUntil { errorCodes(seen) == ["no_wake"] })
        #expect(seen.control.compactMap(targetInfo).allSatisfy { $0.waking == nil })
    }

    /// Posted events do not wake a display; the controller's keyboard and pointer must, as a
    /// person's would. Not once per event, though, and not for anyone else's.
    @Test func inputFromTheControllerWakesTheDisplaysAtMostSoOften() async throws {
        let wakes = DisplayWakes()
        let h = try Harness(targets: [Self.screenTarget()], source: Self.pattern, prepare: {
            $0.displayWaker = { wakes.add($0); return true }; $0.inputWakeInterval = 400_000
        })
        defer { h.tearDown() }
        let (c, seen) = h.client("laptop", token: h.server.createPairingToken())
        let (other, seenOther) = h.client("other", token: h.server.createPairingToken())
        defer { c.close(); other.close() }
        #expect(await waitUntil { seen.first(welcome) != nil && seenOther.first(welcome) != nil })
        other.send(.mouseAbs(x: 1, y: 1), tid: 1)                          // not in control: dropped, wakes nothing
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(wakes.all.isEmpty)

        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { seen.last(controlState)?.you == true })
        for i in 0..<20 { c.send(.mouseAbs(x: UInt16(i * 100), y: 50), tid: 1) }
        #expect(await waitUntil { wakes.all.count == 1 })
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(wakes.all.count == 1 && wakes.all[0].contains("input from"))
        try await Task.sleep(nanoseconds: 400_000_000)
        c.send(.keyDown(usage: 0x04), tid: 1); c.send(.keyUp(usage: 0x04), tid: 1)
        #expect(await waitUntil { wakes.all.count == 2 })
    }

    /// Recording must not keep the screen on: it records what is there, dark or not.
    @Test func aRecordingAloneWakesNothing() async throws {
        let wakes = DisplayWakes()
        let h = try Harness(targets: [Self.screenTarget(record: true)], recording: RecordingConfig(keyframeSeconds: 0.5), source: Self.pattern,
                            prepare: { $0.displayWaker = { wakes.add($0); return true } })
        defer { h.tearDown() }
        #expect(await waitUntil { !recordings(in: h.dir.appendingPathComponent("recordings")).isEmpty })
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(wakes.all.isEmpty)
    }

    /// A capture card's machine is woken by its HID bridge's real USB input, or by Wake-on-LAN;
    /// the server's own displays have nothing to do with it.
    @Test func otherTargetsAreNotTreatedAsThisMac() async throws {
        let wakes = DisplayWakes()
        let card = TargetConfig(id: "pc", name: "PC", source: SourceConfig(kind: "test", width: 320, height: 180, fps: 30), serial: "sim")
        let h = try Harness(targets: [card], source: Self.pattern, prepare: { $0.displayWaker = { wakes.add($0); return true } })
        defer { h.tearDown() }
        let (c, seen) = h.client("laptop", token: h.server.createPairingToken())
        defer { c.close() }
        #expect(await waitUntil { seen.first(welcome) != nil })
        #expect(try #require(seen.first(welcome)).targets[0].wake == false)
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.h264])))
        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { !seen.frames.isEmpty && seen.last(controlState)?.you == true })
        c.send(.mouseAbs(x: 5, y: 5), tid: 1)
        c.send(.power(PowerAction(tid: 1, action: "wake")))
        #expect(await waitUntil { errorCodes(seen) == ["no_wake"] })
        #expect(wakes.all.isEmpty)
    }

    /// A display that is asleep may not be listed, so its source cannot be built; the attempts
    /// back off towards half a minute. Once woken it is built again within a second, without
    /// waiting for anyone to ask, and the viewer who was refused is told it is there.
    @Test func aDisplayThatWasAsleepIsCapturedSoonAfterTheWake() async throws {
        let display = SleepingDisplay()
        let h = try Harness(targets: [Self.screenTarget()], source: { _ in
            display.built()
            guard display.awake else { throw MediaError.source("display 5 is not available to ScreenCaptureKit") }
            return TestPatternSource(width: 320, height: 180, fps: 30, variants: 4)
        }, prepare: {
            // The display comes on 300 ms after it is asked to: the first try after the wake fails.
            $0.displayWaker = { _ in display.wake(after: 0.3); return true }
            $0.restartInterval = 3_000_000; $0.restartIntervalLimit = 30_000_000; $0.wakeRetryInterval = 250_000
        })
        defer { h.tearDown() }
        let (c, seen) = h.client("laptop", token: h.server.createPairingToken())
        defer { c.close() }
        #expect(await waitUntil { seen.first(welcome) != nil })
        let asked = Date()
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.h264])))
        #expect(await waitUntil(2) { errorCodes(seen) == ["no_signal"] })
        // Without the quick schedule the next try would be three seconds away.
        #expect(await waitUntil(2.5) { seen.control.compactMap(targetInfo).contains { $0.video != nil } })
        #expect(Date().timeIntervalSince(asked) < 2, "picture announced \(Date().timeIntervalSince(asked)) s after asking")
        #expect(display.builds >= 2 && display.builds <= 5, "\(display.builds) builds")
        // The viewer asks again, as the Mac viewer does on hearing it, and gets frames.
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.h264])))
        #expect(await waitUntil { !seen.frames.isEmpty })
        #expect(await waitUntil { seen.last(targetInfo)?.waking == nil })
    }
}

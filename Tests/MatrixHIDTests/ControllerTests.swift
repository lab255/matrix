import Testing
import Foundation
import MatrixProtocol
@testable import MatrixHID

@Suite struct ControllerTests {
    let q = DispatchQueue(label: "test.hid")

    func settle(_ seconds: Double = 0.05) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    @Test func keysAndMouseReachTheTarget() async {
        let sim = SimulatedBridge()
        let hid = HIDController(link: sim, queue: q)
        q.sync { hid.start() }
        await settle()
        #expect(q.sync { hid.ready })
        q.sync {
            hid.handle(.keyDown(usage: 0xE1)); hid.handle(.keyDown(usage: 0x04)); hid.handle(.keyUp(usage: 0x04)); hid.handle(.keyUp(usage: 0xE1))
            hid.handle(.mouseAbs(x: 100, y: 200)); hid.handle(.mouseButtons(mask: 1)); hid.handle(.mouseButtons(mask: 0))
            hid.handle(.wheel(dy: 240, dx: 0)); hid.handle(.consumer(usage: 0xE9, down: true)); hid.handle(.consumer(usage: 0xE9, down: false))
            hid.handle(.mouseRel(dx: 5, dy: -5)); hid.handle(.mouseButtons(mask: 2))
        }
        await settle()
        let got = sim.deliveredSnapshot().map { "\($0.type):\($0.payload.hex)" }
        #expect(got == [
            "keyboard:02000000000000", "keyboard:02040000000000", "keyboard:02000000000000", "keyboard:00000000000000",
            "mouseAbs:006400c8000000", "mouseAbs:016400c8000000", "mouseAbs:006400c8000000", "mouseAbs:006400c8000200",
            "consumer:e900", "consumer:0000",
            "mouseRel:0005fb0000", "mouseRel:0200000000",
        ])
        q.sync { hid.stop() }
    }

    @Test func typingSurvivesASlowDeviceWithoutLosingKeys() async {
        let sim = SimulatedBridge(queueSize: 4, autoDrain: false)
        let hid = HIDController(link: sim, queue: q)
        q.sync { hid.start(heartbeatInterval: 0.02) }
        await settle()
        let text = "Hello, World! 123 ~{}|\n"
        let plan = TypingEngine.plan(text, layout: Layouts.us)
        var result: (Int, Bool)?
        q.sync { _ = hid.type(plan, interval: 0.001) { sent, cancelled in result = (sent, cancelled) } }
        // Drain slowly, the way USB polling would, while the controller keeps offering reports.
        for _ in 0..<400 {
            q.sync { sim.drain(1) }
            await settle(0.002)
            if q.sync(execute: { result != nil && sim.queued.isEmpty }) { break }
        }
        #expect(q.sync { result?.0 } == plan.reports.count)
        #expect(q.sync { result?.1 } == false)
        #expect(sim.typedText() == text)
        #expect(q.sync { hid.naks } == 0)
        q.sync { hid.stop() }
    }

    @Test func mouseMovesCoalesceWhileTheDeviceIsBusy() async {
        let sim = SimulatedBridge(queueSize: 2, autoDrain: false)
        let hid = HIDController(link: sim, queue: q)
        q.sync { hid.start(heartbeatInterval: 5) }
        await settle()
        q.sync { for i in 0..<100 { hid.handle(.mouseAbs(x: UInt16(i), y: 0)) } }
        for _ in 0..<20 { q.sync { sim.drain(1) }; await settle(0.005) }
        let moves = sim.deliveredSnapshot().filter { $0.type == .mouseAbs }
        #expect(moves.count < 20, "expected coalescing, got \(moves.count) reports")
        #expect(moves.last?.payload.hex == "00630000000000")          // final position always arrives
        q.sync { hid.stop() }
    }

    @Test func releaseAllCancelsTypingAndClearsState() async {
        let sim = SimulatedBridge(queueSize: 4, autoDrain: true)
        let hid = HIDController(link: sim, queue: q)
        q.sync { hid.start() }
        await settle()
        var result: (Int, Bool)?
        q.sync {
            hid.handle(.keyDown(usage: 0x04))
            _ = hid.type(TypingEngine.plan(String(repeating: "x", count: 500), layout: Layouts.us), interval: 0.01) { result = ($0, $1) }
            let second = hid.type(TypingPlan(), completion: { _, _ in })
            #expect(second == false)                                    // one plan at a time
        }
        await settle(0.05)
        q.sync { hid.releaseAll() }
        await settle()
        #expect(q.sync { result?.1 } == true)
        #expect((q.sync { result?.0 } ?? 0) < 1000)
        let last = sim.deliveredSnapshot().suffix(2).map { "\($0.type):\($0.payload.hex)" }
        #expect(last == ["keyboard:00000000000000", "mouseRel:0000000000"])
        let countAfter = sim.deliveredSnapshot().count
        await settle(0.05)
        #expect(sim.deliveredSnapshot().count == countAfter)            // nothing more is typed
        q.sync { hid.stop() }
    }

    @Test func tracksLedsReadinessAndVendorData() async {
        let sim = SimulatedBridge()
        let hid = HIDController(link: sim, queue: q)
        var leds = [UInt8](), ready = [Bool](), vendor = [Data]()
        q.sync {
            hid.onLeds = { leds.append($0) }; hid.onReadyChanged = { ready.append($0) }; hid.onVendorData = { vendor.append($0) }
            hid.start(heartbeatInterval: 0.02)
        }
        await settle()
        q.sync { sim.setLeds(2); sim.vendorInput(Data("clip".utf8)); hid.sendVendor(Data("ok".utf8)) }
        await settle()
        #expect(q.sync { leds } == [2])
        #expect(q.sync { vendor } == [Data("clip".utf8)])
        #expect(sim.deliveredSnapshot().last == SimulatedBridge.Report(type: .vendorOut, payload: Data("ok".utf8)))
        q.sync { sim.usbConfigured = false }
        await settle(0.08)
        #expect(q.sync { ready } == [true, false])
        q.sync { hid.stop() }
    }
}

@Suite struct SerialLinkTests {
    /// Uses a pseudo-terminal pair as a stand-in for the USB-TTL adapter.
    @Test func exchangesBytesOverAPseudoTerminal() async throws {
        let master = posix_openpt(O_RDWR | O_NOCTTY)
        try #require(master >= 0 && grantpt(master) == 0 && unlockpt(master) == 0)
        defer { close(master) }
        let path = String(cString: try #require(ptsname(master)))
        let link = try SerialLink(path: path)
        let lock = NSLock(); var received = Data()
        link.onBytes = { d in lock.lock(); received.append(d); lock.unlock() }
        let frame = UARTFrame(type: .keyboard, seq: 9, payload: Data([2, 4, 0, 0, 0, 0, 0])).wire()
        link.write(frame)
        var buf = [UInt8](repeating: 0, count: 64); var got = Data()
        let end = Date().addingTimeInterval(2)
        _ = fcntl(master, F_SETFL, O_NONBLOCK)
        while got.count < frame.count && Date() < end {
            let n = read(master, &buf, buf.count)
            if n > 0 { got.append(contentsOf: buf[0..<n]) } else { try await Task.sleep(nanoseconds: 2_000_000) }
        }
        #expect(got == frame)                               // raw mode: bytes pass through unmodified, including 0x00
        let reply = UARTFrame(type: .ack, seq: 9, payload: Data([15])).wire()
        _ = reply.withUnsafeBytes { Darwin.write(master, $0.baseAddress!, reply.count) }
        let ok = await { () async -> Bool in
            for _ in 0..<400 { lock.lock(); let n = received.count; lock.unlock(); if n >= reply.count { return true }; try? await Task.sleep(nanoseconds: 5_000_000) }
            return false
        }()
        #expect(ok)
        lock.lock(); let r = received; lock.unlock()
        #expect(r == reply)
        #expect(throws: SerialError.self) { try SerialLink(path: "/dev/does-not-exist") }
    }
}

/// Wraps a simulated bridge and can lose frames in either direction, like a noisy serial line.
final class LossyLink: HIDLink {
    let inner: SimulatedBridge
    var dropFromDevice = false
    var onBytes: ((Data) -> Void)?
    init(_ inner: SimulatedBridge) {
        self.inner = inner
        inner.onBytes = { [weak self] bytes in if self?.dropFromDevice == false { self?.onBytes?(bytes) } }
    }
    func write(_ data: Data) { inner.write(data) }
}

@Suite struct ControllerRecoveryTests {
    let q = DispatchQueue(label: "test.hid.recovery")
    func settle(_ seconds: Double = 0.05) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    @Test func recoversCreditAfterAcknowledgementsAreLost() async {
        let sim = SimulatedBridge(queueSize: 4, autoDrain: true)
        let link = LossyLink(sim)
        let hid = HIDController(link: link, queue: q)
        q.sync { hid.start(heartbeatInterval: 0.05) }
        await settle()
        // The device accepts four reports, but every acknowledgement is lost on the way back.
        q.sync { link.dropFromDevice = true; for u in 4..<8 { hid.handle(.keyDown(usage: UInt16(u))) } }
        await settle()
        q.sync { link.dropFromDevice = false }
        // Without recovery the controller would believe the queue is full for ever.
        await settle(0.7)
        var done: (Int, Bool)?
        q.sync { hid.handle(.releaseAll); _ = hid.type(TypingEngine.plan("still works", layout: Layouts.us), interval: 0.001) { done = ($0, $1) } }
        for _ in 0..<100 { await settle(0.02); if q.sync(execute: { done != nil }) { break } }
        #expect(q.sync { done?.1 } == false)
        #expect(sim.typedText().hasSuffix("still works"))
        q.sync { hid.stop() }
    }

    @Test func inputWhileTheTargetIsNotListeningIsDroppedNotReplayed() async {
        let sim = SimulatedBridge()
        let hid = HIDController(link: sim, queue: q)
        q.sync { sim.usbConfigured = false; hid.start(heartbeatInterval: 0.02) }
        await settle()
        #expect(q.sync { hid.ready } == false)
        q.sync { for _ in 0..<50 { hid.handle(.keyDown(usage: 0x04)); hid.handle(.keyUp(usage: 0x04)); hid.handle(.mouseButtons(mask: 1)) } }
        let accepted = q.sync { hid.type(TypingEngine.plan("secret", layout: Layouts.us)) { _, _ in } }
        #expect(!accepted)
        q.sync { sim.usbConfigured = true }
        await settle(0.1)
        #expect(q.sync { hid.ready })
        // Nothing typed while it was away shows up now, except what was still being typed when it came back.
        #expect(sim.deliveredSnapshot().isEmpty)
        q.sync { hid.handle(.keyDown(usage: 0x05)) }
        await settle()
        #expect(sim.deliveredSnapshot().last?.payload.hex == "00050000000000")
        q.sync { hid.stop() }
    }

    @Test func aFloodOfInputIsBoundedAndKeepsKeys() async {
        let sim = SimulatedBridge(queueSize: 2, autoDrain: false)
        let hid = HIDController(link: sim, queue: q)
        q.sync { hid.maxQueued = 32; hid.start(heartbeatInterval: 5) }
        await settle()
        q.sync {
            for _ in 0..<500 { hid.handle(.mouseRel(dx: -32768, dy: 32767)) }      // each would be hundreds of reports unclamped
            hid.handle(.keyDown(usage: 0x04)); hid.handle(.keyUp(usage: 0x04))
        }
        for _ in 0..<80 { q.sync { sim.drain(1) }; await settle(0.003) }
        let delivered = sim.deliveredSnapshot()
        #expect(delivered.count <= 2 + 32 + 2, "delivered \(delivered.count)")
        #expect(delivered.suffix(2).map { $0.payload.hex } == ["00040000000000", "00000000000000"])    // the key press survived the flood
        q.sync { hid.stop() }
    }
}

@Suite struct VendorPacingTests {
    @Test func aLargeTransferIsSpreadOutAndInputStillGetsThrough() async {
        let q = DispatchQueue(label: "test.hid.vendor")
        let sim = SimulatedBridge()
        let hid = HIDController(link: sim, queue: q)
        q.sync { hid.start(heartbeatInterval: 0.02) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let payload = Data((0..<6000).map { UInt8(truncatingIfNeeded: $0) })          // 100 frames
        q.sync { hid.sendVendor(payload) }
        #expect(q.sync { hid.vendorBacklog } > 80)                                    // not all pushed out at once
        q.sync { hid.handle(.keyDown(usage: 0x04)); hid.handle(.keyUp(usage: 0x04)) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        // The key went straight through although most of the transfer is still waiting.
        #expect(sim.deliveredSnapshot().contains { $0.type == .keyboard && $0.payload[1] == 0x04 })
        #expect(q.sync { hid.vendorBacklog } > 50)
        #expect(q.sync { hid.ready })
        for _ in 0..<60 { if q.sync(execute: { hid.vendorBacklog }) == 0 { break }; try? await Task.sleep(nanoseconds: 50_000_000) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let received = sim.deliveredSnapshot().filter { $0.type == .vendorOut }.reduce(Data()) { $0 + $1.payload }
        #expect(received == payload)                                                  // complete and in order
        q.sync { hid.stop() }
    }
}

import Testing
import Foundation
import CoreMedia
import MatrixProtocol
import MatrixCrypto
import MatrixMedia
import MatrixHID
import MatrixClient
@testable import MatrixServerCore
@testable import MatrixRemote

final class CountingSink: PictureSink, @unchecked Sendable {
    private let lock = NSLock(); private var _shown = 0, _blanked = 0
    var shown: Int { lock.withLock { _shown } }; var blanked: Int { lock.withLock { _blanked } }
    var failed: Bool { false }
    func show(_ sample: CMSampleBuffer) { lock.withLock { _shown += 1 } }
    func flush(blank: Bool) { if blank { lock.withLock { _blanked += 1 } } }
}

final class Codes: @unchecked Sendable {
    private let lock = NSLock(); private var _all = [String]()
    var last: String? { lock.withLock { _all.last } }
    func add(_ c: String) { lock.withLock { _all.append(c) } }
}

/// The app's sessions against a real server with a test pattern and a simulated keyboard and pointer.
@MainActor @Suite(.serialized) struct SessionTests {
    struct Host {
        let server: MatrixServer, dir: URL, port: UInt16, codes = Codes()
        init(dir: URL? = nil, port: UInt16 = 0) throws {
            self.dir = dir ?? FileManager.default.temporaryDirectory.appendingPathComponent("remote-test-\(UUID().uuidString)")
            let target = TargetConfig(id: "t1", name: "Test", source: SourceConfig(kind: "test", width: 640, height: 360, fps: 30), serial: "sim")
            server = MatrixServer(config: ServerConfig(port: port, bitrate: 3_000_000, typingInterval: 0.001, targets: [target]), store: try ServerStore(directory: self.dir),
                                  sourceFactory: { _ in TestPatternSource(width: 640, height: 360, fps: 30, variants: 6) }, hidFactory: { _ in SimulatedBridge() })
            let codes = codes
            server.approvePairing = { _, code, _ in codes.add(code); return {} }
            self.port = try server.start()
        }
        func link() -> String { "matrix://127.0.0.1:\(port)?pk=\(server.store.identity.keyID.hex)&token=\(server.createPairingToken())" }
        func stop() { server.stop(); try? FileManager.default.removeItem(at: dir) }
    }
    let me = RemoteDevice(name: "Test Phone", kind: "iphone", identity: .generate())

    func until(_ seconds: Double = 15, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if done() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return done()
    }

    @Test func aLinkPairsShowsAPictureAndControls() async throws {
        let h = try Host(); defer { h.stop() }
        let sink = CountingSink(), s = RemoteSession(name: "?", attempts: Attempts.typed(h.link(), as: me), saved: nil, sink: sink)
        s.start(); defer { s.end() }
        #expect(await until { s.hasPicture && sink.shown > 3 })
        #expect(h.server.status().viewers.map(\.kind) == ["iphone"])
        let sim = try #require(h.server.simulatedBridge(target: "t1"))
        s.type("no"); s.click()                                               // watching only: nothing may arrive
        #expect(await until { s.canControl && s.target?.hidReady == true })
        s.takeControl(); #expect(await until { s.haveControl })
        s.type("Hi, Mac!"); #expect(await until { sim.typedText() == "Hi, Mac!" })
        s.type(String(repeating: "long ", count: 10))
        #expect(await until { sim.typedText() == "Hi, Mac!" + String(repeating: "long ", count: 10) && !s.typing })
        s.tap(modifier: .command); s.type("c")
        #expect(await until { sim.deliveredSnapshot().contains { $0.type == .keyboard && $0.payload[0] == 0x08 && $0.payload[1] == 6 } })
        #expect(s.modifiers.held.isEmpty)
        s.movePointer(to: CGPoint(x: 1, y: 1)); s.click()
        #expect(await until { h.server.status().targets[0].controller == "Test Phone" })
        s.releaseControl(); #expect(await until { h.server.status().targets[0].controller == nil } && !s.haveControl)
    }

    @Test func aCodeProvesTheMacAndIsNotAskedForAgain() async throws {
        let h = try Host(); defer { h.stop() }
        let dir = h.dir.appendingPathComponent("phone"), saved = SavedMacs(file: dir.appendingPathComponent("macs.json"))
        let near = NearbyMac(id: h.server.store.identity.keyID.hex, name: "Mini", host: "127.0.0.1", port: h.port, tls: false)
        let s = RemoteSession(name: "Mini", attempts: Attempts.nearby(near, as: me), saved: saved, sink: CountingSink())
        s.start()
        #expect(await until { s.phase == .code && h.codes.last != nil })
        s.suspend(); #expect(s.phase == .code)                                // looking the code up elsewhere does not end it
        s.submit(code: try #require(h.codes.last))
        #expect(await until { s.phase == .connected }); s.end()
        let mac = try #require(saved.macs.first)
        #expect(mac.id == near.id && mac.hosts == ["127.0.0.1"])
        let again = RemoteSession(name: "Mini", attempts: Attempts.saved(mac, nearby: nil, as: me), saved: saved, sink: CountingSink())
        again.start(); #expect(await until { again.phase == .connected }); again.end()
    }

    @Test func aWrongCodeIsRefused() async throws {
        let h = try Host(); defer { h.stop() }
        let near = NearbyMac(id: h.server.store.identity.keyID.hex, name: "Mini", host: "127.0.0.1", port: h.port, tls: false)
        let s = RemoteSession(name: "Mini", attempts: Attempts.nearby(near, as: me), saved: nil, sink: CountingSink())
        s.start(); #expect(await until { s.phase == .code && h.codes.last != nil })
        let wrong = String(format: "%06d", (Int(h.codes.last!.filter(\.isNumber))! + 1) % 1_000_000)
        s.submit(code: wrong)
        #expect(await until { if case .failed = s.phase { return true }; return false })
        #expect(h.server.store.allClients.isEmpty)
    }

    @Test func anotherMacAtTheAddressIsNotTrusted() async throws {
        let h = try Host(); defer { h.stop() }
        let mac = SavedMac(id: DeviceIdentity.generate().keyID.hex, name: "Mini", hosts: ["127.0.0.1"], port: h.port, tls: false, lastUsed: Date())
        let s = RemoteSession(name: "Mini", attempts: Attempts.saved(mac, nearby: nil, as: me), saved: nil, sink: CountingSink())
        s.start()
        #expect(await until { if case .failed(let f) = s.phase { return f.security }; return false }, "\(s.phase)")
    }

    @Test func goingToTheBackgroundLetsGoAndComingBackReconnects() async throws {
        let h = try Host(); defer { h.stop() }
        let sink = CountingSink(), s = RemoteSession(name: "?", attempts: Attempts.typed(h.link(), as: me), saved: nil, sink: sink)
        s.start(); defer { s.end() }
        #expect(await until { s.hasPicture && s.canControl })
        s.takeControl(); #expect(await until { s.haveControl })
        s.suspend()
        #expect(s.phase == .suspended && !s.haveControl)
        #expect(await until { h.server.status().viewers.isEmpty && h.server.status().targets[0].controller == nil })
        s.resume(); #expect(await until { s.phase == .connected && s.hasPicture })
        #expect(!s.haveControl)
    }

    @Test func aDeviceMadeViewOnlyStopsControlling() async throws {
        let h = try Host(); defer { h.stop() }
        let s = RemoteSession(name: "?", attempts: Attempts.typed(h.link(), as: me), saved: nil, sink: CountingSink())
        s.start(); defer { s.end() }
        #expect(await until { s.canControl }); s.takeControl(); #expect(await until { s.haveControl })
        try h.server.store.update(key: me.identity.keyID.hex) { $0.access = .view }
        h.server.reloadClients()
        #expect(await until { s.viewOnly && !s.haveControl && !s.canControl })
        #expect(s.phase == .connected)
    }

    @Test func aServerThatComesBackIsFoundAgain() async throws {
        let h = try Host()
        let s = RemoteSession(name: "?", attempts: Attempts.typed(h.link(), as: me), saved: nil, sink: CountingSink())
        s.start(); defer { s.end() }
        #expect(await until { s.phase == .connected })
        h.server.stop()
        #expect(await until { if case .reconnecting = s.phase { return true }; return false })
        let back = try Host(dir: h.dir, port: h.port); defer { back.stop() }
        #expect(await until(25) { s.phase == .connected && s.hasPicture })
    }

    @Test func anUnreachableMacIsAPlainFailure() async throws {
        let s = RemoteSession(name: "Mini", attempts: Attempts.typed("127.0.0.1:1", as: me), saved: nil, sink: CountingSink())
        s.start()
        #expect(await until { if case .failed(let f) = s.phase { return f.title == "Cannot reach Mini" && !f.security }; return false })
    }
}

import Testing
import Foundation
import MatrixProtocol
import MatrixCrypto
import MatrixTransport
@testable import MatrixMedia
import MatrixHID
@testable import MatrixServerCore
import MatrixClient
import CoreVideo
import AVFoundation

func targetInfo(_ m: ControlMessage) -> TargetInfo? { if case .target(let t) = m { return t }; return nil }
func errorCodes(_ s: Seen) -> [String] { s.control.compactMap(errorInfo).map(\.code) }

extension Harness {
    /// Make the paired client called `name` view-only, the way an administrator would: in clients.json.
    func makeViewOnly(_ name: String) throws {
        let file = dir.appendingPathComponent("clients.json")
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        var records = try dec.decode([ClientRecord].self, from: Data(contentsOf: file))
        for i in records.indices where records[i].name == name { records[i].access = .view }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try enc.encode(records).write(to: file)
        server.reloadClients()
    }
}

/// What the server logged, for checking that actions are attributed.
final class LogLines: @unchecked Sendable {
    private let lock = NSLock(); private var lines = [String]()
    func add(_ l: String) { lock.lock(); lines.append(l); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}

/// Wake packets the server was asked to send.
final class Wakes: @unchecked Sendable {
    private let lock = NSLock(); private var items = [(mac: MACAddress, broadcast: String?)]()
    func add(_ mac: MACAddress, _ broadcast: String?) { lock.lock(); items.append((mac, broadcast)); lock.unlock() }
    var all: [(mac: MACAddress, broadcast: String?)] { lock.lock(); defer { lock.unlock() }; return items }
}

@Suite(.serialized) struct PowerTests {
    @Test func hardwareAddressesAreParsedStrictly() throws {
        #expect(MACAddress("aa:bb:cc:dd:ee:ff")?.bytes == [0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff])
        #expect(MACAddress("AA-BB-CC-00-01-02")?.description == "aa:bb:cc:00:01:02")
        for bad in ["", "aa:bb:cc:dd:ee", "aa:bb:cc:dd:ee:ff:00", "aa:bb:cc:dd:ee:fg", "aabbccddeeff", "a:b:c:d:e:f", "aa:bb-cc:dd-ee:ff", "aa:bb:cc:dd:ee:+f", "aa:bb:cc:dd:ee: f"] {
            #expect(MACAddress(bad) == nil, "\(bad)")
        }
        let json = #"{"targets":[{"id":"a","source":{"kind":"test"},"wakeMAC":"00:11:22:33:44:55","wakeBroadcast":"192.168.1.255"}]}"#
        let t = try JSONDecoder().decode(ServerConfig.self, from: Data(json.utf8)).targets[0]
        #expect(t.wakeMAC == MACAddress("00:11:22:33:44:55") && t.wakeBroadcast == "192.168.1.255")
        // A mistyped address stops the server at startup instead of failing silently when someone needs it.
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ServerConfig.self, from: Data(json.replacingOccurrences(of: "44:55", with: "44").utf8)) }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ServerConfig.self, from: Data(json.replacingOccurrences(of: "192.168.1.255", with: "lan").utf8)) }
        let again = try JSONDecoder().decode(TargetConfig.self, from: JSONEncoder().encode(t))
        #expect(again == t)
    }

    @Test func theMagicPacketIsSixFFsAndTheAddressSixteenTimes() throws {
        let mac = try #require(MACAddress("01:23:45:67:89:ab"))
        let packet = WakeOnLAN.magicPacket(mac)
        #expect(packet.count == 102)
        #expect(packet.prefix(6) == Data(repeating: 0xFF, count: 6))
        for i in 0..<16 { #expect(Array(packet[(6 + i * 6)..<(12 + i * 6)]) == mac.bytes) }
        #expect(WakeOnLAN.broadcastAddresses().last == "255.255.255.255")
        #expect(WakeOnLAN.isIPv4("10.0.0.255") && !WakeOnLAN.isIPv4("10.0.0") && !WakeOnLAN.isIPv4("fe80::1"))
    }

    @Test func theMagicPacketLeavesAsUDP() throws {
        // A socket of our own stands in for the sleeping machine's network card.
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        try #require(fd >= 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET); addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in bind(fd, p, len) == 0 && getsockname(fd, p, &len) == 0 } }
        try #require(bound)
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let mac = try #require(MACAddress("de:ad:be:ef:00:01"))
        #expect(try WakeOnLAN.send(mac, broadcast: "127.0.0.1", ports: [UInt16(bigEndian: addr.sin_port)]) == 2)
        var buffer = [UInt8](repeating: 0, count: 256)
        let n = recv(fd, &buffer, buffer.count, 0)
        #expect(n == 102 && Data(buffer.prefix(102)) == WakeOnLAN.magicPacket(mac))
        #expect(throws: (any Error).self) { try WakeOnLAN.send(mac, broadcast: "not an address") }
    }

    @Test func wakeNeedsControlAccessAndAConfiguredAddress() async throws {
        let src = SourceConfig(kind: "test", width: 320, height: 180, fps: 30)
        let mac = try #require(MACAddress("00:11:22:33:44:55"))
        let h = try Harness(targets: [TargetConfig(id: "asleep", name: "Asleep", source: src, wakeMAC: mac, wakeBroadcast: "10.1.2.255"),
                                      TargetConfig(id: "plain", name: "Plain", source: src, serial: "sim", power: true)])
        defer { h.tearDown() }
        let wakes = Wakes(), log = LogLines()
        h.server.configure { $0.wakeSender = { wakes.add($0, $1) }; $0.log = { log.add($0) } }
        let (c, seen) = h.client("admin\u{202E}\nforged line", token: h.server.createPairingToken())
        let (v, seenV) = h.client("watcher", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil && seenV.first(welcome) != nil })
        try h.makeViewOnly("watcher")
        // Viewers are told which buttons to show.
        let targets = try #require(seen.first(welcome)).targets
        #expect(targets.map(\.wake) == [true, false] && targets.map(\.power) == [false, true])

        v.send(.power(PowerAction(tid: 1, action: "wake")))                 // may only watch
        #expect(await waitUntil { errorCodes(seenV) == ["no_control"] })
        c.send(.power(PowerAction(tid: 2, action: "wake")))                 // nothing to wake it by
        #expect(await waitUntil { errorCodes(seen) == ["no_wake"] })
        // No need to take control first: a machine that is asleep has nobody at its keyboard.
        c.send(.power(PowerAction(tid: 1, action: "wake")))
        #expect(await waitUntil { wakes.all.count == 1 })
        #expect(wakes.all[0].mac == mac && wakes.all[0].broadcast == "10.1.2.255")
        c.send(.power(PowerAction(tid: 1, action: "wake")))                 // again at once: not a way to flood the network
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(wakes.all.count == 1 && errorCodes(seen) == ["no_wake"])
        // Logged with who did it, and the name cannot break out of its line.
        let line = try #require(log.all.first { $0.contains("wake asleep") })
        #expect(line.contains("(adminforged line)") && !line.contains("\n") && !line.contains("\u{202E}"))
    }

    @Test func aWakeThatCannotBeSentIsReported() async throws {
        let h = try Harness(targets: [TargetConfig(id: "asleep", name: "Asleep", source: SourceConfig(kind: "test", width: 320, height: 180), wakeMAC: MACAddress("00:11:22:33:44:55"))])
        defer { h.tearDown() }
        h.server.configure { $0.wakeSender = { _, _ in throw POSIXError(.ENETDOWN) } }
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.power(PowerAction(tid: 1, action: "wake")))
        #expect(await waitUntil { errorCodes(seen) == ["no_wake"] })
    }

    func cycleHarness() async throws -> (Harness, SimulatedBridge, MatrixClient, Seen) {
        let h = try Harness(targets: [TargetConfig(id: "box", name: "Box", source: SourceConfig(kind: "test", width: 320, height: 180, fps: 30), serial: "sim", power: true)])
        h.server.configure { $0.powerCycleTiming = (hold: 0.3, wait: 0.3, press: 0.1) }
        let sim = try #require(h.server.simulatedBridge(target: "box"))
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome)?.targets.first?.hidReady == true || seen.last(targetInfo)?.hidReady == true })
        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { seen.last(controlState)?.you == true })
        return (h, sim, c, seen)
    }

    @Test func aPowerCycleIsConfirmedTimedOnTheServerAndOutlivesItsViewer() async throws {
        let (h, sim, c, seen) = try await cycleHarness()
        defer { h.tearDown() }
        let (other, seenOther) = h.client("other", token: h.server.createPairingToken())
        #expect(await waitUntil { seenOther.first(welcome) != nil })
        func steps(_ s: Seen) -> [String?] { s.control.compactMap(targetInfo).map(\.powerStep).reduce(into: []) { if $0.last != $1 || $0.isEmpty { $0.append($1) } } }

        c.send(.power(PowerAction(tid: 1, action: "cycle")))                 // nobody was asked
        #expect(await waitUntil { errorCodes(seen) == ["confirm"] })
        other.send(.power(PowerAction(tid: 1, action: "cycle", confirm: true)))      // not the controller
        #expect(await waitUntil { errorCodes(seenOther) == ["no_control"] })
        #expect(sim.pulsesSnapshot().isEmpty)

        let began = Date()
        c.send(.power(PowerAction(tid: 1, action: "cycle", confirm: true)))
        #expect(await waitUntil { sim.pulsesSnapshot().count == 1 })
        c.send(.power(PowerAction(tid: 1, action: "press")))                 // a press now would undo the cycle
        #expect(await waitUntil { errorCodes(seen) == ["confirm", "busy"] })
        // The viewer that asked goes away in the middle; the machine is still switched back on.
        c.close()
        #expect(await waitUntil { sim.pulsesSnapshot().count == 2 })
        let took = Date().timeIntervalSince(began)
        #expect(took >= 0.6 && took < 3, "the second press came after \(took) s")
        #expect(sim.pulsesSnapshot().map { "\($0.line):\($0.milliseconds)" } == ["0:300", "0:100"])
        // Everyone watching saw each step, and its end.
        #expect(await waitUntil { steps(seenOther).suffix(4) == ["off", "wait", "on", nil] }, "\(steps(seenOther))")
    }

    @Test func aPowerCycleCanBeCancelledBeforeItSwitchesOnAgain() async throws {
        let (h, sim, c, seen) = try await cycleHarness()
        defer { h.tearDown() }
        c.send(.power(PowerAction(tid: 1, action: "cycle", confirm: true)))
        #expect(await waitUntil { seen.last(targetInfo)?.powerStep == "wait" })
        c.send(.power(PowerAction(tid: 1, action: "cancel")))
        #expect(await waitUntil { seen.last(targetInfo)?.powerStep == nil })
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(sim.pulsesSnapshot().map(\.milliseconds) == [300])           // the hold happened; the press never did
        // And the buttons work again.
        c.send(.power(PowerAction(tid: 1, action: "press")))
        #expect(await waitUntil { sim.pulsesSnapshot().count == 2 })
        #expect(errorCodes(seen).isEmpty)
    }
}

/// Encodes a test pattern and hands the frames to `sink`, for feeding a recorder without a server.
func encodeTestPattern(codec: VideoCodec, width: Int, height: Int, frames: Int, keyframeEvery: Int = 0, startPts: UInt64 = 1_000_000,
                       _ sink: @escaping (EncodedFrame) -> Void) throws {
    let encoder = try VideoEncoder(config: .init(codec: codec, width: width, height: height, fps: 30, bitrate: 2_000_000))
    let done = DispatchSemaphore(value: 0)
    final class Count: @unchecked Sendable { var n = 0 }
    let count = Count()
    encoder.onFrame = { frame in
        sink(frame)
        count.n += 1
        if count.n == frames { done.signal() }
    }
    for i in 0..<frames {
        let pb = try #require(PixelBuffers.make(width: width, height: height, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
        TestPatternSource.render(pb, frame: i, variants: 12, calm: false)
        if keyframeEvery > 0 && i % keyframeEvery == 0 { encoder.requestKeyframe() }
        encoder.encode(pb, ptsMicros: startPts + UInt64(i) * 33_333)
    }
    #expect(done.wait(timeout: .now() + 10) == .success)
    encoder.invalidate()
}

/// What a player would find in a recording: its picture size, how long it is, and its frames.
func inspect(_ url: URL) async throws -> (size: CGSize, seconds: Double, frames: Int, keyframes: Int) {
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let size = try await track.load(.naturalSize)
    let duration = try await asset.load(.duration)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    #expect(reader.startReading())
    var frames = 0, keyframes = 0
    while let sample = output.copyNextSampleBuffer() {
        let count = CMSampleBufferGetNumSamples(sample)
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]] ?? []
        frames += count
        for i in 0..<count where (i < attachments.count ? attachments[i][kCMSampleAttachmentKey_NotSync] as? Bool : nil) != true { keyframes += 1 }
    }
    #expect(reader.status == .completed)
    return (size, duration.seconds, frames, keyframes)
}

/// Decodes a recording's first picture, which is what proves a player can show it.
func firstPicture(_ url: URL) async throws -> CGImage {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    return try await generator.image(at: .zero).image
}

func mode(_ url: URL) -> Int { ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1 }

func recordings(in dir: URL) -> [URL] {
    ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "mp4" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
}

@Suite(.serialized) struct RecordingTests {
    func scratch() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("matrix-rec-\(UUID().uuidString)") }

    @Test(arguments: [VideoCodec.h264, .hevc])
    func aRecorderWritesAPlayablePrivateFile(codec: VideoCodec) async throws {
        let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecordingStore(directory: dir.appendingPathComponent("recordings"))
        let recorder = StreamRecorder(store: store, target: "office/../pc", display: "0")
        try encodeTestPattern(codec: codec, width: 320, height: 180, frames: 45, keyframeEvery: 15) { recorder.append($0, stream: 7, codec: codec) }
        recorder.finishAndWait()
        let files = recordings(in: store.directory)
        try #require(files.count == 1)
        // Named after the target and display, with nothing in the name that leads elsewhere.
        #expect(files[0].lastPathComponent.hasPrefix("office-..-pc_0_") && files[0].deletingLastPathComponent().resolvingSymlinksInPath() == store.directory.resolvingSymlinksInPath())
        #expect(mode(store.directory) == 0o700 && mode(files[0]) == 0o600)
        let found = try await inspect(files[0])
        #expect(found.size == CGSize(width: 320, height: 180))
        #expect(found.frames == 45 && found.keyframes == 3, "\(found)")
        #expect(found.seconds > 1.3 && found.seconds < 1.7, "\(found.seconds) s")
        let picture = try await firstPicture(files[0])
        #expect(picture.width == 320 && picture.height == 180)
    }

    @Test func aRecordingBeginsAtAKeyframeAndRollsWhenTheStreamChanges() async throws {
        let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecordingStore(directory: dir)
        let recorder = StreamRecorder(store: store, target: "t", display: "d")
        final class Frames: @unchecked Sendable { var all = [EncodedFrame]() }
        let first = Frames(), second = Frames()
        try encodeTestPattern(codec: .h264, width: 320, height: 180, frames: 20) { first.all.append($0) }
        try encodeTestPattern(codec: .h264, width: 480, height: 270, frames: 10, startPts: 5_000_000) { second.all.append($0) }
        #expect(first.all[0].isKeyframe && !first.all[1].isKeyframe)
        // Joining in the middle: nothing can be written until a keyframe comes.
        for f in first.all.dropFirst(5) { recorder.append(f, stream: 1, codec: .h264) }
        store.queue.sync {}
        #expect(recordings(in: dir).isEmpty)
        for f in first.all { recorder.append(f, stream: 1, codec: .h264) }
        // The picture changed size, so viewers got a new stream: the recording continues in a new file.
        for f in second.all { recorder.append(f, stream: 2, codec: .h264) }
        recorder.finishAndWait()
        let files = recordings(in: dir)
        try #require(files.count == 2)
        let a = try await inspect(files[0]), b = try await inspect(files[1])
        #expect(a.frames == 20 && a.size == CGSize(width: 320, height: 180), "\(a)")
        #expect(b.frames == 10 && b.size == CGSize(width: 480, height: 270), "\(b)")
    }

    @Test func aLongRecordingIsSplitAtKeyframes() async throws {
        let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecordingStore(directory: dir)
        let recorder = StreamRecorder(store: store, target: "t", display: "d", segment: 0.9)
        try encodeTestPattern(codec: .h264, width: 320, height: 180, frames: 60, keyframeEvery: 15) { recorder.append($0, stream: 1, codec: .h264) }
        recorder.finishAndWait()
        var frames = [Int]()
        for f in recordings(in: dir) { frames.append(try await inspect(f).frames) }
        // Keyframes come every half second; a file is closed at the first one past 0.9 s.
        #expect(frames == [30, 30], "\(frames)")
    }

    @Test func retentionDeletesTheOldestFirstAndNeverTheFileBeingWritten() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func file(_ name: String, _ megabytes: Int64, hoursOld: Double) -> RecordingStore.File {
            RecordingStore.File(name: name, bytes: megabytes << 20, modified: now.addingTimeInterval(-hoursOld * 3600))
        }
        let files = [file("c", 10, hoursOld: 1), file("a", 10, hoursOld: 50), file("b", 10, hoursOld: 30), file("live", 10, hoursOld: 0)]
        func doomed(age: Double?, megabytes: Int64?, keeping: Set<String> = ["live"]) -> [String] {
            RecordingStore.filesToDelete(files, keeping: keeping, maxAge: age.map { $0 * 3600 }, maxBytes: megabytes.map { $0 << 20 }, now: now)
        }
        #expect(doomed(age: nil, megabytes: nil).isEmpty)
        #expect(doomed(age: 40, megabytes: nil) == ["a"])
        #expect(doomed(age: 24, megabytes: nil) == ["a", "b"])
        #expect(doomed(age: nil, megabytes: 40).isEmpty)
        #expect(doomed(age: nil, megabytes: 35) == ["a"])
        #expect(doomed(age: nil, megabytes: 15) == ["a", "b", "c"])
        #expect(doomed(age: nil, megabytes: 5) == ["a", "b", "c"])             // the live file stays, whatever its size
        #expect(doomed(age: 0.5, megabytes: 5, keeping: []) == ["a", "b", "c", "live"])
        #expect(doomed(age: 40, megabytes: 25) == ["a", "b"])                   // both limits at once

        // And on a real directory.
        let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecordingStore(directory: dir, maxAge: 86_400, maxBytes: 2500)
        let live = try store.queue.sync { try store.newFile(target: "t", display: "0") }
        func put(_ name: String, daysOld: Double, bytes: Int = 1000) throws {
            let url = dir.appendingPathComponent(name)
            try Data(count: bytes).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-daysOld * 86_400)], ofItemAtPath: url.path)
        }
        try put(live.lastPathComponent, daysOld: 3)
        try put("old.mp4", daysOld: 2); try put("one.mp4", daysOld: 0.3); try put("two.mp4", daysOld: 0.2); try put("three.mp4", daysOld: 0.1)
        try put("notes.txt", daysOld: 9); try put(".hidden.mp4", daysOld: 9)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link.mp4"), withDestinationURL: dir.appendingPathComponent("notes.txt"))
        // Too old goes; then the oldest until the rest (the live file included) fits in 2500 bytes.
        #expect(store.pruneNow() == ["old.mp4", "one.mp4", "two.mp4"])
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(left == [".hidden.mp4", "link.mp4", live.lastPathComponent, "notes.txt", "three.mp4"].sorted())
        store.queue.sync { store.release(live) }
        #expect(store.pruneNow() == [live.lastPathComponent])
    }

    @Test func recordingLimitsComeFromTheConfiguration() throws {
        let json = #"{"targets":[{"id":"a","source":{"kind":"test"},"record":true}],"recording":{"dir":"/tmp/x","maxAgeDays":7,"maxGB":0.5}}"#
        let c = try JSONDecoder().decode(ServerConfig.self, from: Data(json.utf8))
        #expect(c.targets[0].record && c.recording == RecordingConfig(dir: "/tmp/x", maxAgeDays: 7, maxGB: 0.5))
        let store = RecordingStore(config: c.recording, stateDirectory: URL(fileURLWithPath: "/state"))
        #expect(store.directory.path == "/tmp/x" && store.maxAge == 7 * 86_400 && store.maxBytes == 536_870_912)
        let byDefault = RecordingStore(config: nil, stateDirectory: URL(fileURLWithPath: "/state"))
        #expect(byDefault.directory.path == "/state/recordings" && byDefault.maxAge == 30 * 86_400 && byDefault.maxBytes == 20 << 30)
        let unlimited = RecordingStore(config: RecordingConfig(maxAgeDays: 0, maxGB: 0), stateDirectory: URL(fileURLWithPath: "/state"))
        #expect(unlimited.maxAge == nil && unlimited.maxBytes == nil)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(RecordingConfig.self, from: Data(#"{"maxGB":-1}"#.utf8)) }
        #expect(try JSONDecoder().decode(ServerConfig.self, from: Data(#"{"targets":[{"id":"a","source":{"kind":"test"}}]}"#.utf8)).targets[0].record == false)
    }

    @Test func recordingIsStartedByAControllerAndEveryoneWatchingIsTold() async throws {
        let h = try Harness(); defer { h.tearDown() }
        let log = LogLines()
        h.server.configure { $0.log = { log.add($0) } }
        let (c, seen) = h.client("admin", token: h.server.createPairingToken())
        let (v, seenV) = h.client("watcher", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil && seenV.first(welcome) != nil })
        try h.makeViewOnly("watcher")
        let before = try #require(seenV.first(welcome)).targets[0]
        #expect(before.canRecord == true && before.recording == false && before.displays?.first?.recording == false)

        v.send(.record(RecordRequest(tid: 1, on: true)))                    // may only watch
        #expect(await waitUntil { errorCodes(seenV) == ["no_control"] })
        v.send(.subscribe(Subscribe(tid: 1, codecs: [.h264])))
        #expect(await waitUntil { seenV.frames.count > 5 })
        c.send(.record(RecordRequest(tid: 1, on: true, display: "nope")))
        #expect(await waitUntil { errorCodes(seen) == ["no_display"] })

        // The one who asked is not even watching; the one who is watching is told all the same.
        c.send(.record(RecordRequest(tid: 1, on: true)))
        #expect(await waitUntil { seenV.last(targetInfo)?.recording == true && seen.last(targetInfo)?.recording == true })
        #expect(seenV.last(targetInfo)?.displays?.first?.recording == true)
        // Someone connecting later learns it from the welcome.
        let (late, seenLate) = h.client("late", token: h.server.createPairingToken())
        defer { late.close() }
        #expect(await waitUntil { seenLate.first(welcome)?.targets.first?.recording == true })
        let dir = h.dir.appendingPathComponent("recordings")
        #expect(await waitUntil { !recordings(in: dir).isEmpty })
        // The viewer leaves; the recording carries on without anyone watching.
        let viewerFrames = seenV.frames.count
        v.send(.unsubscribe(TargetRef(tid: 1)))
        try await Task.sleep(nanoseconds: 700_000_000)
        c.send(.record(RecordRequest(tid: 1, on: false)))
        #expect(await waitUntil { seenV.last(targetInfo)?.recording == false && seen.last(targetInfo)?.displays?.first?.recording == false })
        #expect(await waitUntil { log.all.contains { $0.hasPrefix("recorded t1_0_") } })
        let files = recordings(in: dir)
        try #require(files.count == 1)
        #expect(mode(dir) == 0o700 && mode(files[0]) == 0o600)
        let found = try await inspect(files[0])
        // It shares the viewer's stream (the codec the viewer chose, nothing encoded twice) and outlasts it.
        #expect(found.size == CGSize(width: 640, height: 360) && found.frames > 30 && found.seconds > 0.7, "\(found), viewer saw \(viewerFrames)")
        _ = try await firstPicture(files[0])
        #expect(log.all.contains { $0.contains("(admin): recording of target t1 started") } && log.all.contains { $0.contains("(admin): recording of target t1 stopped") })
        // With the recorder and the viewer gone the source has stopped.
        #expect(await waitUntil { h.server.status().viewers.allSatisfy { $0.viewing.isEmpty } })
    }

    @Test func aTargetRecordedAlwaysIsRecordedWithNobodyWatchingAndCannotBeStopped() async throws {
        let h = try Harness(targets: [TargetConfig(id: "audit", name: "Audit", source: SourceConfig(kind: "test", width: 320, height: 180, fps: 30), serial: "sim", record: true)],
                            recording: RecordingConfig(enabled: false, keyframeSeconds: 0.5))
        defer { h.tearDown() }
        let dir = h.dir.appendingPathComponent("recordings")
        #expect(await waitUntil { !recordings(in: dir).isEmpty })
        let (c, seen) = h.client("admin", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        let t = try #require(seen.first(welcome)).targets[0]
        #expect(t.recording == true && t.canRecord == false)
        c.send(.record(RecordRequest(tid: 1, on: false)))
        #expect(await waitUntil { errorCodes(seen) == ["no_recording"] })
        try await Task.sleep(nanoseconds: 1_800_000_000)
        #expect(h.server.status().targets[0].recording == true)
        h.server.stop()                                                       // completes the file
        let files = recordings(in: dir)
        try #require(files.count == 1)
        let found = try await inspect(files[0])
        // Keyframes at the configured interval, so that the file can be searched and split.
        #expect(found.frames > 30 && found.keyframes >= 3, "\(found)")
    }

    @Test func viewersCannotRecordWhereTheServerForbidsIt() async throws {
        let h = try Harness(recording: RecordingConfig(enabled: false)); defer { h.tearDown() }
        let (c, seen) = h.client("admin", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        #expect(seen.first(welcome)?.targets.first?.canRecord == false)
        c.send(.record(RecordRequest(tid: 1, on: true)))
        #expect(await waitUntil { errorCodes(seen) == ["no_recording"] })
        #expect(seen.last(targetInfo)?.recording != true && recordings(in: h.dir.appendingPathComponent("recordings")).isEmpty)
    }
}

/// A HID link for a target with several displays, recording which one it was pointed at.
final class DisplayLink: HIDLink, DisplaySelecting, @unchecked Sendable {
    let bridge = SimulatedBridge()
    private let lock = NSLock(); private var _selected = [Int]()
    var selected: [Int] { lock.lock(); defer { lock.unlock() }; return _selected }
    var onBytes: ((Data) -> Void)? { get { bridge.onBytes } set { bridge.onBytes = newValue } }
    func write(_ data: Data) { bridge.write(data) }
    func selectDisplay(_ index: Int) { lock.lock(); _selected.append(index); lock.unlock() }
}

@Suite(.serialized) struct DisplayTests {
    static let two = [SourceConfig(kind: "test", width: 640, height: 360, fps: 30, id: "left", name: "Left"),
                      SourceConfig(kind: "test", width: 320, height: 180, fps: 30, id: "right", name: "Right",
                                   pointer: PointerRegion(x: 0.5, y: 0, width: 0.5, height: 1))]

    @Test func aTargetIsConfiguredWithOneSourceOrSeveral() throws {
        func target(_ json: String) throws -> TargetConfig { try JSONDecoder().decode(TargetConfig.self, from: Data(json.utf8)) }
        // The form every existing configuration uses.
        let one = try target(#"{"id":"a","source":{"kind":"screen","device":"main"}}"#)
        #expect(one.sources.count == 1 && one.source.kind == "screen" && one.displayID(0) == "0" && one.displayName(0) == "Display 1")
        let several = try target(#"{"id":"a","sources":[{"kind":"uvc","device":"Cam Link"},{"kind":"uvc","device":"HD60","id":"right","name":"Right monitor","pointer":{"x":0.5,"y":0,"width":0.5,"height":1}}]}"#)
        #expect(several.sources.count == 2 && several.source.device == "Cam Link")
        #expect((0..<2).map(several.displayID) == ["0", "right"] && (0..<2).map(several.displayName) == ["Display 1", "Right monitor"])
        #expect(several.sources[1].pointer == PointerRegion(x: 0.5, y: 0, width: 0.5, height: 1))
        // A source factory is handed one display at a time, as the target's only source.
        #expect(several.display(1).source.device == "HD60" && several.display(1).sources.count == 1 && several.display(1).id == "a")
        for bad in [#"{"id":"a"}"#, #"{"id":"a","sources":[]}"#, #"{"id":"a","source":{"kind":"test"},"sources":[{"kind":"test"}]}"#,
                    #"{"id":"a","sources":[{"kind":"test","id":"x"},{"kind":"test","id":"x"}]}"#, #"{"id":"a","sources":[{"kind":"test","id":"1"},{"kind":"test"}]}"#,
                    #"{"id":"a","source":{"kind":"test","pointer":{"x":0.6,"y":0,"width":0.5,"height":1}}}"#] {
            #expect(throws: DecodingError.self, "\(bad)") { try target(bad) }
        }
        // Written back the way it came, so an older server still reads a one-display file.
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(one)) as? [String: Any]
        #expect(written?["source"] != nil && written?["sources"] == nil)
        #expect(try target(String(data: JSONEncoder().encode(several), encoding: .utf8)!) == several)
        #expect(try target(String(data: JSONEncoder().encode(one), encoding: .utf8)!) == one)
    }

    @Test func aScreenSourceForAllDisplaysBecomesOnePerDisplay() throws {
        let config = ServerConfig(targets: [TargetConfig(id: "screen", name: "Mac", source: SourceConfig(kind: "screen", fps: 30, device: "all"), serial: "local"),
                                            TargetConfig(id: "pc", name: "PC", source: SourceConfig(kind: "uvc", device: "all"))])
        let expanded = config.expandingScreens([(id: 1, name: "Built-in Retina Display"), (id: 5, name: "DELL U2723QE")])
        let mac = expanded.targets[0]
        #expect(mac.sources.map(\.device) == ["1", "5"] && mac.sources.map(\.fps) == [30, 30])
        #expect((0..<2).map(mac.displayID) == ["1", "5"] && (0..<2).map(mac.displayName) == ["Built-in Retina Display", "DELL U2723QE"])
        #expect(expanded.targets[1] == config.targets[1])                    // only screens
        #expect(config.expandingScreens([]).targets[0].sources.map(\.device) == ["main"])
    }

    @Test func pointerPositionsAreMappedToTheDisplayShown() {
        let right = PointerRegion(x: 0.5, y: 0.25, width: 0.5, height: 0.5)
        #expect(right.map(x: 0, y: 0) == (16384, 8192))
        #expect(right.map(x: 32767, y: 32767) == (32767, 24575))
        #expect(right.map(x: 16384, y: 16384).x == 24576)
        #expect(right.map(x: 65535, y: 65535) == (32767, 24575))             // out of range is the far edge, not beyond it
        #expect(PointerRegion(x: 0, y: 0, width: 1, height: 1).map(x: 12345, y: 54) == (12345, 54))
    }

    @Test func aViewerWatchesOneDisplayAtATimeAndEachCapturesOnlyWhileWatched() async throws {
        final class Running: @unchecked Sendable {
            private let lock = NSLock(); private var on = Set<String>()
            func set(_ id: String, _ running: Bool) { lock.lock(); if running { on.insert(id) } else { on.remove(id) }; lock.unlock() }
            var ids: Set<String> { lock.lock(); defer { lock.unlock() }; return on }
        }
        final class Tracked: FrameSource {
            let inner: TestPatternSource, id: String, running: Running
            init(_ inner: TestPatternSource, _ id: String, _ running: Running) { self.inner = inner; self.id = id; self.running = running }
            var width: Int { inner.width }; var height: Int { inner.height }; var fps: Double { inner.fps }
            func start(_ handler: @escaping (CVPixelBuffer, UInt64) -> Void) throws { running.set(id, true); try inner.start(handler) }
            func stop() { inner.stop(); running.set(id, false) }
        }
        let running = Running()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("matrix-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = ServerConfig(port: 0, bitrate: 3_000_000, targets: [TargetConfig(id: "desk", name: "Desk", sources: DisplayTests.two, serial: "sim")])
        let server = MatrixServer(config: config, store: try ServerStore(directory: dir),
                                  sourceFactory: { t in
                                      // Each display arrives as its target's only source.
                                      precondition(t.sources.count == 1 && t.id == "desk")
                                      return Tracked(TestPatternSource(width: t.source.width!, height: t.source.height!, fps: 30, variants: 4), t.source.id!, running)
                                  },
                                  hidFactory: { _ in SimulatedBridge() })
        let port = try server.start(); defer { server.stop() }
        func client(_ name: String) -> (MatrixClient, Seen) {
            let c = MatrixClient(options: .init(host: "127.0.0.1", port: port, name: name, kind: "probe", identity: .generate(),
                                                pinnedServerKey: server.store.identity.keyID, pairToken: server.createPairingToken()))
            let seen = Seen()
            c.onControl = { seen.add($0) }; c.onVideo = { seen.add($0) }; c.connect()
            return (c, seen)
        }
        let (a, seenA) = client("a"), (b, seenB) = client("b")
        #expect(await waitUntil { seenA.first(welcome) != nil && seenB.first(welcome) != nil })
        let t = try #require(seenA.first(welcome)).targets[0]
        #expect(t.displays == [DisplayInfo(id: "left", name: "Left", video: VideoInfo(width: 640, height: 360, fps: 30), recording: false),
                               DisplayInfo(id: "right", name: "Right", video: VideoInfo(width: 320, height: 180, fps: 30), recording: false)])
        #expect(t.video == VideoInfo(width: 640, height: 360, fps: 30))      // what a viewer that knows nothing of displays shows
        #expect(running.ids.isEmpty)                                         // nobody watching: nothing captured

        // No display named: the first, as before there were several.
        a.send(.subscribe(Subscribe(tid: 1, codecs: [.h264])))
        #expect(await waitUntil { seenA.frames.count > 5 })
        let left = try #require(seenA.last(stream))
        #expect(left.display == "left" && left.width == 640 && running.ids == ["left"])

        b.send(.subscribe(Subscribe(tid: 1, codecs: [.h264], display: "right")))
        #expect(await waitUntil { seenB.frames.count > 5 })
        let right = try #require(seenB.last(stream))
        #expect(right.display == "right" && right.width == 320 && right.height == 180 && right.stream != left.stream)
        #expect(seenB.frames.allSatisfy { $0.stream == UInt16(right.stream) } && running.ids == ["left", "right"])

        // Switching is subscribing again: the old stream ends for this viewer, and its display stops capturing.
        a.send(.subscribe(Subscribe(tid: 1, codecs: [.h264], display: "right")))
        #expect(await waitUntil { seenA.last(stream)?.display == "right" && seenA.frames.contains { $0.stream == UInt16(right.stream) } })
        #expect(seenA.last(stream)?.stream == right.stream)                  // shared with the other viewer of that display
        #expect(await waitUntil { running.ids == ["right"] })
        let firstOnRight = try #require(seenA.frames.first { $0.stream == UInt16(right.stream) })
        #expect(firstOnRight.isKeyframe)
        let leftFrames = seenA.frames.filter { $0.stream == UInt16(left.stream) }.count
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(seenA.frames.filter { $0.stream == UInt16(left.stream) }.count == leftFrames)

        a.send(.subscribe(Subscribe(tid: 1, codecs: [.h264], display: "middle")))
        #expect(await waitUntil { errorCodes(seenA) == ["no_display"] })
        #expect(seenA.last(stream)?.display == "right")                      // a request that cannot be met changes nothing
        a.send(.unsubscribe(TargetRef(tid: 1))); b.send(.unsubscribe(TargetRef(tid: 1)))
        #expect(await waitUntil { running.ids.isEmpty })
    }

    @Test func theControllersPointerLandsOnTheDisplayItIsWatching() async throws {
        let link = DisplayLink()
        let h = try Harness(targets: [TargetConfig(id: "desk", name: "Desk", sources: DisplayTests.two, serial: "sim")], hid: { _ in link })
        defer { h.tearDown() }
        let (c, seen) = h.client("c", token: h.server.createPairingToken())
        #expect(await waitUntil { seen.first(welcome) != nil })
        c.send(.controlRequest(ControlRequest(tid: 1, force: false)))
        #expect(await waitUntil { seen.last(controlState)?.you == true })
        func positions() -> [String] {
            link.bridge.deliveredSnapshot().filter { $0.type == .mouseAbs }.map { r in
                let p = [UInt8](r.payload)
                return "\(Int(p[1]) | Int(p[2]) << 8),\(Int(p[3]) | Int(p[4]) << 8)"
            }
        }
        // Watching nothing yet: the first display, whose picture is the whole pointer space.
        c.send(.mouseAbs(x: 100, y: 200), tid: 1)
        #expect(await waitUntil { positions() == ["100,200"] })
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.h264], display: "right")))
        #expect(await waitUntil { seen.last(stream)?.display == "right" })
        // The right-hand display is the right half of the bridge's space.
        c.send(.mouseAbs(x: 0, y: 32767), tid: 1)
        #expect(await waitUntil { positions().last == "16384,32767" })
        c.send(.mouseAbs(x: 32767, y: 0), tid: 1)
        #expect(await waitUntil { positions().last == "32767,0" })
        // A link that serves several displays itself (this Mac's own) is told which one, each time it changes.
        #expect(link.selected.last == 1)
        c.send(.subscribe(Subscribe(tid: 1, codecs: [.h264])))
        #expect(await waitUntil { link.selected.last == 0 })
        c.send(.mouseAbs(x: 7, y: 9), tid: 1)
        #expect(await waitUntil { positions().last == "7,9" })
        // Someone else's choice of display does not move the controller's pointer.
        let (other, seenOther) = h.client("other", token: h.server.createPairingToken())
        #expect(await waitUntil { seenOther.first(welcome) != nil })
        let changes = link.selected.count
        other.send(.subscribe(Subscribe(tid: 1, codecs: [.h264], display: "right")))
        #expect(await waitUntil { seenOther.last(stream)?.display == "right" })
        #expect(link.selected.count == changes)
        // When control changes hands, so does the display the pointer is on.
        other.send(.controlRequest(ControlRequest(tid: 1, force: true)))
        #expect(await waitUntil { link.selected.last == 1 })
    }
}

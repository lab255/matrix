import Testing
import Foundation
@testable import MatrixProtocol

@Suite struct RecordTests {
    @Test func singleRecordRoundTrip() throws {
        let recs = Record.fragment(channel: .control, message: Data("hi".utf8))
        #expect(recs.count == 1)
        #expect(recs[0].hex == "00016869")
        var r = Reassembler()
        let out = try r.feed(recs[0])
        #expect(out?.channel == .control)
        #expect(out?.message == Data("hi".utf8))
    }

    @Test func emptyMessageStillProducesOneRecord() throws {
        let recs = Record.fragment(channel: .input, message: Data())
        #expect(recs.count == 1 && recs[0].hex == "0101")
        var r = Reassembler()
        #expect(try r.feed(recs[0])?.message.isEmpty == true)
    }

    @Test func fragmentsLargeMessageAndInterleavesChannels() throws {
        let big = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let video = Record.fragment(channel: .video, message: big)
        #expect(video.count == 4)
        #expect(video.allSatisfy { $0.count <= Record.maxPlaintext })
        let ctl = Record.fragment(channel: .control, message: Data("{}".utf8))[0]
        var r = Reassembler()
        #expect(try r.feed(video[0]) == nil)
        #expect(try r.feed(video[1]) == nil)
        #expect(try r.feed(ctl)?.message == Data("{}".utf8))   // another channel in the middle
        #expect(try r.feed(video[2]) == nil)
        let done = try r.feed(video[3])
        #expect(done?.channel == .video && done?.message == big)
    }

    @Test func exactMultipleOfMaxPayloadHasNoEmptyTail() {
        let recs = Record.fragment(channel: .video, message: Data(count: 20), maxPayload: 10)
        #expect(recs.count == 2)
        #expect(recs[0][1] == 0 && recs[1][1] == Record.flagFin)
    }

    @Test func rejectsBadRecords() {
        var r = Reassembler(maxMessageSize: 15)
        #expect(throws: RecordError.tooShort) { try r.feed(Data([0])) }
        #expect(throws: RecordError.unknownChannel(9)) { try r.feed(Data([9, 1])) }
        #expect(throws: RecordError.messageTooLarge) {
            for rec in Record.fragment(channel: .video, message: Data(count: 20), maxPayload: 10) { _ = try r.feed(rec) }
        }
    }
}

@Suite struct VideoTests {
    @Test func headerLayout() throws {
        let f = VideoFrame(stream: 0x0102, seq: 0x03040506, ptsMicros: 0x0708090a0b0c0d0e, flags: VideoFrame.flagKeyframe, payload: Data([0, 0, 0, 1, 0x40]))
        let d = f.encode()
        #expect(d.hex == "0102" + "03040506" + "0708090a0b0c0d0e" + "01" + "00" + "0000000140")
        #expect(try VideoFrame.decode(d) == f)
        #expect(f.isKeyframe)
    }
    @Test func audioPacketLayout() throws {
        let p = AudioPacket(stream: 0x0102, seq: 7, ptsMicros: 0x0a0b, payload: Data([0xfc, 0xff, 0xfe]))
        #expect(p.encode().hex == "0102" + "00000007" + "0000000000000a0b" + "0000" + "fcfffe")
        #expect(try AudioPacket.decode(p.encode()) == p)
        #expect(throws: ByteError.truncated) { try AudioPacket.decode(Data(count: 10)) }
    }
    @Test func truncatedHeaderThrows() {
        #expect(throws: ByteError.truncated) { try VideoFrame.decode(Data(count: 15)) }
    }
}

@Suite struct InputTests {
    @Test func roundTripsEveryEvent() throws {
        let events: [InputEvent] = [
            .keyDown(usage: 0x04), .keyUp(usage: 0xE1), .mouseAbs(x: 0, y: 32767), .mouseRel(dx: -5, dy: 300),
            .mouseButtons(mask: 0b101), .wheel(dy: -120, dx: 15), .consumer(usage: 0xE9, down: true), .releaseAll,
            .keyChar(usage: 0x1C, char: 0x1F600, base: 0x7A), .keyChar(usage: 0x2F, char: 0x5E, base: 0, dead: true),
        ]
        for e in events {
            let (tid, back) = try InputEvent.decode(e.encode(tid: 7))
            #expect(tid == 7 && back == e)
        }
    }
    @Test func wireLayout() {
        #expect(InputEvent.keyDown(usage: 0x04).encode(tid: 1).hex == "01" + "0001" + "0004")
        #expect(InputEvent.mouseRel(dx: -1, dy: 2).encode(tid: 2).hex == "04" + "0002" + "ffff" + "0002")
        #expect(InputEvent.releaseAll.encode(tid: 0).hex == "080000")
        #expect(InputEvent.keyChar(usage: 0x1C, char: 0x5A, base: 0x7A, dead: true).encode(tid: 3).hex == "09" + "0003" + "001c" + "0000005a" + "0000007a" + "01")
    }
    @Test func rejectsUnknownAndTruncated() {
        #expect(throws: ByteError.self) { try InputEvent.decode(Data([99, 0, 0])) }
        #expect(throws: ByteError.truncated) { try InputEvent.decode(Data([1, 0, 0, 0])) }
    }
}

@Suite struct ControlTests {
    @Test func jsonShape() throws {
        let m = ControlMessage.subscribe(Subscribe(tid: 3, codecs: [.hevc422, .h264]))
        #expect(String(decoding: try m.encodeJSON(), as: UTF8.self) == #"{"codecs":["hevc422","h264"],"t":"subscribe","tid":3}"#)
    }
    @Test func roundTripsEveryMessage() throws {
        let target = TargetInfo(tid: 1, id: "desk", name: "Desk PC", video: VideoInfo(width: 1920, height: 1080, fps: 60), hid: true, hidReady: false, controller: nil, layout: "us")
        let all: [ControlMessage] = [
            .hello(Hello(name: "probe", kind: "probe", pairToken: "abc")),
            .subscribe(Subscribe(tid: 1, codecs: [.hevc])), .unsubscribe(TargetRef(tid: 1)), .keyframe(TargetRef(tid: 1)),
            .controlRequest(ControlRequest(tid: 1, force: true)), .controlRelease(TargetRef(tid: 1)),
            .paste(Paste(tid: 1, text: "héllo\n", dryRun: true)), .pasteCancel(TargetRef(tid: 1)),
            .videoAck(VideoAck(stream: 2, seq: 99)),
            .welcome(Welcome(server: "matrix", clientId: "c1", tenant: "default", targets: [target])),
            .stream(StreamInfo(tid: 1, stream: 2, codec: .hevc422, width: 1920, height: 1080, fps: 60)),
            .streamEnd(TargetRef(tid: 1)), .control(ControlState(tid: 1, holder: "c1", you: true)),
            .pasteResult(PasteResult(tid: 1, typed: 5, unmappable: ["😀"], dryRun: true, cancelled: false)),
            .target(target), .leds(Leds(tid: 1, leds: 2)), .clipboard(ClipboardText(tid: 1, text: "x")),
            .clipboardSet(ClipboardText(tid: 1, text: "y")),
            .audioSubscribe(TargetRef(tid: 1)), .audioUnsubscribe(TargetRef(tid: 1)), .audio(AudioInfo(tid: 1, stream: 9)), .audioEnd(TargetRef(tid: 1)), .power(PowerAction(tid: 1, action: "press")),
            .error(ErrorInfo(code: "unauthorized", message: "not paired")),
            .ping(Ping(id: 1, ts: 12.5)), .pong(Pong(id: 1, ts: 12.5, st: 99)),
            .viewRate(ViewRate(tid: 1, maxFps: 30)),
            .accessCheck(AccessCheck(tid: 1, x: 5, y: 6)), .accessState(AccessState(tid: 1, decision: "ask", app: "Terminal", reason: "asked")),
            .layoutSet(LayoutChoice(tid: 1, layout: "de")),
            .viewQuality(ViewQuality(tid: 1, width: 1920, height: 1080, bitrate: 5_000_000, fixedSize: true)),
            .displayMode(DisplayModeRequest(tid: 1, display: "0", mode: DisplayMode(width: 1512, height: 982, hidpi: true))),
        ]
        var names = Set<String>()
        for m in all {
            #expect(try ControlMessage.decodeJSON(m.encodeJSON()) == m)
            names.insert(m.typeName)
        }
        #expect(names.count == all.count)
    }
    @Test func aViewRateOfNullMeansEveryFrameAndOldServersSayNothing() throws {
        let all = ControlMessage.viewRate(ViewRate(tid: 2, maxFps: nil))
        #expect(try ControlMessage.decodeJSON(all.encodeJSON()) == all)
        #expect(try ControlMessage.decodeJSON(Data(#"{"t":"view.rate","tid":2,"maxFps":null}"#.utf8)) == all)
        let old = Welcome(server: "m", clientId: "c1", tenant: "default", targets: [])
        #expect(!old.supports(ViewRate.feature))
        let new = Welcome(server: "m", clientId: "c1", tenant: "default", targets: [], features: [ViewRate.feature])
        #expect(try ControlMessage.decodeJSON(ControlMessage.welcome(new).encodeJSON()) == .welcome(new))
        #expect(new.supports(ViewRate.feature))
    }
    @Test func unknownTypeThrows() {
        #expect(throws: DecodingError.self) { try ControlMessage.decodeJSON(Data(#"{"t":"nope"}"#.utf8)) }
    }
}

@Suite struct ReassemblerLimitTests {
    @Test func serverLimitsRefuseWhatClientsNeverSend() throws {
        var r = Reassembler(limits: Reassembler.serverLimits)
        #expect(throws: RecordError.messageTooLarge) { try r.feed(Record.fragment(channel: .video, message: Data([1]))[0]) }
        #expect(throws: RecordError.messageTooLarge) { try r.feed(Record.fragment(channel: .audio, message: Data([1]))[0]) }
        #expect(throws: RecordError.messageTooLarge) { try r.feed(Record.fragment(channel: .input, message: Data(count: 65))[0]) }
        #expect(try r.feed(Record.fragment(channel: .input, message: Data(count: 8))[0])?.message.count == 8)
        #expect(try r.feed(Data([Channel.video.rawValue, 0])) == nil)          // an empty fragment is harmless
        // Control messages up to 1 MiB pass; one byte more does not.
        var out: Data?
        for rec in Record.fragment(channel: .control, message: Data(count: 1 << 20)) { out = try r.feed(rec)?.message ?? out }
        #expect(out?.count == 1 << 20)
        #expect(throws: RecordError.messageTooLarge) {
            for rec in Record.fragment(channel: .control, message: Data(count: (1 << 20) + 1)) { _ = try r.feed(rec) }
        }
    }

    @Test func manySmallFragmentsStayCheap() throws {
        var r = Reassembler()
        var first = Data([Channel.video.rawValue, 0]); first.append(Data(count: 60_000))
        for _ in 0..<200 { _ = try r.feed(first) }                               // 12 MB buffered
        let tiny = Data([Channel.video.rawValue, 0, 7])
        let start = Date()
        for _ in 0..<20_000 { _ = try r.feed(tiny) }                             // would copy 240 GB if each append copied the buffer
        #expect(Date().timeIntervalSince(start) < 2)
        #expect(try r.feed(Data([Channel.video.rawValue, 1]))?.message.count == 200 * 60_000 + 20_000)
    }
}

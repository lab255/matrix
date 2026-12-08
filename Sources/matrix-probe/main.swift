import Foundation
import CoreImage
import MatrixProtocol
import MatrixCrypto
import MatrixTransport
import MatrixMedia
import MatrixClient

// matrix-probe --link 'matrix://host:port?pk=..&token=..' [--identity file] [--codec hevc422,hevc,h264]
//              [--seconds 5] [--target tid] [--no-decode] [--paste text] [--audio] [--snapshot file.png] [--json]
// Headless client: connects, subscribes, decodes, and reports throughput and latency.

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: "--" + name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func die(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(2) }

let identity: DeviceIdentity
do { identity = try ClientIdentity.load(path: opt("identity") ?? "~/.matrix/probe.key") } catch { die("identity: \(error)") }
guard let link = opt("link"), let options = MatrixClient.Options(link: link, name: "probe", kind: "probe", identity: identity) else {
    die("usage: matrix-probe --link 'matrix://host:port?pk=<server key>&token=<pairing token>' [--seconds 5] [--codec hevc422,hevc,h264] [--paste text] [--json]")
}
let seconds = Double(opt("seconds") ?? "5") ?? 5
let codecs = (opt("codec") ?? "hevc422,hevc,h264").split(separator: ",").compactMap { VideoCodec(rawValue: String($0)) }
let decode = !args.contains("--no-decode")
func pct(_ v: [Double], _ p: Double) -> Double { v.isEmpty ? 0 : v.sorted()[min(v.count - 1, Int(Double(v.count) * p))] }

let client = MatrixClient(options: options)
var decoder: VideoDecoder?
var tid = Int(opt("target") ?? "") ?? 0
var streamInfo: StreamInfo?
var keyframeBytes = 0
var frames = 0, bytes = 0, keyframes = 0, gaps = 0, decodeErrors = 0, decoded = 0
var lastSeq: UInt32?
var netLatency = [Double](), totalLatency = [Double](), decodeTime = [Double]()
var firstFrameAt: UInt64 = 0, lastFrameAt: UInt64 = 0
var pasteResult: PasteResult?
var snapshot: CVPixelBuffer?, snapshotPath = ""
var audioPackets = 0, audioGaps = 0, audioBytes = 0, lastAudioSeq: UInt32?
var audioSamples = [Float]()
let opusDecoder = try? OpusDecoder()
var errors = [String]()
let started = hostMicros()

client.onWelcome = { w in
    if tid == 0 { tid = w.targets.first?.tid ?? 0 }
    guard w.targets.contains(where: { $0.tid == tid }) else { die("server offers no such target; targets: \(w.targets.map { "\($0.tid)=\($0.id)" })") }
    client.send(.subscribe(Subscribe(tid: tid, codecs: codecs)))
    if args.contains("--audio") { client.send(.audioSubscribe(TargetRef(tid: tid))) }
    if let text = opt("paste") {
        client.send(.controlRequest(ControlRequest(tid: tid, force: true)))
        client.send(.paste(Paste(tid: tid, text: text, dryRun: false)))
    }
}
client.onControl = { msg in
    switch msg {
    case .stream(let s):
        streamInfo = s
        if decode {
            decoder = VideoDecoder(codec: s.codec)
            decoder?.onFrame = { image, _ in
                decoded += 1
                // --snapshot file.png: keep the picture as it stands a second in, once quality has settled.
                if let path = opt("snapshot"), decoded == 60 || (decoded < 60 && snapshot == nil) { snapshot = image; snapshotPath = path }
            }
        }
    case .pasteResult(let r): pasteResult = r
    case .error(let e): errors.append("\(e.code): \(e.message)")
    default: break
    }
}
client.onVideo = { f in
    let now = hostMicros()
    if frames == 0 { firstFrameAt = now }
    lastFrameAt = now
    frames += 1; bytes += f.payload.count
    if f.isKeyframe { keyframeBytes += f.payload.count }
    if f.isKeyframe { keyframes += 1 }
    if let l = lastSeq, f.seq != l &+ 1 { gaps += 1 }
    lastSeq = f.seq
    // Latency figures are only meaningful when the probe runs on the server's machine (shared clock).
    netLatency.append(Double(Int64(clamping: now) - Int64(clamping: f.ptsMicros)) / 1000)
    if let d = decoder {
        do {
            try d.decode(annexB: f.payload, ptsMicros: f.ptsMicros)
            let done = hostMicros()
            decodeTime.append(Double(done - now) / 1000)
            totalLatency.append(Double(Int64(clamping: done) - Int64(clamping: f.ptsMicros)) / 1000)
        } catch { decodeErrors += 1 }
    }
}
client.onAudio = { p in
    audioPackets += 1; audioBytes += p.payload.count
    if let l = lastAudioSeq, p.seq != l &+ 1 { audioGaps += 1 }
    lastAudioSeq = p.seq
    if let b = try? opusDecoder?.decode(p.payload), audioSamples.count < 48_000 * 30 {
        audioSamples.append(contentsOf: UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength)))
    }
}
client.onClose = { reason in
    // Either way the run is over: say why instead of sitting out the timer.
    die("connection closed\(frames == 0 ? "" : " after \(frames) frames"): \(reason) \(errors.joined(separator: "; "))")
}
client.connect()

client.queue.asyncAfter(deadline: .now() + seconds) {
    let span = Double(lastFrameAt - firstFrameAt) / 1e6
    let result: [String: Any] = [
        "codec": streamInfo?.codec.rawValue ?? "", "width": streamInfo?.width ?? 0, "height": streamInfo?.height ?? 0,
        "frames": frames, "decoded": decoded, "decodeErrors": decodeErrors, "keyframes": keyframes, "seqGaps": gaps,
        "fps": span > 0 ? (Double(frames - 1) / span * 100).rounded() / 100 : 0,
        "mbps": span > 0 ? (Double(bytes) * 8 / span / 1e6 * 100).rounded() / 100 : 0,
        "firstFrameMs": frames > 0 ? Double(firstFrameAt - started) / 1000 : -1,
        "captureToReceiveMs": ["p50": pct(netLatency, 0.5), "p95": pct(netLatency, 0.95), "max": netLatency.max() ?? 0],
        "captureToDecodedMs": ["p50": pct(totalLatency, 0.5), "p95": pct(totalLatency, 0.95), "max": totalLatency.max() ?? 0],
        "decodeMs": ["p50": pct(decodeTime, 0.5), "p95": pct(decodeTime, 0.95)],
        "paste": pasteResult.map { ["typed": $0.typed, "unmappable": $0.unmappable, "cancelled": $0.cancelled] as [String: Any] } ?? [:],
        "errors": errors,
    ]
    if let image = snapshot {
        let ci = CIImage(cvPixelBuffer: image)
        let url = URL(fileURLWithPath: (snapshotPath as NSString).expandingTildeInPath)
        do {
            try CIContext().writePNGRepresentation(of: ci, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            print("snapshot: \(url.path)")
        } catch { errors.append("snapshot: \(error)") }
    }
    if args.contains("--json") {
        let data = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    } else {
        print("codec \(result["codec"]!) \(result["width"]!)x\(result["height"]!): \(frames) frames, \(result["fps"]!) fps, \(result["mbps"]!) Mbps, \(keyframes) keyframes, \(gaps) gaps, \(decodeErrors) decode errors")
        print(String(format: "capture -> received  p50 %.2f  p95 %.2f  max %.2f ms", pct(netLatency, 0.5), pct(netLatency, 0.95), netLatency.max() ?? 0))
        if keyframes > 0 { print("keyframes average \(keyframeBytes / keyframes / 1000) kB; other frames average \((bytes - keyframeBytes) / max(1, frames - keyframes)) bytes") }
        if decode { print(String(format: "capture -> decoded   p50 %.2f  p95 %.2f  max %.2f ms (decode p50 %.2f)", pct(totalLatency, 0.5), pct(totalLatency, 0.95), totalLatency.max() ?? 0, pct(decodeTime, 0.5))) }
        if args.contains("--audio") {
            var crossings = 0
            let tail = audioSamples.dropFirst(min(audioSamples.count, 9600))
            for (a, b) in zip(tail, tail.dropFirst()) where a <= 0 && b > 0 { crossings += 1 }
            let hz = tail.isEmpty ? 0 : Double(crossings) / (Double(tail.count) / 48_000)
            print(String(format: "audio: %d packets, %d gaps, %.0f kbit/s, dominant frequency about %.0f Hz", audioPackets, audioGaps,
                         Double(audioBytes) * 8 / max(1, seconds) / 1000, hz))
        }
        if let p = pasteResult { print("paste: typed \(p.typed), unmappable \(p.unmappable), cancelled \(p.cancelled)") }
        if !errors.isEmpty { print("errors: \(errors)") }
    }
    exit(frames > 0 && decodeErrors == 0 ? 0 : 1)
}
dispatchMain()

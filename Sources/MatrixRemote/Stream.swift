import CoreMedia
import AVFoundation
import MatrixProtocol
import MatrixTransport
import MatrixClient
import MatrixPlayback

/// Where decoded-on-display video goes: a display layer's renderer, or a stand-in in tests.
/// Called on the connection's queue.
public protocol PictureSink: AnyObject {
    func show(_ sample: CMSampleBuffer)
    /// - Parameter blank: also take down the picture on show.
    func flush(blank: Bool)
    var failed: Bool { get }
}

/// The video and sound of one connection. Everything here runs on the connection's own queue:
/// going through the main queue would cost each frame its turn behind the interface.
final class StreamPipe: @unchecked Sendable {
    private let sink: PictureSink
    private weak var client: MatrixClient?
    private var info: StreamInfo?
    private var builder: SampleBufferBuilder?
    private var shown = false
    var audioStream: Int?
    var player: AudioPlayer?
    /// The first picture of a stream is up.
    var onPicture: (() -> Void)?

    init(sink: PictureSink, client: MatrixClient) { self.sink = sink; self.client = client }

    func begin(_ s: StreamInfo) {
        info = s; builder = SampleBufferBuilder(codec: s.codec); shown = false
        sink.flush(blank: false)
    }

    /// Another screen is coming: showing one machine while working another would be dangerous.
    func blank() { info = nil; builder = nil; shown = false; sink.flush(blank: true) }

    func video(_ f: VideoFrame) {
        guard let builder, let info, Int(f.stream) == info.stream else { return }
        if sink.failed {
            // The decoder gave up: start again from a keyframe.
            sink.flush(blank: false)
            if !f.isKeyframe { client?.send(.keyframe(TargetRef(tid: info.tid))); return }
        }
        guard let (sample, _) = try? builder.makeSampleBuffer(annexB: f.payload, ptsMicros: f.ptsMicros) else {
            client?.send(.keyframe(TargetRef(tid: info.tid))); return
        }
        // Each frame is shown the moment it is decoded: there is no playback clock.
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(list) > 0 {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        sink.show(sample)
        if !shown { shown = true; onPicture?() }
    }

    func audio(_ p: AudioPacket) {
        guard let audioStream, Int(p.stream) == audioStream else { return }
        player?.play(p.payload)
    }
}

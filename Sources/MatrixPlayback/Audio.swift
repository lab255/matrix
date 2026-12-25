import Foundation
import AVFoundation

/// Audio is carried as Opus: 48 kHz stereo, one 20 ms packet per message.
public enum AudioFormats {
    public static let sampleRate = 48_000.0
    public static let channels: AVAudioChannelCount = 2
    /// Samples per channel in one packet (20 ms).
    public static let frameSize: AVAudioFrameCount = 960
    /// Uncompressed working format: 32-bit float, one buffer per channel.
    public static let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: channels, interleaved: false)!
    public static let opus: AVAudioFormat = {
        var d = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
                                            mFramesPerPacket: frameSize, mBytesPerFrame: 0, mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &d)!
    }()

    public static func buffer(frames: AVAudioFrameCount = frameSize) -> AVAudioPCMBuffer {
        let b = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: frames)!
        b.frameLength = frames
        return b
    }
}

public final class OpusDecoder {
    private let converter: AVAudioConverter

    public init() throws {
        guard let c = AVAudioConverter(from: AudioFormats.opus, to: AudioFormats.pcm) else { throw MediaError.source("no Opus decoder available") }
        converter = c
    }

    /// Decode one packet into 20 ms of audio (fewer samples for the first packets, while the decoder primes).
    public func decode(_ packet: Data) throws -> AVAudioPCMBuffer {
        guard !packet.isEmpty, packet.count <= 4000 else { throw MediaError.source("implausible Opus packet of \(packet.count) bytes") }
        let input = AVAudioCompressedBuffer(format: AudioFormats.opus, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
        input.byteLength = UInt32(packet.count); input.packetCount = 1
        input.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        let out = AVAudioPCMBuffer(pcmFormat: AudioFormats.pcm, frameCapacity: AudioFormats.frameSize * 4)!
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData
            return input
        }
        if let error { throw MediaError.source("Opus decode failed: \(error.localizedDescription)") }
        return out
    }
}

/// Plays the target's audio with as little buffering as stays glitch-free. `play` is called from
/// the network queue and completion callbacks arrive on audio threads, so the counters are locked.
public final class AudioPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let decoder = try? OpusDecoder()
    private let lock = NSLock()
    private var queued = 0                       // buffers scheduled and not yet played
    private var _packets = 0, _played = 0, _dropped = 0
    public var stats: (packets: Int, played: Int, dropped: Int) { lock.lock(); defer { lock.unlock() }; return (_packets, _played, _dropped) }
    public var volume: Float = 1 { didSet { engine.mainMixerNode.outputVolume = volume } }

    public init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: AudioFormats.pcm)
    }

    private var observer: NSObjectProtocol?
    private var catchingUp = false

    public func start() throws {
        engine.mainMixerNode.outputVolume = volume
        try engine.start()
        node.play()
        // The engine stops itself when the output device changes (headphones plugged in, AirPods connecting).
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.lock.lock(); self.queued = 0; self.catchingUp = false; self.lock.unlock()
            self.engine.connect(self.node, to: self.engine.mainMixerNode, format: AudioFormats.pcm)
            if (try? self.engine.start()) != nil { self.node.play() }
        }
    }

    public func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        node.stop(); engine.stop(); lock.lock(); queued = 0; lock.unlock()
    }

    public func play(_ packet: Data) {
        lock.lock(); _packets += 1; lock.unlock()
        guard engine.isRunning, let buffer = try? decoder?.decode(packet), buffer.frameLength > 0 else { return }
        lock.lock()
        // More than about 120 ms waiting means we have fallen behind. Skip packets until only the
        // usual cushion is left, so sound returns to being in step with the picture instead of
        // staying late by the size of the backlog.
        if queued > 6 { catchingUp = true }
        if catchingUp && queued <= 2 { catchingUp = false }
        if catchingUp { _dropped += 1; lock.unlock(); return }
        queued += 1
        lock.unlock()
        node.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.queued = max(0, self.queued - 1); self._played += 1; self.lock.unlock()
        }
    }
}

import Foundation
import AVFoundation
import MatrixTransport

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

public final class OpusEncoder {
    private let converter: AVAudioConverter

    public init(bitrate: Int = 96_000) throws {
        guard let c = AVAudioConverter(from: AudioFormats.pcm, to: AudioFormats.opus) else { throw MediaError.source("no Opus encoder available") }
        c.bitRate = bitrate
        converter = c
    }

    /// Encode one buffer of exactly `AudioFormats.frameSize` samples. Usually returns one packet.
    public func encode(_ buffer: AVAudioPCMBuffer) throws -> [Data] {
        let out = AVAudioCompressedBuffer(format: AudioFormats.opus, packetCapacity: 4, maximumPacketSize: max(1500, converter.maximumOutputPacketSize))
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData
            return buffer
        }
        if let error { throw MediaError.source("Opus encode failed: \(error.localizedDescription)") }
        guard let descriptions = out.packetDescriptions else { return [] }
        return (0..<Int(out.packetCount)).map { i in
            Data(bytes: out.data + Int(descriptions[i].mStartOffset), count: Int(descriptions[i].mDataByteSize))
        }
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

/// Collects samples of any block size and hands them out in packet-sized buffers.
public struct AudioChunker {
    private var left = [Float](), right = [Float]()
    public init() {}

    public mutating func append(left l: UnsafeBufferPointer<Float>, right r: UnsafeBufferPointer<Float>) {
        left.append(contentsOf: l); right.append(contentsOf: r)
        if left.count > 48_000 * 2 { left.removeFirst(left.count - 48_000); right.removeFirst(right.count - 48_000) }   // nobody is draining
    }

    /// Interleaved stereo float samples (L R L R …).
    public mutating func append(interleaved p: UnsafeBufferPointer<Float>) {
        var i = 0
        while i + 1 < p.count { left.append(p[i]); right.append(p[i + 1]); i += 2 }
    }

    public mutating func next() -> AVAudioPCMBuffer? {
        let n = Int(AudioFormats.frameSize)
        guard left.count >= n, right.count >= n else { return nil }
        let b = AudioFormats.buffer()
        left.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
        right.withUnsafeBufferPointer { b.floatChannelData![1].update(from: $0.baseAddress!, count: n) }
        left.removeFirst(n); right.removeFirst(n)
        return b
    }
}

/// Something that produces 20 ms stereo buffers in `AudioFormats.pcm` with capture timestamps.
public protocol AudioSource: AnyObject {
    func start(_ handler: @escaping (AVAudioPCMBuffer, UInt64) -> Void) throws
    func stop()
}

/// A steady tone, for testing the audio path without hardware or permissions.
public final class ToneSource: AudioSource {
    public let frequency: Double
    private let queue = DispatchQueue(label: "matrix.tone", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var phase = 0.0

    public init(frequency: Double = 440) { self.frequency = frequency }

    public func start(_ handler: @escaping (AVAudioPCMBuffer, UInt64) -> Void) throws {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let b = AudioFormats.buffer()
            let step = 2 * Double.pi * self.frequency / AudioFormats.sampleRate
            for i in 0..<Int(AudioFormats.frameSize) {
                let v = Float(sin(self.phase)) * 0.25
                self.phase += step
                b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v
            }
            if self.phase > 2_000_000 { self.phase = self.phase.truncatingRemainder(dividingBy: 2 * Double.pi) }
            handler(b, hostMicros())
        }
        timer = t; t.resume()
    }

    public func stop() { timer?.cancel(); timer = nil }
}

/// Audio from a capture device (the HDMI audio of a capture card). Needs the microphone permission,
/// which macOS grants to app bundles with a usage description.
public final class CaptureAudioSource: NSObject, AudioSource, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let device: AVCaptureDevice
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "matrix.audio.capture", qos: .userInteractive)
    private var chunker = AudioChunker()
    private var handler: ((AVAudioPCMBuffer, UInt64) -> Void)?

    public static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .microphone], mediaType: .audio, position: .unspecified).devices
    }

    /// - Parameter match: substring of the device name, or its unique ID.
    public init(match: String) throws {
        let all = CaptureAudioSource.devices()
        guard let d = all.first(where: { $0.uniqueID == match || $0.localizedName.localizedCaseInsensitiveContains(match) }) else {
            throw MediaError.source("no audio device matching \(match) (found: \(all.map(\.localizedName)))")
        }
        device = d
        super.init()
    }

    public func start(_ handler: @escaping (AVAudioPCMBuffer, UInt64) -> Void) throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw MediaError.source("microphone access (needed for capture-card audio) has not been granted to this app")
        }
        queue.sync { self.handler = handler; self.chunker = AudioChunker() }
        var started = false
        defer { if !started { stop() } }
        session.beginConfiguration()
        var committed = false
        defer { if !committed { session.commitConfiguration() } }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw MediaError.source("cannot attach \(device.localizedName)") }
        session.addInput(input)
        let output = AVCaptureAudioDataOutput()
        // Ask for exactly the working format, interleaved, so no further conversion is needed here.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: AudioFormats.sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw MediaError.source("cannot capture audio from \(device.localizedName)") }
        session.addOutput(output)
        session.commitConfiguration(); committed = true
        session.startRunning()
        started = true
    }

    public func stop() {
        session.stopRunning()
        for i in session.inputs { session.removeInput(i) }
        for o in session.outputs { session.removeOutput(o) }
        queue.sync { handler = nil }
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Only the format that was asked for is understood: interleaved 32-bit float stereo at 48 kHz.
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0, asbd.mBitsPerChannel == 32,
              asbd.mChannelsPerFrame == 2, asbd.mSampleRate == AudioFormats.sampleRate,
              let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        // Copied out, because a block buffer need not be one contiguous piece of memory.
        let length = CMBlockBufferGetDataLength(block)
        var samples = [Float](repeating: 0, count: length / 4)
        guard length >= 8, samples.withUnsafeMutableBytes({ CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }) == noErr else { return }
        samples.withUnsafeBufferPointer { chunker.append(interleaved: $0) }
        let now = hostMicros()
        while let b = chunker.next() { handler?(b, now) }
    }
}

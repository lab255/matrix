import Foundation

/// Codec identifiers used in `subscribe.codecs` and `stream.codec`, in server preference order.
public enum VideoCodec: String, Codable, CaseIterable, Sendable {
    case hevc422   // HEVC Main 4:2:2 10
    case hevc      // HEVC Main 4:2:0 8-bit
    case h264      // H.264 High 4:2:0 8-bit
}

/// One Opus packet on the audio channel: the same 16-byte header as a video frame, then the packet.
/// Packets are 20 ms of 48 kHz stereo. `seq` gaps mean packets were dropped; play on regardless.
public struct AudioPacket: Equatable, Sendable {
    public static let headerSize = 16
    public var stream: UInt16
    public var seq: UInt32
    /// Capture time of the packet's first sample on the server's monotonic clock, in microseconds.
    public var ptsMicros: UInt64
    public var payload: Data

    public init(stream: UInt16, seq: UInt32, ptsMicros: UInt64, payload: Data) {
        self.stream = stream; self.seq = seq; self.ptsMicros = ptsMicros; self.payload = payload
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: AudioPacket.headerSize + payload.count)
        w.u16(stream); w.u32(seq); w.u64(ptsMicros); w.u16(0); w.bytes(payload)
        return w.data
    }

    public static func decode(_ data: Data) throws -> AudioPacket {
        var r = ByteReader(data)
        let stream = try r.u16(), seq = try r.u32(), pts = try r.u64()
        _ = try r.u16()
        return AudioPacket(stream: stream, seq: seq, ptsMicros: pts, payload: r.rest())
    }
}

/// One encoded frame on the video channel: a 16-byte header followed by an Annex B access unit.
/// Keyframes carry their parameter sets in-band.
public struct VideoFrame: Equatable, Sendable {
    public static let headerSize = 16
    public static let flagKeyframe: UInt8 = 0x01
    /// Set on the first frame after the server skipped frames for this viewer.
    public static let flagDiscontinuity: UInt8 = 0x02

    public var stream: UInt16
    public var seq: UInt32
    /// Capture time on the server's monotonic clock, in microseconds.
    public var ptsMicros: UInt64
    public var flags: UInt8
    public var payload: Data

    public var isKeyframe: Bool { flags & VideoFrame.flagKeyframe != 0 }

    public init(stream: UInt16, seq: UInt32, ptsMicros: UInt64, flags: UInt8, payload: Data) {
        self.stream = stream; self.seq = seq; self.ptsMicros = ptsMicros; self.flags = flags; self.payload = payload
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: VideoFrame.headerSize + payload.count)
        w.u16(stream); w.u32(seq); w.u64(ptsMicros); w.u8(flags); w.u8(0); w.bytes(payload)
        return w.data
    }

    public static func decode(_ data: Data) throws -> VideoFrame {
        var r = ByteReader(data)
        let stream = try r.u16(), seq = try r.u32(), pts = try r.u64(), flags = try r.u8()
        _ = try r.u8()
        return VideoFrame(stream: stream, seq: seq, ptsMicros: pts, flags: flags, payload: r.rest())
    }
}

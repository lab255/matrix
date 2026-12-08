import Foundation

/// Protocol version carried in `hello`/`welcome`.
public enum MatrixVersion { public static let proto = 1 }

/// Logical channels multiplexed over one encrypted session. Messages on different channels may
/// interleave at record granularity; messages on the same channel never do.
public enum Channel: UInt8, CaseIterable, Sendable {
    case control = 0     // JSON control messages
    case input = 1       // binary input events
    case video = 2       // binary video frames
    case clipboard = 3   // reserved for large clipboard payloads
    case audio = 4       // reserved
}

/// A record is the unit that gets encrypted and sent as one transport message.
/// Plaintext layout: `channel u8 | flags u8 | payload`. A message is one or more consecutive
/// records on the same channel; the last one has `fin` set.
public enum Record {
    /// The session cipher limits a transport message to 65535 bytes including the 16-byte AEAD tag.
    public static let maxPlaintext = 65535 - 16
    public static let headerSize = 2
    public static let maxPayload = maxPlaintext - headerSize
    public static let flagFin: UInt8 = 0x01

    /// Split `message` into records ready for encryption.
    public static func fragment(channel: Channel, message: Data, maxPayload: Int = Record.maxPayload) -> [Data] {
        precondition(maxPayload > 0 && maxPayload <= Record.maxPayload)
        var out = [Data]()
        var offset = message.startIndex
        repeat {
            let end = min(offset + maxPayload, message.endIndex)
            var r = Data(capacity: headerSize + (end - offset))
            r.append(channel.rawValue)
            r.append(end == message.endIndex ? flagFin : 0)
            r.append(message[offset..<end])
            out.append(r)
            offset = end
        } while offset < message.endIndex
        return out
    }
}

public enum RecordError: Error, Equatable { case tooShort, unknownChannel(UInt8), messageTooLarge }

/// Rebuilds messages from records. One instance per direction of a session.
public struct Reassembler {
    private var partial: [Channel: Data] = [:]
    public let maxMessageSize: Int
    /// Per-channel size limits that override `maxMessageSize`. A limit of 0 refuses the channel.
    public var limits: [Channel: Int]
    public init(maxMessageSize: Int = 32 * 1024 * 1024, limits: [Channel: Int] = [:]) {
        self.maxMessageSize = maxMessageSize; self.limits = limits
    }

    /// Limits for the receiving side of a server: clients only send small control and input messages.
    public static let serverLimits: [Channel: Int] = [.control: 1 << 20, .input: 64, .video: 0, .clipboard: 0, .audio: 0]
    /// The same before a client has been admitted: all it has to say is `hello` and a pairing code,
    /// so a stranger cannot make the server buffer or parse more than this.
    public static let unadmittedLimits: [Channel: Int] = [.control: 4096, .input: 64, .video: 0, .clipboard: 0, .audio: 0]

    /// Feed one decrypted record. Returns a complete message when the record carries `fin`.
    public mutating func feed(_ record: Data) throws -> (channel: Channel, message: Data)? {
        guard record.count >= Record.headerSize else { throw RecordError.tooShort }
        let c = record[record.startIndex], flags = record[record.startIndex + 1]
        guard let channel = Channel(rawValue: c) else { throw RecordError.unknownChannel(c) }
        let payload = record[(record.startIndex + Record.headerSize)...]
        let fin = flags & Record.flagFin != 0
        let limit = limits[channel] ?? maxMessageSize
        guard (partial[channel]?.count ?? 0) + payload.count <= limit else { partial[channel] = nil; throw RecordError.messageTooLarge }
        if fin, partial[channel] == nil { return (channel, Data(payload)) }   // common single-record case
        // Append in place: taking a copy of the buffer here would make every record copy the whole message so far.
        partial[channel, default: Data()].append(payload)
        if fin { return (channel, partial.removeValue(forKey: channel)!) }
        return nil
    }
}

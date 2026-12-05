import Foundation

// Serial protocol between the server and the HID bridge microcontroller. See docs/hid-uart.md.
// A frame is `type u8 | seq u8 | payload (0...60 bytes) | crc8`, COBS-encoded, terminated by 0x00.
// Multi-byte fields inside payloads are little-endian, matching USB HID reports.

public enum COBS {
    /// Encode without the trailing zero delimiter.
    public static func encode(_ input: Data) -> Data {
        var out = Data(capacity: input.count + input.count / 254 + 1)
        var codeIndex = 0; var code: UInt8 = 1
        out.append(0)
        for b in input {
            if b == 0 {
                out[codeIndex] = code; codeIndex = out.count; out.append(0); code = 1
            } else {
                out.append(b); code += 1
                if code == 0xFF { out[codeIndex] = code; codeIndex = out.count; out.append(0); code = 1 }
            }
        }
        out[codeIndex] = code
        return out
    }

    /// Decode one frame (without the delimiter). Returns nil if the encoding is malformed.
    public static func decode(_ input: Data) -> Data? {
        var out = Data(capacity: input.count)
        var i = input.startIndex
        while i < input.endIndex {
            let code = Int(input[i]); if code == 0 { return nil }
            i += 1
            guard i + code - 1 <= input.endIndex else { return nil }
            for _ in 1..<code { if input[i] == 0 { return nil }; out.append(input[i]); i += 1 }
            if code != 0xFF && i < input.endIndex { out.append(0) }
        }
        return out
    }
}

/// CRC-8 with polynomial 0x07, initial value 0, no reflection (CRC-8/SMBUS).
public func crc8(_ data: Data) -> UInt8 {
    var crc: UInt8 = 0
    for b in data {
        crc ^= b
        for _ in 0..<8 { crc = (crc & 0x80) != 0 ? (crc << 1) ^ 0x07 : crc << 1 }
    }
    return crc
}

public enum UARTType: UInt8, Sendable {
    // host -> device
    case keyboard = 0x01      // mods u8, keys[6]
    case mouseAbs = 0x02      // buttons u8, x u16, y u16 (0...32767), wheel i8, pan i8
    case mouseRel = 0x03      // buttons u8, dx i8, dy i8, wheel i8, pan i8
    case consumer = 0x04      // usage u16 (0 releases)
    case heartbeat = 0x05     // empty; device answers with status
    case releaseAll = 0x06    // empty
    case vendorOut = 0x07     // up to 60 bytes for the target-side daemon
    case getInfo = 0x08       // empty
    case pulse = 0x09         // line u8 (0 power, 1 reset), duration u16 in ms (1...10000)
    // device -> host
    case ack = 0x81           // free report-queue slots u8; seq echoes the acknowledged frame
    case status = 0x82        // usbState u8, leds u8, bootProtocol u8, free u8
    case info = 0x83          // protocol u8, fwMajor u8, fwMinor u8, queueSize u8
    case vendorIn = 0x84      // up to 60 bytes from the target-side daemon
    case credit = 0x85        // free u8; sent when a slot frees up after the device advertised none
    case nak = 0x86           // reason u8; seq echoes the rejected frame
}

public enum UARTNakReason: UInt8, Sendable { case queueFull = 1, badLength = 2, unknownType = 3 }

public struct UARTFrame: Equatable, Sendable {
    public static let maxPayload = 60
    public var type: UInt8
    public var seq: UInt8
    public var payload: Data

    public init(type: UARTType, seq: UInt8, payload: Data = Data()) {
        self.type = type.rawValue; self.seq = seq; self.payload = payload
    }
    public init(rawType: UInt8, seq: UInt8, payload: Data) { self.type = rawType; self.seq = seq; self.payload = payload }

    /// Bytes to put on the wire, including the zero delimiter.
    public func wire() -> Data {
        precondition(payload.count <= UARTFrame.maxPayload)
        var raw = Data([type, seq]); raw.append(payload); raw.append(crc8(raw))
        var out = COBS.encode(raw); out.append(0)
        return out
    }

    /// Parse the bytes between two delimiters.
    public static func parse(_ encoded: Data) -> UARTFrame? {
        guard let raw = COBS.decode(encoded), raw.count >= 3, raw.count <= UARTFrame.maxPayload + 3 else { return nil }
        guard crc8(raw.dropLast()) == raw.last! else { return nil }
        return UARTFrame(rawType: raw[0], seq: raw[1], payload: Data(raw.dropFirst(2).dropLast()))
    }
}

/// Splits a serial byte stream into frames, dropping anything that fails COBS or CRC checks.
public struct UARTStreamDecoder {
    private var buf = Data()
    public private(set) var dropped = 0
    public init() {}

    public mutating func feed(_ bytes: Data) -> [UARTFrame] {
        var out = [UARTFrame]()
        for b in bytes {
            if b == 0 {
                if !buf.isEmpty { if let f = UARTFrame.parse(buf) { out.append(f) } else { dropped += 1 } }
                buf.removeAll(keepingCapacity: true)
            } else if buf.count < 80 {
                buf.append(b)
            } else {                      // overlong garbage: discard until the next delimiter
                buf = Data(repeating: 0xFF, count: 80)
            }
        }
        return out
    }
}

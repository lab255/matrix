import Foundation

/// Big-endian byte writer used by every binary codec in the protocol.
public struct ByteWriter {
    public private(set) var data = Data()
    public init(capacity: Int = 0) { data.reserveCapacity(capacity) }
    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func u16(_ v: UInt16) { data.append(UInt8(v >> 8)); data.append(UInt8(v & 0xff)) }
    public mutating func u32(_ v: UInt32) { u16(UInt16(v >> 16)); u16(UInt16(v & 0xffff)) }
    public mutating func u64(_ v: UInt64) { u32(UInt32(v >> 32)); u32(UInt32(v & 0xffff_ffff)) }
    public mutating func i16(_ v: Int16) { u16(UInt16(bitPattern: v)) }
    public mutating func bytes(_ d: Data) { data.append(d) }
}

public enum ByteError: Error, Equatable { case truncated, invalid(String) }

/// Big-endian byte reader. Throws `ByteError.truncated` instead of trapping on short input.
public struct ByteReader {
    private let data: Data
    private var pos: Int
    public init(_ data: Data) { self.data = data; self.pos = data.startIndex }
    public var remaining: Int { data.endIndex - pos }
    public mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw ByteError.truncated }
        defer { pos += 1 }; return data[pos]
    }
    public mutating func u16() throws -> UInt16 { let h = try u8(), l = try u8(); return UInt16(h) << 8 | UInt16(l) }
    public mutating func u32() throws -> UInt32 { let h = try u16(), l = try u16(); return UInt32(h) << 16 | UInt32(l) }
    public mutating func u64() throws -> UInt64 { let h = try u32(), l = try u32(); return UInt64(h) << 32 | UInt64(l) }
    public mutating func i16() throws -> Int16 { Int16(bitPattern: try u16()) }
    public mutating func rest() -> Data { defer { pos = data.endIndex }; return data.subdata(in: pos..<data.endIndex) }
}

public extension Data {
    init?(hex: String) {
        let s = hex.filter { !$0.isWhitespace }
        guard s.count % 2 == 0 else { return nil }
        var out = Data(capacity: s.count / 2); var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
            out.append(b); i = j
        }
        self = out
    }
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

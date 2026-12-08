import Foundation

/// An Ethernet hardware address, written `aa:bb:cc:dd:ee:ff` (or with dashes) in configuration.
public struct MACAddress: Equatable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let bytes: [UInt8]

    /// Nil unless `text` is exactly six two-digit hexadecimal groups, all joined by colons or all by dashes.
    public init?(_ text: String) {
        let separator: Character = text.contains("-") ? "-" : ":"
        let groups = text.split(separator: separator, omittingEmptySubsequences: false)
        guard groups.count == 6 else { return nil }
        var bytes = [UInt8]()
        for g in groups {
            guard g.utf8.count == 2, g.allSatisfy(\.isHexDigit), let b = UInt8(g, radix: 16) else { return nil }
            bytes.append(b)
        }
        self.bytes = bytes
    }

    public var description: String { bytes.map { String(format: "%02x", $0) }.joined(separator: ":") }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let text = try c.decode(String.self)
        guard let mac = MACAddress(text) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "\"\(text)\" is not a hardware address; write it like aa:bb:cc:dd:ee:ff")
        }
        self = mac
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }
}

/// Wake-on-LAN: a "magic packet" broadcast on the local network, which a sleeping or switched-off
/// machine's network card recognises by its own address and answers by powering the machine up.
public enum WakeOnLAN {
    /// Discard (9) is the port by convention; some firmware listens on echo (7) instead.
    public static let ports: [UInt16] = [9, 7]

    /// Six 0xFF bytes, then the address sixteen times.
    public static func magicPacket(_ mac: MACAddress) -> Data {
        var packet = Data(repeating: 0xFF, count: 6)
        for _ in 0..<16 { packet.append(contentsOf: mac.bytes) }
        return packet
    }

    /// Whether `text` is an IPv4 address in dotted form, which is what a broadcast address must be.
    public static func isIPv4(_ text: String) -> Bool {
        var a = in_addr()
        return inet_pton(AF_INET, text, &a) == 1
    }

    /// The broadcast address of every IPv4 interface that is up and has one, then the limited
    /// broadcast address. A magic packet does not cross routers, and the limited address alone only
    /// leaves by the default route, so a host with several networks sends on each of them.
    public static func broadcastAddresses() -> [String] {
        var found = [String]()
        var list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) == 0 {
            var p = list
            while let i = p {
                defer { p = i.pointee.ifa_next }
                let flags = Int32(i.pointee.ifa_flags)
                guard flags & IFF_UP != 0, flags & IFF_BROADCAST != 0, flags & IFF_LOOPBACK == 0,
                      let address = i.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                      let broadcast = i.pointee.ifa_dstaddr else { continue }
                var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                broadcast.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    var a = sin.pointee.sin_addr
                    inet_ntop(AF_INET, &a, &text, socklen_t(text.count))
                }
                let s = String(cString: text)
                if s != "0.0.0.0", !found.contains(s) { found.append(s) }
            }
            freeifaddrs(list)
        }
        return found + ["255.255.255.255"]
    }

    /// Send the magic packet for `mac` to `broadcast` (default: every local network, see
    /// `broadcastAddresses`) on each of `ports`, twice over since UDP may lose one.
    /// Returns how many datagrams were sent; throws if none could be.
    @discardableResult
    public static func send(_ mac: MACAddress, broadcast: String? = nil, ports: [UInt16] = WakeOnLAN.ports) throws -> Int {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        // Never wait for buffer space: a wake that cannot leave at once is reported, not queued.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let packet = magicPacket(mac)
        var sent = 0, lastError: Int32 = EHOSTUNREACH
        for _ in 0..<2 {
            for host in broadcast.map({ [$0] }) ?? broadcastAddresses() {
                for port in ports {
                    var to = sockaddr_in()
                    to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); to.sin_family = sa_family_t(AF_INET); to.sin_port = port.bigEndian
                    guard inet_pton(AF_INET, host, &to.sin_addr) == 1 else { lastError = EINVAL; continue }
                    let n = packet.withUnsafeBytes { bytes in
                        withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
                    }
                    if n == packet.count { sent += 1 } else { lastError = errno }
                }
            }
        }
        guard sent > 0 else { throw POSIXError(POSIXErrorCode(rawValue: lastError) ?? .EIO) }
        return sent
    }
}

import Foundation
import Network
import Observation
import MatrixProtocol
import MatrixCrypto
import MatrixClient

/// A Mac this device has paired with.
public struct SavedMac: Codable, Equatable, Identifiable, Sendable {
    /// The server's key, in hex: what it is known by, whatever its address.
    public var id: String
    public var name: String
    /// Where it was reached, the latest first.
    public var hosts: [String]
    public var port: UInt16
    public var tls: Bool
    /// Not "/" for one reached through a relay.
    public var path: String
    public var lastUsed: Date

    public init(id: String, name: String, hosts: [String], port: UInt16, tls: Bool, path: String = "/", lastUsed: Date) {
        self.id = id; self.name = name; self.hosts = hosts; self.port = port; self.tls = tls; self.path = path; self.lastUsed = lastUsed
    }
}

/// A Mac on the local network that says it can be used (`_matrix._tcp`).
public struct NearbyMac: Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String, host: String, port: UInt16, tls: Bool
    public init(id: String, name: String, host: String, port: UInt16, tls: Bool) { self.id = id; self.name = name; self.host = host; self.port = port; self.tls = tls }
}

/// Who this device is to the servers it connects to.
public struct RemoteDevice {
    public var name: String
    /// "iphone" or "ipad": shown in the list of devices on the Mac.
    public var kind: String
    public var identity: DeviceIdentity
    public init(name: String, kind: String, identity: DeviceIdentity) { self.name = name; self.kind = kind; self.identity = identity }
}

/// The ways to connect to a Mac, in the order to try them.
public enum Attempts {
    public static let defaultPort: UInt16 = 7341

    public static func saved(_ mac: SavedMac, nearby: NearbyMac?, as me: RemoteDevice) -> [MatrixClient.Options] {
        guard let key = Data(hex: mac.id), key.count == DeviceIdentity.keyIDLength else { return [] }
        var routes = mac.hosts.map { Route(host: $0, port: mac.port, tls: mac.tls, path: mac.path) }
        // Where it is right now comes first.
        if let n = nearby, n.id == mac.id {
            let here = Route.direct(host: n.host, port: n.port, tls: n.tls)
            routes.removeAll { $0 == here }; routes.insert(here, at: 0)
        }
        return routes.map {
            var o = MatrixClient.Options(route: $0, name: me.name, kind: me.kind, identity: me.identity, pinnedServerKey: key)
            o.trustsServerKey = true        // proved when it was paired
            o.pairRequest = true            // if it has forgotten this device it asks for a code
            return o
        }
    }

    /// Its key came over the local network, which anyone on it can write to: the code proves it.
    public static func nearby(_ mac: NearbyMac, as me: RemoteDevice) -> [MatrixClient.Options] {
        guard let key = Data(hex: mac.id) else { return [] }
        var o = MatrixClient.Options(host: mac.host, port: mac.port, name: me.name, kind: me.kind, identity: me.identity, pinnedServerKey: key, tls: mac.tls)
        o.pairRequest = true
        return [o]
    }

    /// Something typed in or opened: a pairing link, or an address. Empty if it is neither.
    public static func typed(_ text: String, as me: RemoteDevice) -> [MatrixClient.Options] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("://") {
            guard text.lowercased().hasPrefix("matrix://") else { return [] }
            return MatrixClient.Options(link: text, name: me.name, kind: me.kind, identity: me.identity).map { [$0] } ?? []
        }
        guard let a = address(text) else { return [] }
        return [true, false].map { tls in
            var o = MatrixClient.Options(host: a.host, port: a.port, name: me.name, kind: me.kind, identity: me.identity, tls: tls)
            o.pairRequest = true
            return o
        }
    }

    /// "mini.local", "192.168.1.20:7341", "[fd00::1]:7341" or a bare IPv6 address.
    public static func address(_ text: String) -> (host: String, port: UInt16)? {
        guard !text.isEmpty, text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil, !text.contains("/"), !text.contains("@") else { return nil }
        func port(_ s: Substring) -> UInt16? { UInt16(s).flatMap { $0 > 0 ? $0 : nil } }
        if text.hasPrefix("["), let end = text.firstIndex(of: "]") {
            let host = String(text[text.index(after: text.startIndex)..<end]), rest = text[text.index(after: end)...]
            guard IPv6Address(host) != nil else { return nil }
            if rest.isEmpty { return (host, defaultPort) }
            return rest.first == ":" ? port(rest.dropFirst()).map { (host, $0) } : nil
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 1 { return (text, defaultPort) }
        if parts.count == 2, !parts[0].isEmpty { return port(parts[1]).map { (String(parts[0]), $0) } }
        return IPv6Address(text) != nil ? (text, defaultPort) : nil
    }
}

/// The Macs this device has paired with, kept in a file only this app can read.
@MainActor @Observable public final class SavedMacs {
    public private(set) var macs = [SavedMac]()
    @ObservationIgnored private let url: URL

    public init(file: URL) {
        url = file
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: file), let list = try? dec.decode([SavedMac].self, from: data) { macs = list.sorted { $0.lastUsed > $1.lastUsed } }
    }

    /// Reached and let in: put it first, and keep the other addresses it has been reached at.
    public func remember(_ mac: SavedMac) {
        var mac = mac
        if let old = macs.first(where: { $0.id == mac.id }), old.path == mac.path {
            var seen = Set<String>()
            mac.hosts = Array((mac.hosts + old.hosts).filter { seen.insert($0.lowercased()).inserted }.prefix(5))
        }
        macs.removeAll { $0.id == mac.id }; macs.insert(mac, at: 0)
        save()
    }
    public func forget(_ id: String) { macs.removeAll { $0.id == id }; save() }

    private func save() {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try? PrivateFile.prepare(directory: url.deletingLastPathComponent())
        if let data = try? enc.encode(macs) { try? PrivateFile.write(data, to: url) }
    }
}

/// Looks for Macs on the local network.
@MainActor @Observable public final class NearbyMacs {
    public private(set) var macs = [NearbyMac]()
    /// Searching does not work, most likely because the Local Network permission was refused.
    public private(set) var blocked = false
    @ObservationIgnored private var browser: NWBrowser?
    public init() {}

    public func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_matrix._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap(Self.mac).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            MainActor.assumeIsolated { if let self, self.macs != found { self.macs = found } }
        }
        b.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: self?.blocked = false
                case .waiting, .failed: self?.blocked = true
                default: break
                }
            }
        }
        b.start(queue: .main)
        browser = b
    }
    public func stop() { browser?.cancel(); browser = nil }

    nonisolated private static func mac(_ r: NWBrowser.Result) -> NearbyMac? {
        guard case .service(let name, _, _, _) = r.endpoint, case .bonjour(let txt) = r.metadata,
              let pk = txt["pk"], let key = Data(hex: pk), key.count == DeviceIdentity.keyIDLength,
              let port = txt["port"].flatMap({ UInt16($0) }), let host = txt["host"] else { return nil }
        return NearbyMac(id: key.hex, name: name, host: host, port: port, tls: txt["tls"] == "1")
    }
}

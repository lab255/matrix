import Foundation
import MatrixProtocol
import MatrixCrypto

public struct SourceConfig: Codable, Equatable, Sendable {
    /// "test" (synthetic pattern), "file" (raw capture replay), "uvc" (capture card) or "screen" (this Mac's own display).
    public var kind: String
    public var width: Int?
    public var height: Int?
    public var fps: Double?
    /// Pixel format fourcc for test and uvc sources, for example "420v" or "yuvs".
    public var format: String?
    /// File path for "file"; device name substring or unique ID for "uvc"; for "screen", "main" (default),
    /// a display index (0, 1, …) or a CGDirectDisplayID.
    public var path: String?
    public var device: String?
    /// For "test": true shows a mostly static, desktop-like picture instead of the busy default.
    public var calm: Bool?
    /// For "test": true shows one picture that never changes.
    public var still: Bool?
    /// For "screen": draw the mouse pointer into the picture (default true).
    public var cursor: Bool?
    public init(kind: String, width: Int? = nil, height: Int? = nil, fps: Double? = nil, format: String? = nil, path: String? = nil, device: String? = nil, calm: Bool? = nil) {
        self.kind = kind; self.width = width; self.height = height; self.fps = fps; self.format = format; self.path = path; self.device = device; self.calm = calm
    }
}

public struct AudioConfig: Codable, Equatable, Sendable {
    /// "capture" (an audio input device, such as a capture card's HDMI audio) or "tone" (a test tone).
    public var kind: String
    /// For "capture": part of the device name, or its unique ID.
    public var device: String?
    /// For "tone": frequency in hertz.
    public var frequency: Double?
    public init(kind: String, device: String? = nil, frequency: Double? = nil) { self.kind = kind; self.device = device; self.frequency = frequency }
}

public struct TargetConfig: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var tenant: String
    public var source: SourceConfig
    /// Serial device of the HID bridge, "sim" for the built-in simulator, "local" for this Mac's own
    /// keyboard and pointer (with a "screen" source), or nil for view-only.
    public var serial: String?
    /// Keyboard layout the target is configured with, for paste-by-typing.
    public var layout: String
    /// Audio to offer alongside the video; nil for none.
    public var audio: AudioConfig?
    /// The HID bridge's power and reset lines are wired to this target's front-panel header.
    public var power: Bool
    public init(id: String, name: String, tenant: String = ServerConfig.defaultTenant, source: SourceConfig, serial: String? = nil, layout: String = "us",
                audio: AudioConfig? = nil, power: Bool = false) {
        self.id = id; self.name = name; self.tenant = tenant; self.source = source; self.serial = serial; self.layout = layout; self.audio = audio; self.power = power
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        tenant = try c.decodeIfPresent(String.self, forKey: .tenant) ?? ServerConfig.defaultTenant
        source = try c.decode(SourceConfig.self, forKey: .source)
        serial = try c.decodeIfPresent(String.self, forKey: .serial)
        layout = try c.decodeIfPresent(String.self, forKey: .layout) ?? "us"
        audio = try c.decodeIfPresent(AudioConfig.self, forKey: .audio)
        power = try c.decodeIfPresent(Bool.self, forKey: .power) ?? false
    }
}

public struct TLSConfig: Codable, Equatable, Sendable {
    /// PKCS#12 file holding the certificate and its private key.
    public var p12: String
    public var password: String
    public init(p12: String, password: String) { self.p12 = p12; self.password = password }
}

public struct RelayConfig: Codable, Equatable, Sendable {
    /// Base URL of the relay, for example `wss://matrix-relay.example.workers.dev`.
    public var url: String
    /// Shared secret the relay requires from hosts, if it is configured with one.
    public var secret: String?
    public init(url: String, secret: String? = nil) { self.url = url; self.secret = secret }
}

public struct ServerConfig: Codable, Equatable, Sendable {
    public static let defaultTenant = "default"
    public static let defaultPort: UInt16 = 7341

    public var name: String
    /// 0 picks a free port.
    public var port: UInt16
    public var bitrate: Int
    /// Seconds between typed keyboard reports during a paste.
    public var typingInterval: Double
    public var targets: [TargetConfig]
    /// Port for the browser client's files. Nil uses `port + 1`; 0 picks a free port.
    public var httpPort: UInt16?
    /// Directory holding the browser client. Nil disables the web server.
    public var webDir: String?
    /// When set, both listeners use TLS (`wss://` and `https://`), which browsers require off localhost.
    public var tls: TLSConfig?
    /// When set, the server also dials out to this relay so clients can reach it without an inbound port.
    public var relay: RelayConfig?

    public init(name: String = "matrix", port: UInt16 = ServerConfig.defaultPort, bitrate: Int = 20_000_000, typingInterval: Double = 0.008,
                targets: [TargetConfig], httpPort: UInt16? = nil, webDir: String? = nil, tls: TLSConfig? = nil) {
        self.name = name; self.port = port; self.bitrate = bitrate; self.typingInterval = typingInterval; self.targets = targets
        self.httpPort = httpPort; self.webDir = webDir; self.tls = tls
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "matrix"
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? ServerConfig.defaultPort
        bitrate = try c.decodeIfPresent(Int.self, forKey: .bitrate) ?? 20_000_000
        typingInterval = try c.decodeIfPresent(Double.self, forKey: .typingInterval) ?? 0.008
        targets = try c.decode([TargetConfig].self, forKey: .targets)
        httpPort = try c.decodeIfPresent(UInt16.self, forKey: .httpPort)
        webDir = try c.decodeIfPresent(String.self, forKey: .webDir)
        tls = try c.decodeIfPresent(TLSConfig.self, forKey: .tls)
        relay = try c.decodeIfPresent(RelayConfig.self, forKey: .relay)
    }
}

public struct ClientRecord: Codable, Equatable, Sendable {
    public enum Access: String, Codable, Sendable { case view, control }
    /// Static public key, hex.
    public var key: String
    public var name: String
    public var tenant: String
    public var pairedAt: Date
    /// What the client may do with the targets of its tenant. Absent means `control`, which is what
    /// pairing grants; `"access": "view"` in clients.json makes a client watch only.
    public var access: Access?
    public init(key: String, name: String, tenant: String, pairedAt: Date, access: Access? = nil) {
        self.key = key; self.name = name; self.tenant = tenant; self.pairedAt = pairedAt; self.access = access
    }
}

/// Every access decision goes through here, so multi-tenant rules have one home.
public enum Authorizer {
    public enum Action { case view, control }
    public static func can(_ client: ClientRecord, _ action: Action, _ target: TargetConfig) -> Bool {
        client.tenant == target.tenant && (action == .view || client.access != .view)
    }
}

/// Decides who a client is from what it proved in the handshake (its static key) and what it said
/// in `hello`. The server asks each of its authenticators in turn; a client none of them knows may
/// still enrol by pairing (a token or a code), which adds its key to the paired list.
/// Today the only authenticator is that list. An account service adds another, which accepts a
/// device certificate carried in `hello` and signed for the account, without touching sessions.
public protocol ClientAuthenticator {
    /// The client's record if this source vouches for it, nil if it does not know the client.
    /// Asked at `hello`, and again when trust is reloaded, to drop sessions that have lost it.
    func authenticate(key: Data, hello: Hello) -> ClientRecord?
}

/// Clients paired with this server: the keys in clients.json.
public struct PairedKeys: ClientAuthenticator {
    public let store: ServerStore
    public init(store: ServerStore) { self.store = store }
    public func authenticate(key: Data, hello: Hello) -> ClientRecord? { store.client(forKey: key) }
}

/// Persistent server state: the identity key and the list of paired clients.
public final class ServerStore {
    public let directory: URL
    public let identity: DeviceIdentity
    private var clients = [String: ClientRecord]()
    private let lock = NSLock()

    public init(directory: URL) throws {
        self.directory = directory
        // The key is the server's identity and the client list says who may control this machine:
        // neither is anyone else's to read, and the list must not be anyone else's to write.
        try PrivateFile.prepare(directory: directory)
        let keyURL = directory.appendingPathComponent("identity.key")
        if let raw = try? Data(contentsOf: keyURL), let id = DeviceIdentity(fileRepresentation: raw) {
            identity = id
            PrivateFile.tighten(keyURL)
        } else {
            // None yet, or a generation-1 (X25519) key: a new post-quantum identity. Every client
            // pairs again, since its pinned key no longer matches.
            identity = DeviceIdentity.generate()
            try PrivateFile.write(identity.fileRepresentation, to: keyURL)
        }
        PrivateFile.tighten(clientsURL)
        reload()
    }

    /// Read the paired-client list from disk again, for example after another process edited it.
    public func reload() {
        var fresh = [String: ClientRecord]()
        if let data = try? Data(contentsOf: clientsURL) {
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            // Only post-quantum key IDs: a client paired under generation 1 (an X25519 key) can never
            // connect again, so it is not listed as paired either.
            for c in (try? dec.decode([ClientRecord].self, from: data)) ?? [] where c.key.count == DeviceIdentity.keyIDLength * 2 { fresh[c.key] = c }
        }
        lock.lock(); clients = fresh; lock.unlock()
    }

    private var clientsURL: URL { directory.appendingPathComponent("clients.json") }

    public func client(forKey key: Data) -> ClientRecord? { lock.lock(); defer { lock.unlock() }; return clients[key.hex] }
    public var allClients: [ClientRecord] { lock.lock(); defer { lock.unlock() }; return clients.values.sorted { $0.pairedAt < $1.pairedAt } }

    @discardableResult
    public func pair(key: Data, name: String, tenant: String) throws -> ClientRecord {
        let record = ClientRecord(key: key.hex, name: name, tenant: tenant, pairedAt: Date())
        lock.lock(); var all = clients; lock.unlock()
        all[record.key] = record
        // Save first: a pairing that exists only in memory would vanish on restart.
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFile.write(try enc.encode(all.values.sorted { $0.pairedAt < $1.pairedAt }), to: clientsURL)
        lock.lock(); clients[record.key] = record; lock.unlock()
        return record
    }

    public func unpair(key: String) throws {
        lock.lock(); clients[key] = nil; let all = Array(clients.values); lock.unlock()
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFile.write(try enc.encode(all), to: clientsURL)
    }
}

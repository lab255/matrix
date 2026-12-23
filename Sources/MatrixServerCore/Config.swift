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
    /// a display index (0, 1, …), a CGDirectDisplayID, or "id:<n>" for the CGDirectDisplayID n and
    /// nothing else (a bare number that is both an index and an identifier is read as the index).
    public var path: String?
    public var device: String?
    /// For "test": true shows a mostly static, desktop-like picture instead of the busy default.
    public var calm: Bool?
    /// For "test": true shows one picture that never changes.
    public var still: Bool?
    /// For "screen": draw the mouse pointer into the picture (default true).
    public var cursor: Bool?
    /// For a target with several displays: this one's identifier (default: its position, "0", "1", …)
    /// and the name viewers show for it (default "Display 1", "Display 2", …).
    public var id: String?
    public var name: String?
    /// For a display of a target driven through a HID bridge: the part of the bridge's absolute
    /// pointer space this display occupies. Nil is all of it.
    public var pointer: PointerRegion?
    public init(kind: String, width: Int? = nil, height: Int? = nil, fps: Double? = nil, format: String? = nil, path: String? = nil, device: String? = nil, calm: Bool? = nil,
                id: String? = nil, name: String? = nil, pointer: PointerRegion? = nil) {
        self.kind = kind; self.width = width; self.height = height; self.fps = fps; self.format = format; self.path = path; self.device = device; self.calm = calm
        self.id = id; self.name = name; self.pointer = pointer
    }
}

/// A rectangle within a HID bridge's absolute pointer space, in fractions of its width and height.
/// The bridge is one absolute pointing device, and the target's system spreads it over a single
/// area: usually the primary display, on some systems the whole desktop. A display that is part of
/// that area says which part, so that a pointer position on its picture lands where it shows.
public struct PointerRegion: Codable, Equatable, Sendable {
    public var x: Double, y: Double, width: Double, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) { self.x = x; self.y = y; self.width = width; self.height = height }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        x = try c.decode(Double.self, forKey: .x); y = try c.decode(Double.self, forKey: .y)
        width = try c.decode(Double.self, forKey: .width); height = try c.decode(Double.self, forKey: .height)
        guard x >= 0, y >= 0, width > 0, height > 0, x + width <= 1.000001, y + height <= 1.000001 else {
            throw DecodingError.dataCorruptedError(forKey: .x, in: c, debugDescription: "a pointer region must lie within 0 to 1 on both axes")
        }
    }

    /// Where a position on this display's picture (0 to 32767 on each axis) is in the bridge's space.
    public func map(x px: UInt16, y py: UInt16) -> (x: UInt16, y: UInt16) {
        func axis(_ v: UInt16, _ origin: Double, _ extent: Double) -> UInt16 {
            UInt16(max(0, min(32767, ((origin + min(1, Double(v) / 32767) * extent) * 32767).rounded())))
        }
        return (axis(px, x, width), axis(py, y, height))
    }
}

/// Recording of targets' video on the server (see `StreamRecorder`).
public struct RecordingConfig: Codable, Equatable, Sendable {
    /// Clients with control access may start and stop recordings. Off unless asked for: a
    /// recording shows everything on the screen, and whether clients may make one is the server
    /// owner's decision. Targets with `"record": true` are recorded either way.
    public var enabled: Bool
    /// Where the files go. Nil is `recordings` in the server's state directory.
    public var dir: String?
    /// Recordings older than this many days are deleted; 0 keeps them whatever their age.
    public var maxAgeDays: Double
    /// When the recordings of one target together exceed this many gigabytes its oldest are deleted;
    /// 0 sets no limit. Each target has this much to itself, so recording one never costs another its files.
    public var maxGB: Double
    /// Nothing is recorded while the volume has less free space than this many gigabytes (or than
    /// a twentieth of its size, if that is less); 0 turns the check off.
    public var minFreeGB: Double
    /// A recording continues in a new file after this many minutes, so that old parts can be deleted.
    public var segmentMinutes: Double
    /// A stream being recorded gets a keyframe this often (seconds), which is where playback can
    /// seek to and where a new file can begin.
    public var keyframeSeconds: Double

    public init(enabled: Bool = false, dir: String? = nil, maxAgeDays: Double = 30, maxGB: Double = 20, minFreeGB: Double = 5, segmentMinutes: Double = 10, keyframeSeconds: Double = 10) {
        self.enabled = enabled; self.dir = dir; self.maxAgeDays = maxAgeDays; self.maxGB = maxGB; self.minFreeGB = minFreeGB
        self.segmentMinutes = segmentMinutes; self.keyframeSeconds = keyframeSeconds
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = RecordingConfig()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        dir = try c.decodeIfPresent(String.self, forKey: .dir)
        maxAgeDays = try c.decodeIfPresent(Double.self, forKey: .maxAgeDays) ?? d.maxAgeDays
        maxGB = try c.decodeIfPresent(Double.self, forKey: .maxGB) ?? d.maxGB
        minFreeGB = try c.decodeIfPresent(Double.self, forKey: .minFreeGB) ?? d.minFreeGB
        segmentMinutes = try c.decodeIfPresent(Double.self, forKey: .segmentMinutes) ?? d.segmentMinutes
        keyframeSeconds = try c.decodeIfPresent(Double.self, forKey: .keyframeSeconds) ?? d.keyframeSeconds
        guard maxAgeDays >= 0, maxGB >= 0, minFreeGB >= 0, segmentMinutes > 0, keyframeSeconds > 0 else {
            throw DecodingError.dataCorruptedError(forKey: .enabled, in: c, debugDescription: "recording limits cannot be negative, and segmentMinutes and keyframeSeconds must be above 0")
        }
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
    /// The target's displays, at least one: a Mac's screens, or one capture card per video output.
    /// Written as `"source": {…}` for one and `"sources": [{…}, …]` for several.
    public var sources: [SourceConfig]
    /// The first display, which is the whole target when it has only one.
    public var source: SourceConfig {
        get { sources[0] }
        set { sources[0] = newValue }
    }
    /// Serial device of the HID bridge, "sim" for the built-in simulator, "local" for this Mac's own
    /// keyboard and pointer (with a "screen" source), or nil for view-only.
    public var serial: String?
    /// Keyboard layout the target's system is set to: a built-in one, "mac:<name>", or a JSON file.
    /// Without one, US is assumed for typing text and keys go by position. The server's own Mac
    /// (`serial` "local") says what its layout is, whatever is written here.
    public var layout: String
    /// `layout` was given, not assumed.
    public var layoutKnown: Bool
    /// Audio to offer alongside the video; nil for none.
    public var audio: AudioConfig?
    /// The HID bridge's power and reset lines are wired to this target's front-panel header.
    public var power: Bool
    /// The target's network card, for Wake-on-LAN; nil if it cannot be woken that way.
    public var wakeMAC: MACAddress?
    /// Where to send the wake packet, for example "192.168.1.255". Nil is every network this host is on.
    public var wakeBroadcast: String?
    /// Record every display of this target for as long as the server runs.
    public var record: Bool

    public init(id: String, name: String, tenant: String = ServerConfig.defaultTenant, source: SourceConfig, serial: String? = nil, layout: String? = nil,
                audio: AudioConfig? = nil, power: Bool = false, wakeMAC: MACAddress? = nil, wakeBroadcast: String? = nil, record: Bool = false) {
        self.init(id: id, name: name, tenant: tenant, sources: [source], serial: serial, layout: layout, audio: audio, power: power,
                  wakeMAC: wakeMAC, wakeBroadcast: wakeBroadcast, record: record)
    }
    /// - Parameter sources: must not be empty.
    public init(id: String, name: String, tenant: String = ServerConfig.defaultTenant, sources: [SourceConfig], serial: String? = nil, layout: String? = nil,
                audio: AudioConfig? = nil, power: Bool = false, wakeMAC: MACAddress? = nil, wakeBroadcast: String? = nil, record: Bool = false) {
        precondition(!sources.isEmpty, "a target needs at least one source")
        self.id = id; self.name = name; self.tenant = tenant; self.sources = sources; self.serial = serial; self.layout = layout ?? "us"; layoutKnown = layout != nil; self.audio = audio; self.power = power
        self.wakeMAC = wakeMAC; self.wakeBroadcast = wakeBroadcast; self.record = record
    }

    private enum CodingKeys: String, CodingKey { case id, name, tenant, source, sources, serial, layout, audio, power, wakeMAC, wakeBroadcast, record }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        tenant = try c.decodeIfPresent(String.self, forKey: .tenant) ?? ServerConfig.defaultTenant
        if let several = try c.decodeIfPresent([SourceConfig].self, forKey: .sources) {
            guard !c.contains(.source) else {
                throw DecodingError.dataCorruptedError(forKey: .sources, in: c, debugDescription: "target \(id): give either \"source\" or \"sources\", not both")
            }
            guard !several.isEmpty else {
                throw DecodingError.dataCorruptedError(forKey: .sources, in: c, debugDescription: "target \(id): \"sources\" is empty")
            }
            sources = several
        } else {
            sources = [try c.decode(SourceConfig.self, forKey: .source)]
        }
        serial = try c.decodeIfPresent(String.self, forKey: .serial)
        layout = try c.decodeIfPresent(String.self, forKey: .layout) ?? "us"
        layoutKnown = c.contains(.layout)
        audio = try c.decodeIfPresent(AudioConfig.self, forKey: .audio)
        power = try c.decodeIfPresent(Bool.self, forKey: .power) ?? false
        wakeMAC = try c.decodeIfPresent(MACAddress.self, forKey: .wakeMAC)
        wakeBroadcast = try c.decodeIfPresent(String.self, forKey: .wakeBroadcast)
        record = try c.decodeIfPresent(Bool.self, forKey: .record) ?? false
        if let b = wakeBroadcast, !WakeOnLAN.isIPv4(b) {
            throw DecodingError.dataCorruptedError(forKey: .wakeBroadcast, in: c, debugDescription: "target \(id): \"\(b)\" is not an IPv4 broadcast address")
        }
        let ids = sources.indices.map(displayID)
        guard Set(ids).count == ids.count else {
            throw DecodingError.dataCorruptedError(forKey: .sources, in: c, debugDescription: "target \(id): two displays share an id")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(name, forKey: .name); try c.encode(tenant, forKey: .tenant)
        // One display is written the way it always was, so that an older server reads the file too.
        if sources.count == 1 { try c.encode(sources[0], forKey: .source) } else { try c.encode(sources, forKey: .sources) }
        try c.encodeIfPresent(serial, forKey: .serial); if layoutKnown { try c.encode(layout, forKey: .layout) }
        try c.encodeIfPresent(audio, forKey: .audio); try c.encode(power, forKey: .power)
        try c.encodeIfPresent(wakeMAC, forKey: .wakeMAC); try c.encodeIfPresent(wakeBroadcast, forKey: .wakeBroadcast)
        if record { try c.encode(record, forKey: .record) }
    }

    /// The identifier and name viewers know display `index` by.
    public func displayID(_ index: Int) -> String { sources[index].id ?? String(index) }
    public func displayName(_ index: Int) -> String { sources[index].name ?? "Display \(index + 1)" }

    /// This target with display `index` as its only source. Source factories are given this, so
    /// one that builds `source` builds the right display without knowing there are others.
    public func display(_ index: Int) -> TargetConfig {
        var one = self
        one.sources = [sources[index]]
        return one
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
    /// Limits and location for recordings; nil is the defaults (see `RecordingConfig`).
    public var recording: RecordingConfig?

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
        recording = try c.decodeIfPresent(RecordingConfig.self, forKey: .recording)
    }

    /// Replace each "screen" source whose `device` is "all" by one source per display in `displays`
    /// (identifier and name, main display first), so that one configuration fits whatever is plugged
    /// in when the server starts. With no display to be found, the main display stands in.
    /// Each source names its display as "id:<n>": a bare number would be read as a position among
    /// the displays first, and a display's identifier is often a small number too.
    public func expandingScreens(_ displays: [(id: UInt32, name: String)]) -> ServerConfig {
        var out = self
        for i in out.targets.indices {
            out.targets[i].sources = out.targets[i].sources.flatMap { s -> [SourceConfig] in
                guard s.kind == "screen", s.device == "all" else { return [s] }
                guard !displays.isEmpty else { var one = s; one.device = "main"; return [one] }
                return displays.map { d in
                    var one = s
                    one.device = "id:\(d.id)"; one.id = String(d.id); one.name = d.name
                    return one
                }
            }
        }
        return out
    }

    /// Things in the configuration that are allowed but probably not meant, in words for the
    /// person who wrote it. Said once, when the server starts.
    public var warnings: [String] {
        var out = [String]()
        for t in targets where t.sources.count > 1 {
            // One absolute pointing device, several pictures: without a region the server cannot
            // know which part of the bridge's space a display is.
            guard let serial = t.serial, serial != "local", serial != "sim" else { continue }
            let without = t.sources.indices.filter { t.sources[$0].pointer == nil }.map(t.displayID)
            guard !without.isEmpty else { continue }
            let see = "(see Several displays in docs/running.md)"
            if without.count == t.sources.count {
                out.append("target \(t.id): none of its \(t.sources.count) displays has a \"pointer\" region. The pointer follows the picture only on the display the target maps the HID bridge to; on the others use Capture Pointer, or give each source a \"pointer\" region \(see).")
            } else {
                out.append("target \(t.id): display\(without.count == 1 ? "" : "s") \(without.joined(separator: ", ")) \(without.count == 1 ? "has" : "have") no \"pointer\" region, so a pointer position there is spread over the bridge's whole space and lands somewhere else. Give every source a \"pointer\" region, or none \(see).")
            }
        }
        return out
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
    /// What it is: "native", "web" or "agent", as it said when it first connected. "agent" stays,
    /// whatever it says later, and puts it under the app rules for agents; the owner can set it.
    public var kind: String?
    public init(key: String, name: String, tenant: String, pairedAt: Date, access: Access? = nil, kind: String? = nil) {
        self.key = key; self.name = name; self.tenant = tenant; self.pairedAt = pairedAt; self.access = access; self.kind = kind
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
        // None yet, or a generation-1 (X25519) key: a new post-quantum identity, and every client
        // pairs again since its pinned key no longer matches. Anything else unreadable stops here.
        identity = try DeviceIdentity.loadOrCreate(at: directory.appendingPathComponent("identity.key"))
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
    public func pair(key: Data, name: String, tenant: String, kind: String? = nil) throws -> ClientRecord {
        // Pairing again does not shake off being known as an agent.
        let agent = client(forKey: key)?.kind == "agent"
        let record = ClientRecord(key: key.hex, name: name, tenant: tenant, pairedAt: Date(), kind: agent ? "agent" : kind)
        try save(record)
        return record
    }

    /// Change what a paired client may do or is known as. Nothing happens if it is not paired.
    public func update(key: String, _ change: (inout ClientRecord) -> Void) throws {
        lock.lock(); let known = clients[key]; lock.unlock()
        guard var record = known else { return }
        change(&record)
        if record != known { try save(record) }
    }

    private func save(_ record: ClientRecord) throws {
        lock.lock(); var all = clients; lock.unlock()
        all[record.key] = record
        // Save first: a pairing that exists only in memory would vanish on restart.
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFile.write(try enc.encode(all.values.sorted { $0.pairedAt < $1.pairedAt }), to: clientsURL)
        lock.lock(); clients[record.key] = record; lock.unlock()
    }

    // MARK: keyboard layouts chosen by clients, by target

    private var layoutsURL: URL { directory.appendingPathComponent("layouts.json") }
    public func chosenLayouts() -> [String: String] {
        (try? Data(contentsOf: layoutsURL)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }
    public func chooseLayout(_ layout: String?, target: String) throws {
        var all = chosenLayouts()
        all[target] = layout
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try PrivateFile.write(try enc.encode(all), to: layoutsURL)
    }

    public func unpair(key: String) throws {
        lock.lock(); clients[key] = nil; let all = Array(clients.values); lock.unlock()
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFile.write(try enc.encode(all), to: clientsURL)
    }
}

import Foundation

// Control messages are JSON objects with a "t" discriminator and the payload fields alongside it.

public struct Hello: Codable, Equatable, Sendable {
    public var v: Int
    public var name: String
    /// "native", "web" or "probe".
    public var kind: String
    /// One-time pairing token; only present the first time a client connects.
    public var pairToken: String?
    /// An unpaired client without a token asks to be paired; the server may ask a person at its
    /// screen to approve, showing a random code (`PairingCode.random`). Ignored for clients already paired.
    public var pairRequest: Bool?
    /// The client learnt the server's key from something it cannot trust (Bonjour, an address typed
    /// in): the server shows a code even if this client is paired already, so that the client can
    /// check, through the code exchange, that it reached the Mac whose screen the person is looking at.
    public var proveServer: Bool?
    public init(v: Int = MatrixVersion.proto, name: String, kind: String, pairToken: String? = nil, pairRequest: Bool? = nil, proveServer: Bool? = nil) {
        self.v = v; self.name = name; self.kind = kind; self.pairToken = pairToken; self.pairRequest = pairRequest; self.proveServer = proveServer
    }
}

public struct VideoInfo: Codable, Equatable, Sendable {
    public var width: Int, height: Int, fps: Double
    public init(width: Int, height: Int, fps: Double) { self.width = width; self.height = height; self.fps = fps }
}

/// One picture of a target: a display of a Mac, or one capture card of a machine with several outputs.
public struct DisplayInfo: Codable, Equatable, Sendable {
    /// Configured identifier, unique within the target; what `subscribe` names.
    public var id: String
    public var name: String
    /// Nil when this display has no video signal.
    public var video: VideoInfo?
    /// This display is being recorded on the server.
    public var recording: Bool?
    /// The resolutions this display can be set to with `display.mode`, largest first, for a client
    /// that may do so; absent where it cannot be set (a capture card shows what it is given).
    public var modes: [DisplayMode]?
    /// The one it has now, and whether that is a client's choice, to be undone when the client leaves.
    public var mode: DisplayMode?
    public var modeChosen: Bool?
    public init(id: String, name: String, video: VideoInfo?, recording: Bool? = nil, modes: [DisplayMode]? = nil, mode: DisplayMode? = nil, modeChosen: Bool? = nil) {
        self.id = id; self.name = name; self.video = video; self.recording = recording
        self.modes = modes; self.mode = mode; self.modeChosen = modeChosen
    }
}

public struct TargetInfo: Codable, Equatable, Sendable {
    /// Numeric handle used in binary messages; stable for the life of the connection.
    public var tid: Int
    /// Stable configured identifier.
    public var id: String
    public var name: String
    /// Nil when the target has no video signal.
    public var video: VideoInfo?
    /// Whether a HID bridge is configured, and whether it is currently responding.
    public var hid: Bool
    public var hidReady: Bool
    /// Client ID currently holding control, if any.
    public var controller: String?
    /// Keyboard layout assumed for paste-by-typing.
    public var layout: String
    /// The target-side clipboard daemon has been heard from, so `clipboard.set` will work.
    public var daemon: Bool
    /// The target has an audio source, so `audio.subscribe` will work.
    public var audio: Bool
    /// The bridge is wired to the target's power and reset buttons, so `power` will work.
    public var power: Bool
    // The fields below were added later and are optional, so that older peers still decode a target.
    /// `power` with `wake` will work: the server knows the target's network address, or the target
    /// is the server's own Mac, whose displays it can wake itself.
    public var wake: Bool?
    /// A power cycle is running on the server: "off" (holding the power button), "wait" or "on"
    /// (pressing it again). Absent when none is.
    public var powerStep: String?
    /// The target's displays, first the one `video` describes and `subscribe` shows by default.
    public var displays: [DisplayInfo]?
    /// `record` will work for the client being told: the server lets clients start and stop
    /// recordings, this target is not one it always records, and the client may do more than watch.
    public var canRecord: Bool?
    /// At least one display of the target is being recorded on the server.
    public var recording: Bool?
    /// The client being told may only watch this target: taking control, typing, the power
    /// buttons and recording would all be refused. Absent for a client that may control it.
    public var viewOnly: Bool?
    /// The server has just woken the server Mac's own displays (asked to, or because a viewer
    /// arrived or the controller used the keyboard or pointer) and is waiting for their picture to
    /// come back. Absent once it has, or after a few seconds if it does not.
    public var waking: Bool?
    /// How the server knows `layout`: "detected" (read from the target's own system), "configured",
    /// "chosen" (by a client, with `layout.set`) or "assumed" (nobody said; keys go by position).
    public var layoutSource: String?
    /// The app on the target's screen, while someone the server's app rules restrict is in control.
    public var app: AppOnScreen?
    public init(tid: Int, id: String, name: String, video: VideoInfo?, hid: Bool, hidReady: Bool, controller: String?, layout: String,
                daemon: Bool = false, audio: Bool = false, power: Bool = false, wake: Bool? = nil, powerStep: String? = nil,
                displays: [DisplayInfo]? = nil, canRecord: Bool? = nil, recording: Bool? = nil, viewOnly: Bool? = nil, waking: Bool? = nil,
                layoutSource: String? = nil, app: AppOnScreen? = nil) {
        self.tid = tid; self.id = id; self.name = name; self.video = video; self.hid = hid
        self.hidReady = hidReady; self.controller = controller; self.layout = layout; self.daemon = daemon; self.audio = audio; self.power = power
        self.wake = wake; self.powerStep = powerStep; self.displays = displays; self.canRecord = canRecord; self.recording = recording
        self.viewOnly = viewOnly; self.waking = waking; self.layoutSource = layoutSource; self.app = app
    }
}

/// The app on a target's screen, and what the client being told may do with it.
public struct AppOnScreen: Codable, Equatable, Sendable {
    /// Bundle identifier, if it has one.
    public var id: String?
    public var name: String
    /// "allow", "ask" (a person at the server has to agree first) or "block".
    public var rule: String
    public init(id: String?, name: String, rule: String) { self.id = id; self.name = name; self.rule = rule }
}

/// Client to server: may I type (without `x` and `y`), or click there, now? If the answer needs a
/// person, asking this is what asks them. Only for servers whose `welcome` lists `AccessCheck.feature`.
/// The server applies its rules to the input itself in any case; this lets a client that acts by
/// itself know beforehand.
public struct AccessCheck: Codable, Equatable, Sendable {
    public static let feature = "app.rules"
    public var tid: Int
    /// A pointer position as in input events, on the display being watched.
    public var x: Int?, y: Int?
    public init(tid: Int, x: Int? = nil, y: Int? = nil) { self.tid = tid; self.x = x; self.y = y }
}

/// Server to client: the answer to `access.check`, and again once a person has answered.
public struct AccessState: Codable, Equatable, Sendable {
    public var tid: Int
    /// "allow", "ask" (a person has been asked; another answer follows) or "block".
    public var decision: String
    /// The app it is about; nil if the server cannot tell.
    public var app: String?
    /// Why not, in words.
    public var reason: String?
    public init(tid: Int, decision: String, app: String? = nil, reason: String? = nil) { self.tid = tid; self.decision = decision; self.app = app; self.reason = reason }
}

/// Client to server: the keyboard layout the target's system is set to; nil goes back to what the
/// server's configuration says. Only for servers whose `welcome` lists `LayoutChoice.feature`.
public struct LayoutChoice: Codable, Equatable, Sendable {
    public static let feature = "layout.set"
    public var tid: Int
    /// One of `Welcome.layouts`.
    public var layout: String?
    public init(tid: Int, layout: String?) { self.tid = tid; self.layout = layout }
}

public struct Welcome: Codable, Equatable, Sendable {
    public var v: Int
    public var server: String
    public var clientId: String
    public var tenant: String
    public var targets: [TargetInfo]
    /// Optional messages this server understands, so that a client sends them only to one that
    /// does (an older server refuses a message it cannot decode). Absent from older servers.
    public var features: [String]?
    /// Names `layout.set` takes.
    public var layouts: [String]?
    public init(v: Int = MatrixVersion.proto, server: String, clientId: String, tenant: String, targets: [TargetInfo], features: [String]? = nil, layouts: [String]? = nil) {
        self.v = v; self.server = server; self.clientId = clientId; self.tenant = tenant; self.targets = targets; self.features = features; self.layouts = layouts
    }
    public func supports(_ feature: String) -> Bool { features?.contains(feature) == true }
}

/// Client to server: how many frames a second this client has use for on a target, now. A picture
/// in a window at the back, or on a Mac saving power, needs fewer than one being worked in; the
/// server encodes (and where it can, captures) no more often than its viewers want. Nil: as many
/// as there are. Only sent to servers whose `welcome` lists `ViewRate.feature`.
public struct ViewRate: Codable, Equatable, Sendable {
    public static let feature = "view.rate"
    public var tid: Int
    public var maxFps: Double?
    public init(tid: Int, maxFps: Double?) { self.tid = tid; self.maxFps = maxFps }
}

/// Client to server: how good a picture this client wants of a target, now and for its later
/// subscriptions. Everything nil is automatic: the display's own size, reduced while the path is
/// slow. A change is answered with a new `stream`; saying the same again has the server forget what
/// it has learnt about the path and try the best quality at once. Only sent to servers whose
/// `welcome` lists `ViewQuality.feature`.
public struct ViewQuality: Codable, Equatable, Sendable {
    public static let feature = "view.quality"
    public var tid: Int
    /// The largest picture wanted, in pixels: the display's is scaled down to fit, never up.
    public var width: Int?, height: Int?
    /// The most bits per second to spend.
    public var bitrate: Int?
    /// Keep the size on a slow path, and send fewer frames instead.
    public var fixedSize: Bool?
    public init(tid: Int, width: Int? = nil, height: Int? = nil, bitrate: Int? = nil, fixedSize: Bool? = nil) {
        self.tid = tid; self.width = width; self.height = height; self.bitrate = bitrate; self.fixedSize = fixedSize
    }
}

/// A resolution a display can be set to, as its system names it: in points, with `hidpi` if each is
/// drawn with more than one pixel.
public struct DisplayMode: Codable, Hashable, Sendable {
    public var width: Int, height: Int
    public var hidpi: Bool?
    public init(width: Int, height: Int, hidpi: Bool? = nil) { self.width = width; self.height = height; self.hidpi = hidpi }
}

/// Client to server: set a display of the target to one of its `modes`; without `mode`, back to its
/// own. The server also puts it back when the client that asked leaves. Only sent to servers whose
/// `welcome` lists `DisplayModeRequest.feature`.
public struct DisplayModeRequest: Codable, Equatable, Sendable {
    public static let feature = "display.mode"
    public var tid: Int
    /// A `DisplayInfo.id`; nil is the first.
    public var display: String?
    public var mode: DisplayMode?
    public init(tid: Int, display: String? = nil, mode: DisplayMode?) { self.tid = tid; self.display = display; self.mode = mode }
}

public struct ErrorInfo: Codable, Equatable, Sendable {
    public var code: String, message: String
    public init(code: String, message: String) { self.code = code; self.message = message }
}

public struct Subscribe: Codable, Equatable, Sendable {
    public var tid: Int
    /// Codecs the client can decode, most preferred first.
    public var codecs: [VideoCodec]
    /// Which of the target's displays to show (a `DisplayInfo.id`); nil is the first.
    public var display: String?
    public init(tid: Int, codecs: [VideoCodec], display: String? = nil) { self.tid = tid; self.codecs = codecs; self.display = display }
}

public struct StreamInfo: Codable, Equatable, Sendable {
    public var tid: Int, stream: Int
    public var codec: VideoCodec
    public var width: Int, height: Int, fps: Double
    /// The display this stream shows (a `DisplayInfo.id`).
    public var display: String?
    /// The picture is smaller than this client wants, because its path is slow.
    public var reduced: Bool?
    public init(tid: Int, stream: Int, codec: VideoCodec, width: Int, height: Int, fps: Double, display: String? = nil, reduced: Bool? = nil) {
        self.tid = tid; self.stream = stream; self.codec = codec; self.width = width; self.height = height; self.fps = fps; self.display = display
        self.reduced = reduced
    }
}

public struct PowerAction: Codable, Equatable, Sendable {
    public var tid: Int
    /// "press" (a short press of the power button), "hold" (held until the machine cuts power), "reset",
    /// "cycle" (hold, wait, press: off and on again, run by the server), "cancel" (stop a cycle that
    /// is running) or "wake" (a Wake-on-LAN packet, or for the server's own Mac, its displays woken
    /// as a person at it would).
    public var action: String
    /// Must be true for "cycle": the person was asked and said yes.
    public var confirm: Bool?
    public init(tid: Int, action: String, confirm: Bool? = nil) { self.tid = tid; self.action = action; self.confirm = confirm }
}

/// Client to server: start or stop recording a target on the server.
public struct RecordRequest: Codable, Equatable, Sendable {
    public var tid: Int
    public var on: Bool
    /// One display (a `DisplayInfo.id`); nil is every display of the target.
    public var display: String?
    public init(tid: Int, on: Bool, display: String? = nil) { self.tid = tid; self.on = on; self.display = display }
}

public struct AudioInfo: Codable, Equatable, Sendable {
    public var tid: Int, stream: Int
    /// Always "opus" in this protocol version.
    public var codec: String
    public var sampleRate: Int, channels: Int
    public init(tid: Int, stream: Int, codec: String = "opus", sampleRate: Int = 48000, channels: Int = 2) {
        self.tid = tid; self.stream = stream; self.codec = codec; self.sampleRate = sampleRate; self.channels = channels
    }
}

public struct TargetRef: Codable, Equatable, Sendable {
    public var tid: Int
    public init(tid: Int) { self.tid = tid }
}

public struct ControlRequest: Codable, Equatable, Sendable {
    public var tid: Int
    /// Take control even if another client holds it.
    public var force: Bool
    public init(tid: Int, force: Bool) { self.tid = tid; self.force = force }
}

public struct ControlState: Codable, Equatable, Sendable {
    public var tid: Int
    public var holder: String?
    public var you: Bool
    public init(tid: Int, holder: String?, you: Bool) { self.tid = tid; self.holder = holder; self.you = you }
}

public struct Paste: Codable, Equatable, Sendable {
    public var tid: Int
    public var text: String
    /// Only report what cannot be typed; send nothing to the target.
    public var dryRun: Bool
    public init(tid: Int, text: String, dryRun: Bool) { self.tid = tid; self.text = text; self.dryRun = dryRun }
}

public struct PasteResult: Codable, Equatable, Sendable {
    public var tid: Int
    /// Characters typed (or that would be typed, for a dry run).
    public var typed: Int
    /// Distinct characters that the target's layout cannot produce.
    public var unmappable: [String]
    public var dryRun: Bool
    public var cancelled: Bool
    public init(tid: Int, typed: Int, unmappable: [String], dryRun: Bool, cancelled: Bool) {
        self.tid = tid; self.typed = typed; self.unmappable = unmappable; self.dryRun = dryRun; self.cancelled = cancelled
    }
}

public struct Leds: Codable, Equatable, Sendable {
    public var tid: Int
    /// HID LED bits: 1 Num Lock, 2 Caps Lock, 4 Scroll Lock.
    public var leds: Int
    public init(tid: Int, leds: Int) { self.tid = tid; self.leds = leds }
}

/// Server to client, after `hello` with `pairRequest`: the server's screen now shows a pairing code,
/// and the client should ask its user to type it in.
public struct PairPrompt: Codable, Equatable, Sendable {
    /// The server's name, to say where to look.
    public var server: String
    public init(server: String) { self.server = server }
}

/// Client to server, one round of proving the code (see `Passkey`): the commitment to bit `round`
/// of the code the person typed, as hex.
public struct PairCommit: Codable, Equatable, Sendable {
    public var round: Int
    public var c: String
    public init(round: Int, c: String) { self.round = round; self.c = c }
}

/// Server to client, after `pair.commit`: the server's bit `round` of the code on its screen.
public struct PairBit: Codable, Equatable, Sendable {
    public var round: Int
    public var bit: Int
    public init(round: Int, bit: Int) { self.round = round; self.bit = bit }
}

/// Client to server, after a `pair.bit` that matched: the nonce opening the commitment, as hex.
public struct PairOpen: Codable, Equatable, Sendable {
    public var round: Int
    public var n: String
    public init(round: Int, n: String) { self.round = round; self.n = n }
}

public struct Ping: Codable, Equatable, Sendable {
    public var id: Int
    /// Sender's monotonic clock in microseconds. (Not named `t`: that key is the message type.)
    public var ts: Double
    public init(id: Int, ts: Double) { self.id = id; self.ts = ts }
}

public struct Pong: Codable, Equatable, Sendable {
    public var id: Int
    /// Echo of the ping's `ts`.
    public var ts: Double
    /// Responder's monotonic clock in microseconds, on the same clock as video `ptsMicros`.
    public var st: Double
    public init(id: Int, ts: Double, st: Double) { self.id = id; self.ts = ts; self.st = st }
}

public struct VideoAck: Codable, Equatable, Sendable {
    public var stream: Int
    /// Highest frame sequence number fully received.
    public var seq: Int
    public init(stream: Int, seq: Int) { self.stream = stream; self.seq = seq }
}

public struct ClipboardText: Codable, Equatable, Sendable {
    public var tid: Int
    public var text: String
    public init(tid: Int, text: String) { self.tid = tid; self.text = text }
}

public enum ControlMessage: Equatable, Sendable {
    // client -> server
    case hello(Hello)
    case pairCommit(PairCommit)
    case pairOpen(PairOpen)
    case subscribe(Subscribe)
    case unsubscribe(TargetRef)
    case keyframe(TargetRef)
    case controlRequest(ControlRequest)
    case controlRelease(TargetRef)
    case paste(Paste)
    case pasteCancel(TargetRef)
    case videoAck(VideoAck)
    case clipboardSet(ClipboardText)
    case audioSubscribe(TargetRef)
    case audioUnsubscribe(TargetRef)
    case power(PowerAction)
    case record(RecordRequest)
    case viewRate(ViewRate)
    case accessCheck(AccessCheck)
    case layoutSet(LayoutChoice)
    case viewQuality(ViewQuality)
    case displayMode(DisplayModeRequest)
    // server -> client
    case audio(AudioInfo)
    case audioEnd(TargetRef)
    case welcome(Welcome)
    case pairPrompt(PairPrompt)
    case pairBit(PairBit)
    case stream(StreamInfo)
    case streamEnd(TargetRef)
    case control(ControlState)
    case pasteResult(PasteResult)
    case target(TargetInfo)
    case leds(Leds)
    case clipboard(ClipboardText)
    case accessState(AccessState)
    // both
    case error(ErrorInfo)
    case ping(Ping)
    case pong(Pong)

    public var typeName: String {
        switch self {
        case .pairPrompt: return "pair.prompt"; case .pairCommit: return "pair.commit"
        case .pairBit: return "pair.bit"; case .pairOpen: return "pair.open"
        case .hello: return "hello"; case .subscribe: return "subscribe"; case .unsubscribe: return "unsubscribe"
        case .keyframe: return "keyframe"; case .controlRequest: return "control.request"
        case .controlRelease: return "control.release"; case .paste: return "paste"; case .pasteCancel: return "paste.cancel"
        case .videoAck: return "video.ack"; case .welcome: return "welcome"; case .stream: return "stream"
        case .streamEnd: return "stream.end"; case .control: return "control"; case .pasteResult: return "paste.result"
        case .target: return "target"; case .leds: return "leds"; case .clipboard: return "clipboard"
        case .clipboardSet: return "clipboard.set"
        case .audioSubscribe: return "audio.subscribe"; case .audioUnsubscribe: return "audio.unsubscribe"
        case .audio: return "audio"; case .audioEnd: return "audio.end"
        case .power: return "power"; case .record: return "record"; case .viewRate: return "view.rate"
        case .accessCheck: return "access.check"; case .accessState: return "access.state"; case .layoutSet: return "layout.set"
        case .viewQuality: return "view.quality"; case .displayMode: return "display.mode"
        case .error: return "error"; case .ping: return "ping"; case .pong: return "pong"
        }
    }
}

extension ControlMessage: Codable {
    private struct TypeKey: CodingKey {
        var stringValue: String; var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: TypeKey.self)
        try c.encode(typeName, forKey: TypeKey("t"))
        switch self {
        case .hello(let p): try p.encode(to: encoder)
        case .pairPrompt(let p): try p.encode(to: encoder)
        case .pairCommit(let p): try p.encode(to: encoder)
        case .pairBit(let p): try p.encode(to: encoder)
        case .pairOpen(let p): try p.encode(to: encoder)
        case .subscribe(let p): try p.encode(to: encoder)
        case .unsubscribe(let p), .keyframe(let p), .controlRelease(let p), .pasteCancel(let p), .streamEnd(let p),
             .audioSubscribe(let p), .audioUnsubscribe(let p), .audioEnd(let p): try p.encode(to: encoder)
        case .audio(let p): try p.encode(to: encoder)
        case .power(let p): try p.encode(to: encoder)
        case .record(let p): try p.encode(to: encoder)
        case .viewRate(let p): try p.encode(to: encoder)
        case .accessCheck(let p): try p.encode(to: encoder)
        case .accessState(let p): try p.encode(to: encoder)
        case .layoutSet(let p): try p.encode(to: encoder)
        case .viewQuality(let p): try p.encode(to: encoder)
        case .displayMode(let p): try p.encode(to: encoder)
        case .controlRequest(let p): try p.encode(to: encoder)
        case .paste(let p): try p.encode(to: encoder)
        case .videoAck(let p): try p.encode(to: encoder)
        case .welcome(let p): try p.encode(to: encoder)
        case .stream(let p): try p.encode(to: encoder)
        case .control(let p): try p.encode(to: encoder)
        case .pasteResult(let p): try p.encode(to: encoder)
        case .target(let p): try p.encode(to: encoder)
        case .leds(let p): try p.encode(to: encoder)
        case .clipboard(let p), .clipboardSet(let p): try p.encode(to: encoder)
        case .error(let p): try p.encode(to: encoder)
        case .ping(let p): try p.encode(to: encoder)
        case .pong(let p): try p.encode(to: encoder)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: TypeKey.self)
        let t = try c.decode(String.self, forKey: TypeKey("t"))
        switch t {
        case "hello": self = .hello(try Hello(from: decoder))
        case "pair.prompt": self = .pairPrompt(try PairPrompt(from: decoder))
        case "pair.commit": self = .pairCommit(try PairCommit(from: decoder))
        case "pair.bit": self = .pairBit(try PairBit(from: decoder))
        case "pair.open": self = .pairOpen(try PairOpen(from: decoder))
        case "subscribe": self = .subscribe(try Subscribe(from: decoder))
        case "unsubscribe": self = .unsubscribe(try TargetRef(from: decoder))
        case "keyframe": self = .keyframe(try TargetRef(from: decoder))
        case "control.request": self = .controlRequest(try ControlRequest(from: decoder))
        case "control.release": self = .controlRelease(try TargetRef(from: decoder))
        case "paste": self = .paste(try Paste(from: decoder))
        case "paste.cancel": self = .pasteCancel(try TargetRef(from: decoder))
        case "video.ack": self = .videoAck(try VideoAck(from: decoder))
        case "welcome": self = .welcome(try Welcome(from: decoder))
        case "stream": self = .stream(try StreamInfo(from: decoder))
        case "stream.end": self = .streamEnd(try TargetRef(from: decoder))
        case "control": self = .control(try ControlState(from: decoder))
        case "paste.result": self = .pasteResult(try PasteResult(from: decoder))
        case "target": self = .target(try TargetInfo(from: decoder))
        case "leds": self = .leds(try Leds(from: decoder))
        case "clipboard": self = .clipboard(try ClipboardText(from: decoder))
        case "clipboard.set": self = .clipboardSet(try ClipboardText(from: decoder))
        case "audio.subscribe": self = .audioSubscribe(try TargetRef(from: decoder))
        case "audio.unsubscribe": self = .audioUnsubscribe(try TargetRef(from: decoder))
        case "audio": self = .audio(try AudioInfo(from: decoder))
        case "audio.end": self = .audioEnd(try TargetRef(from: decoder))
        case "power": self = .power(try PowerAction(from: decoder))
        case "record": self = .record(try RecordRequest(from: decoder))
        case "view.rate": self = .viewRate(try ViewRate(from: decoder))
        case "access.check": self = .accessCheck(try AccessCheck(from: decoder))
        case "access.state": self = .accessState(try AccessState(from: decoder))
        case "layout.set": self = .layoutSet(try LayoutChoice(from: decoder))
        case "view.quality": self = .viewQuality(try ViewQuality(from: decoder))
        case "display.mode": self = .displayMode(try DisplayModeRequest(from: decoder))
        case "error": self = .error(try ErrorInfo(from: decoder))
        case "ping": self = .ping(try Ping(from: decoder))
        case "pong": self = .pong(try Pong(from: decoder))
        default: throw DecodingError.dataCorruptedError(forKey: TypeKey("t"), in: c, debugDescription: "unknown control type \(t)")
        }
    }

    public func encodeJSON() throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }

    public static func decodeJSON(_ data: Data) throws -> ControlMessage {
        try JSONDecoder().decode(ControlMessage.self, from: data)
    }
}

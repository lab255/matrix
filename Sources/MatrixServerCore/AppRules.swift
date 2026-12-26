import AppKit
import ApplicationServices
import Foundation
import MatrixCrypto
import MatrixHID
import MatrixMedia
import MatrixProtocol

// Which apps the people and agents connected to this server may use, and which need a person's
// yes first. The rules are about acting: typing, clicking and scrolling. They do not hide the
// picture, which shows whatever is on the screen.

/// An app that is on the target's screen.
public struct ScreenApp: Codable, Equatable, Hashable, Sendable {
    /// Bundle identifier, for example "com.apple.Terminal". Nil for a program that has none.
    public var id: String?
    public var name: String
    public init(id: String?, name: String) { self.id = id; self.name = name }
}

public struct AppPolicy: Codable, Equatable, Sendable {
    public enum Decision: String, Codable, CaseIterable, Sendable {
        case allow, ask, block
        var strictness: Int { switch self { case .allow: return 0; case .ask: return 1; case .block: return 2 } }
        static func strictest(_ a: Decision, _ b: Decision) -> Decision { a.strictness >= b.strictness ? a : b }
    }
    /// People at a viewer, and programs (`matrix-mcp`) acting by themselves.
    public enum Audience: String, Codable, Sendable { case people, agents }

    public struct Rule: Codable, Equatable, Sendable {
        /// A bundle identifier ("com.apple.Terminal"), one ending in * for all that begin that way
        /// ("com.1password.*"), or an app's name as it shows ("Terminal"). Capitals do not matter.
        public var app: String
        /// What to call it in the list, where `app` is an identifier.
        public var name: String?
        /// Nil: this rule says nothing about them, and the general answer holds.
        public var agents: Decision?
        public var people: Decision?
        public init(app: String, name: String? = nil, agents: Decision? = nil, people: Decision? = nil) {
            self.app = app; self.name = name; self.agents = agents; self.people = people
        }

        public func matches(_ a: ScreenApp) -> Bool {
            let wanted = app.lowercased()
            if wanted.hasSuffix("*") { return a.id?.lowercased().hasPrefix(wanted.dropLast()) == true }
            return a.id?.lowercased() == wanted || a.name.lowercased() == wanted
        }
        public subscript(_ audience: Audience) -> Decision? {
            get { audience == .agents ? agents : people }
            set { if audience == .agents { agents = newValue } else { people = newValue } }
        }
    }

    /// For apps no rule names.
    public var agents: Decision
    public var people: Decision
    /// For targets whose app Matrix cannot tell: a machine behind a capture card.
    public var unknownAgents: Decision
    public var unknownPeople: Decision
    public var rules: [Rule]
    /// How long a yes lasts, in minutes. It also ends when the server restarts.
    public var approvalMinutes: Double

    public init(agents: Decision = .allow, people: Decision = .allow, unknownAgents: Decision = .allow, unknownPeople: Decision = .allow,
                rules: [Rule] = [], approvalMinutes: Double = 30) {
        self.agents = agents; self.people = people; self.unknownAgents = unknownAgents; self.unknownPeople = unknownPeople
        self.rules = rules; self.approvalMinutes = approvalMinutes
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), d = AppPolicy()
        agents = try c.decodeIfPresent(Decision.self, forKey: .agents) ?? d.agents
        people = try c.decodeIfPresent(Decision.self, forKey: .people) ?? d.people
        unknownAgents = try c.decodeIfPresent(Decision.self, forKey: .unknownAgents) ?? d.unknownAgents
        unknownPeople = try c.decodeIfPresent(Decision.self, forKey: .unknownPeople) ?? d.unknownPeople
        rules = try c.decodeIfPresent([Rule].self, forKey: .rules) ?? []
        approvalMinutes = try c.decodeIfPresent(Double.self, forKey: .approvalMinutes) ?? d.approvalMinutes
        guard approvalMinutes > 0, approvalMinutes <= 24 * 60 else {
            throw DecodingError.dataCorruptedError(forKey: .approvalMinutes, in: c, debugDescription: "approvalMinutes must be above 0 and at most a day")
        }
    }

    /// What holds until someone changes it. People are not restricted. Agents ask before using
    /// the apps through which one could undo these rules, or that hold the owner's secrets.
    public static let standard = AppPolicy(rules: [
        Rule(app: "com.apple.Terminal", name: "Terminal", agents: .ask),
        Rule(app: "com.googlecode.iterm2", name: "iTerm", agents: .ask),
        Rule(app: "com.apple.ScriptEditor2", name: "Script Editor", agents: .ask),
        Rule(app: "com.apple.systempreferences", name: "System Settings", agents: .ask),
        Rule(app: "com.apple.SecurityAgent", name: "Password prompts (SecurityAgent)", agents: .block),
        Rule(app: "com.apple.Passwords", name: "Passwords", agents: .block),
        Rule(app: "com.apple.keychainaccess", name: "Keychain Access", agents: .block),
        Rule(app: "com.1password.*", name: "1Password", agents: .block),
        Rule(app: "com.bitwarden.*", name: "Bitwarden", agents: .block),
    ])

    /// What stands in for a file that cannot be read: agents ask about everything, since what the
    /// owner had forbidden is not known. People keep their access, or nobody could put it right.
    public static let unreadable = AppPolicy(agents: .ask, unknownAgents: .ask)

    /// Matrix itself, and the system's alerts (where it shows pairing codes and asks for
    /// approval): an agent that could press these would be approving itself. Not configurable.
    static func isOwn(_ app: ScreenApp) -> Bool {
        guard let id = app.id?.lowercased() else { return false }
        // Under its earlier identifier too: that one may still be installed.
        return ["online.able.matrix", "dev.matrix"].contains { id == $0 || id.hasPrefix($0 + ".") } || id == "com.apple.usernotificationcenter"
    }

    /// - Parameter app: nil when it is not known what is on the screen.
    public func decision(for app: ScreenApp?, _ audience: Audience) -> Decision {
        guard let app else { return audience == .agents ? unknownAgents : unknownPeople }
        if audience == .agents, AppPolicy.isOwn(app) { return .block }
        // Where several rules name the app, the strictest holds, whatever their order.
        let said = rules.filter { $0.matches(app) }.compactMap { $0[audience] }
        return said.reduce(nil) { a, b in a.map { Decision.strictest($0, b) } ?? b } ?? (audience == .agents ? agents : people)
    }

    /// Whether anything at all could be refused. If not, nobody needs to look at the screen.
    public func restricts(_ audience: Audience) -> Bool {
        audience == .agents || people != .allow || unknownPeople != .allow || rules.contains { $0.people ?? .allow != .allow }
    }

    // MARK: the file

    public static func url(in directory: URL) -> URL { directory.appendingPathComponent("apps.json") }

    /// The rules kept in a server's state directory: `standard` if there is no file.
    public static func load(from directory: URL) -> (policy: AppPolicy, problem: String?) {
        let file = url(in: directory)
        guard FileManager.default.fileExists(atPath: file.path) else { return (.standard, nil) }
        do { return (try JSONDecoder().decode(AppPolicy.self, from: Data(contentsOf: file)), nil) }
        catch { return (.unreadable, "\(file.path) cannot be read (\(error)); agents have to ask before using any app until it can") }
    }

    public func save(in directory: URL) throws {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try PrivateFile.write(try e.encode(self), to: AppPolicy.url(in: directory))
    }
}

/// Tells which app is on a target's screen. Called on the server's queue for every key and click
/// of a client the rules restrict, so it must answer quickly.
public protocol AppDetector: AnyObject {
    /// The app that keys go to.
    func focused() -> ScreenApp?
    /// The app under a pointer position: 0 to 32767 across display `display` of the target, or
    /// wherever the pointer is now for nil.
    func under(_ position: (x: UInt16, y: UInt16, display: Int)?) -> ScreenApp?
}

/// The apps on this Mac's own screen, as the accessibility API and the window server have them.
/// Reading them needs the Accessibility permission, which driving this Mac needs anyway.
public final class MacAppDetector: AppDetector {
    private let displays: [() -> CGDirectDisplayID]
    private let system = AXUIElementCreateSystemWide()
    private var last: ScreenApp?
    private var names = [pid_t: ScreenApp]()

    public init(displays: [() -> CGDirectDisplayID]) {
        self.displays = displays
        // An app that hangs must not hang the server with it.
        AXUIElementSetMessagingTimeout(system, 0.1)
    }

    public func focused() -> ScreenApp? {
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &value) == .success, let value,
           CFGetTypeID(value) == AXUIElementGetTypeID(), let a = owner(value as! AXUIElement) { last = a; return a }
        if let a = windows().first(where: { $0.layer == 0 }).flatMap({ app($0.pid) }) { last = a; return a }
        // Between two apps there can be neither for a moment; the last one is still the best answer.
        return last
    }

    public func under(_ position: (x: UInt16, y: UInt16, display: Int)?) -> ScreenApp? {
        let point: CGPoint
        if let p = position, displays.indices.contains(p.display) {
            point = LocalInputLink.point(x: p.x, y: p.y, in: CGDisplayBounds(displays[p.display]()))
        } else {
            guard let here = CGEvent(source: nil)?.location else { return focused() }
            point = here
        }
        let there = windows().filter { $0.bounds.contains(point) }
        // What would be clicked, by the accessibility API: it sees through windows that let clicks
        // pass. Content drawn by a helper process counts as the app whose window it is in.
        var element: AXUIElement?
        if AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success, let element {
            var pid: pid_t = 0
            if AXUIElementGetPid(element, &pid) == .success, there.contains(where: { $0.pid == pid }), let a = app(pid) { return a }
        }
        return there.first { $0.layer == 0 }.flatMap { app($0.pid) } ?? focused()
    }

    private func owner(_ e: AXUIElement) -> ScreenApp? {
        var pid: pid_t = 0
        return AXUIElementGetPid(e, &pid) == .success ? app(pid) : nil
    }

    private func app(_ pid: pid_t) -> ScreenApp? {
        // Process numbers are used again: ask each time whether the one remembered is still running.
        guard let r = NSRunningApplication(processIdentifier: pid) else { names[pid] = nil; return nil }
        if let known = names[pid], known.id == r.bundleIdentifier { return known }
        guard let name = r.localizedName ?? r.bundleIdentifier else { return nil }
        let a = ScreenApp(id: r.bundleIdentifier, name: name)
        if names.count > 200 { names.removeAll() }
        names[pid] = a
        return a
    }

    /// Windows on the screen, front to back.
    private func windows() -> [(pid: pid_t, layer: Int, bounds: CGRect)] {
        let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return all.compactMap { w in
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, let layer = w[kCGWindowLayer as String] as? Int,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0, let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: b) else { return nil }
            return (pid, layer, bounds)
        }
    }
}

/// A question for the person at the server: may this client use this app?
public struct AppApprovalRequest: Equatable, Sendable {
    public var client: String
    public var app: ScreenApp?
    public var target: String
    public var minutes: Double
}

public enum AppApprovalAnswer: Sendable {
    case allow
    /// And write it into the rules.
    case always
    case deny
    /// Nobody answered in time.
    case unanswered
}

/// Something the rules decided, for the owner to look back on.
public struct AppRuleEvent: Codable, Equatable, Sendable {
    public var at: Date
    public var client: String
    public var app: String
    /// "blocked", "asked", "approved", "always", "denied" or "unanswered".
    public var outcome: String
    public init(at: Date, client: String, app: String, outcome: String) { self.at = at; self.client = client; self.app = app; self.outcome = outcome }
}

/// Approvals given and refused, by client, target and app. On the server's queue.
struct AppApprovals {
    struct Key: Hashable { var client: String, target: String, app: String }
    private var allowed = [Key: Date](), refused = [Key: Date]()
    /// After a no, the same question is not put again for this long.
    static let quiet: TimeInterval = 60

    mutating func allow(_ k: Key, until: Date) { allowed[k] = until; refused[k] = nil }
    mutating func refuse(_ k: Key, now: Date) { refused[k] = now.addingTimeInterval(AppApprovals.quiet) }
    func isAllowed(_ k: Key, now: Date) -> Bool { allowed[k].map { $0 > now } ?? false }
    func isRefused(_ k: Key, now: Date) -> Bool { refused[k].map { $0 > now } ?? false }
    /// The rules changed: earlier answers were to other questions.
    mutating func clear() { allowed.removeAll(); refused.removeAll() }
}

import AppKit
import Foundation
import AVFoundation
import MatrixProtocol
import MatrixCrypto
import MatrixMedia
import MatrixServerCore
import MatrixHID
import MatrixUpdate

/// matrix-server [--config file.json] [--state-dir dir] [--port n] [--host name] [--web-dir dir] [--tls-p12 file --tls-password pw]
///               [--relay wss://relay.example [--relay-secret s]]
///               [--screen [--display n]] [--no-advertise] [--no-pairing-prompt] [--no-approval-prompt]
///               [--log file] [--list-devices] [--list-clients] [--unpair <key prefix or name>] [--bitrate n] [--calm]
///               [--client-recording]
/// Without --config it serves one synthetic test-pattern target with a simulated HID bridge.
/// Capture cards need camera permission, which macOS only grants to app bundles: run the bundled
/// Matrix.app (scripts/bundle) with --serve for targets with a "uvc" or "screen" source.
public func runMatrixServer(arguments: [String] = CommandLine.arguments) -> Never {
    let args = arguments
    func opt(_ name: String) -> String? {
        guard let i = args.firstIndex(of: "--" + name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
    if let log = opt("log") {       // an app bundle started with `open` has no terminal
        let path = (log as NSString).expandingTildeInPath
        // The log names clients and addresses (pairing links go to a file of their own): keep it to this user.
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        if fd >= 0 { fchmod(fd, 0o600); close(fd) }
        freopen(path, "a", stdout); freopen(path, "a", stderr)
    }
    setvbuf(stdout, nil, _IOLBF, 0)

    /// Ask for camera access and wait for the answer. Returns false if it is refused or cannot be asked for.
    func cameraAccess() -> Bool {
        if AVCaptureDevice.authorizationStatus(for: .video) == .authorized { return true }
        let sem = DispatchSemaphore(value: 0); var granted = false
        AVCaptureDevice.requestAccess(for: .video) { granted = $0; sem.signal() }
        sem.wait()
        return granted
    }

    if args.contains("--list-devices") {
        print("camera access: \(cameraAccess() ? "granted" : "not granted (capture will fail)")")
        for d in UVCSource.devices() {
            print("\(d.localizedName)  [id \(d.uniqueID)]")
            for f in d.formats {
                let dim = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                let fps = f.videoSupportedFrameRateRanges.map { String(format: "%.0f", $0.maxFrameRate) }.joined(separator: "/")
                print("    \(UVCSource.fourcc(CMFormatDescriptionGetMediaSubType(f.formatDescription)))  \(dim.width)x\(dim.height)  \(fps) fps")
            }
            if let chosen = try? UVCSource(match: d.uniqueID, pixelFormat: nil) {
                print("    default choice: \(chosen.formatName) \(chosen.width)x\(chosen.height) at \(Int(chosen.fps)) fps")
            }
        }
        print("audio inputs:")
        for d in CaptureAudioSource.devices() { print("    \(d.localizedName)  [id \(d.uniqueID)]") }
        exit(0)
    }

    var config: ServerConfig
    if let path = opt("config") {
        do { config = try JSONDecoder().decode(ServerConfig.self, from: Data(contentsOf: URL(fileURLWithPath: path))) }
        catch { print("cannot read config \(path): \(error)"); exit(2) }
    } else if args.contains("--screen") {
        // --screen [--display n]: share this Mac's own displays (all of them, or one), with its own keyboard and pointer.
        let name = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        config = ServerConfig(name: name, targets: [TargetConfig(id: "screen", name: name, source: SourceConfig(kind: "screen", device: opt("display") ?? "all"), serial: "local")])
    } else {
        // --calm: a mostly static test picture, closer to a real desktop than the busy default.
        config = ServerConfig(targets: [TargetConfig(id: "test", name: "Test pattern", source: SourceConfig(kind: "test", calm: args.contains("--calm")), serial: "sim",
                                                    audio: AudioConfig(kind: "tone"), power: true)])
    }
    if let p = opt("port").flatMap({ UInt16($0) }) { config.port = p }
    if let p = opt("http-port").flatMap({ UInt16($0) }) { config.httpPort = p }
    if let b = opt("bitrate").flatMap({ Int($0) }) { config.bitrate = b }
    if let p12 = opt("tls-p12") { config.tls = TLSConfig(p12: p12, password: opt("tls-password") ?? "") }
    if let dir = opt("web-dir") { config.webDir = dir }
    if let relay = opt("relay") { config.relay = RelayConfig(url: relay, secret: opt("relay-secret")) }
    // --client-recording: clients with control access may start and stop recordings, as
    // `"recording": { "enabled": true }` says in a configuration file. Off unless asked for.
    if args.contains("--client-recording") { var r = config.recording ?? RecordingConfig(); r.enabled = true; config.recording = r }
    for warning in config.warnings { print("note: \(warning)") }
    // A "screen" source with device "all" stands for every display connected now, asleep or not.
    if config.targets.contains(where: { $0.sources.contains { $0.kind == "screen" && $0.device == "all" } }) {
        config = config.expandingScreens(ScreenSource.displaysWakingSleepers().map { ($0, ScreenSource.displayName($0)) })
    }
    if config.webDir == nil {
        // Look for the browser client next to the app bundle or in the working directory.
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent("web").path, FileManager.default.currentDirectoryPath + "/web"].compactMap { $0 }
        config.webDir = candidates.first { FileManager.default.fileExists(atPath: $0 + "/index.html") }
    }

    if config.targets.contains(where: { $0.sources.contains { $0.kind == "uvc" } }) && AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
        // Ask without holding up startup: the server is usable for other targets meanwhile, and
        // capture-card targets start working as soon as access is granted.
        print("waiting for camera access (needed for capture cards); allow it when macOS asks")
        AVCaptureDevice.requestAccess(for: .video) { granted in
            print(granted ? "camera access granted" : "camera access was not granted: capture-card targets will have no video. Run the bundled app (scripts/bundle), or enable it in System Settings > Privacy & Security > Camera.")
        }
    }

    if config.targets.contains(where: { $0.audio?.kind == "capture" }) && AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
        print("waiting for microphone access (needed for capture-card audio); allow it when macOS asks")
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            print(granted ? "microphone access granted" : "microphone access was not granted: capture-card targets will have no sound.")
        }
    }

    if config.targets.contains(where: { $0.sources.contains { $0.kind == "screen" } }) {
        // Both prompts appear once; the server keeps running and picks the permissions up when they are granted.
        if !ScreenSource.access(request: true) {
            print("waiting for screen recording access; allow it in System Settings > Privacy & Security > Screen & System Audio Recording")
        }
    }
    if config.targets.contains(where: { $0.serial == "local" }) && !LocalInputLink.trusted(prompt: true) {
        print("waiting for accessibility access (needed to control this Mac); allow it in System Settings > Privacy & Security > Accessibility")
    }

    let stateDir = URL(fileURLWithPath: ((opt("state-dir") ?? "~/.matrix/server") as NSString).expandingTildeInPath)
    do {
        let store = try ServerStore(directory: stateDir)
        // Client administration works on the state directory; a running server picks changes up on SIGHUP.
        if args.contains("--list-clients") {
            if store.allClients.isEmpty { print("no paired clients") }
            let fmt = ISO8601DateFormatter()
            for c in store.allClients { print("\(c.key.prefix(16))  \(fmt.string(from: c.pairedAt))  tenant \(c.tenant)  \(c.name)") }
            exit(0)
        }
        if let who = opt("unpair") {
            let matches = store.allClients.filter { $0.key.hasPrefix(who.lowercased()) || $0.name == who }
            guard matches.count == 1 else {
                print(matches.isEmpty ? "no paired client matches \(who)" : "\(who) matches \(matches.count) clients; give more of the key")
                exit(1)
            }
            try store.unpair(key: matches[0].key)
            print("unpaired \(matches[0].name) (\(matches[0].key.prefix(16))). If the server is running: kill -HUP <its pid>")
            exit(0)
        }
        let server = MatrixServer(config: config, store: store, sourceFactory: Factories.source,
                                  hidFactory: { Factories.hid($0) { print("[hid] \($0)") } })
        server.log = { print("[server] \($0)") }
        let host = opt("host") ?? ProcessInfo.processInfo.hostName
        server.advertisedHost = host
        let copy = AppCopy(at: Bundle.main.bundleURL)       // as it is now: it may be replaced while this runs
        server.release = copy.map { ($0.version.text, String($0.build)) }
        server.advertise = !args.contains("--no-advertise")
        // Viewers that found this server on the network ask to pair; a person at this Mac answers.
        if !args.contains("--no-pairing-prompt") {
            server.approvePairing = { [weak server] name, code, dismissed in
                PairingPrompt.ask(clientName: name, code: code, dismissed: dismissed, ignore: { server?.ignorePairingRequests(for: 15 * 60) })
            }
        }
        // Apps that need a person's yes (apps.json): the person at this Mac is asked.
        if !args.contains("--no-approval-prompt") { server.approveApp = ApprovalPrompt.ask }
        // This Mac's own keyboard layout, for typing on it from a Mac or browser that has another.
        server.watchLayout = { changed in MacLayout.watch { changed(MacLayout.layout($0)) } }
        let port = try server.start()
        print("targets: \(config.targets.map { t in "\(t.id) (\(t.sources.map(\.kind).joined(separator: ", ")))" }.joined(separator: ", "))")
        let recorded = config.targets.filter(\.record).map(\.id)
        if !recorded.isEmpty { print("recording \(recorded.joined(separator: ", ")) to \(server.recordings.directory.path)") }
        print("paired clients: \(store.allClients.count)")
        // A fresh pairing link on every start; it works once and expires after ten minutes.
        let pk = store.identity.keyID.hex
        // Pairing links work once and expire after ten minutes. `kill -USR1 <pid>` prints a fresh pair.
        // --tenant name: the links printed pair clients into that tenant, which then see only its targets.
        let pairTenant = opt("tenant") ?? ServerConfig.defaultTenant
        if !config.targets.contains(where: { $0.tenant == pairTenant }) { print("note: no target belongs to tenant \(pairTenant)") }
        let logged = opt("log") != nil
        let linksURL = stateDir.appendingPathComponent("pairing-links")
        func printLinks() {
            var lines = [String]()
            lines.append("pair: matrix://\(host):\(port)?pk=\(pk)&token=\(server.createPairingToken(tenant: pairTenant))\(config.tls != nil ? "&tls=1" : "")")
            if server.httpPort != 0 {
                let scheme = config.tls != nil ? "https" : "http"
                lines.append("web:  \(scheme)://\(host):\(server.httpPort)/#pk=\(pk)&token=\(server.createPairingToken(tenant: pairTenant))&ws=\(port)")
                if config.tls == nil { lines.append("      (browsers only run the web client over https or on localhost; see docs/running.md)") }
            }
            if let relay = config.relay, let u = URLComponents(string: relay.url), let rhost = u.host {
                let secure = u.scheme == "wss"
                let rport = u.port ?? (secure ? 443 : 80)
                lines.append("relay pair: matrix://\(rhost):\(rport)/v1/client/\(server.relayRoom)?pk=\(pk)&token=\(server.createPairingToken(tenant: pairTenant))\(secure ? "&tls=1" : "")")
                lines.append("relay web:  \(secure ? "https" : "http")://\(rhost)\(u.port.map { ":\($0)" } ?? "")/#pk=\(pk)&token=\(server.createPairingToken(tenant: pairTenant))&relay=\(server.relayRoom)")
            }
            // Run as a service (--log), the links go to a file only this user can read, not to the log:
            // they let whoever has them in, and logs get read and shared. In a terminal, they are printed.
            if logged {
                do {
                    try PrivateFile.write(Data((lines.joined(separator: "\n") + "\n").utf8), to: linksURL)
                    print("new pairing links written to \(linksURL.path)")
                } catch { print("could not write the pairing links to \(linksURL.path): \(error)") }
            } else {
                lines.forEach { print($0) }
            }
        }
        printLinks()
        // For the app's status window and menu bar icon: what the server is doing, looked at every
        // second. The file is written only when that changed, and otherwise every few seconds to
        // show the server is alive (readers take a status older than four seconds as a server that
        // is down): a disk write every second, all day, is not free.
        let statusURL = stateDir.appendingPathComponent("status.json")
        let statusTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "matrix.status"))
        statusTimer.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(100))
        var lastStatus: Data?, lastWritten = Date.distantPast
        statusTimer.setEventHandler {
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            var status = server.status()
            let now = status.updatedAt
            status.updatedAt = status.startedAt              // compared without the time it was taken
            guard let same = try? enc.encode(status) else { return }
            guard same != lastStatus || now.timeIntervalSince(lastWritten) >= 3 else { return }
            status.updatedAt = now
            if let data = try? enc.encode(status), (try? PrivateFile.write(data, to: statusURL)) != nil { lastStatus = same; lastWritten = now }
        }
        statusTimer.resume()
        print("pid \(ProcessInfo.processInfo.processIdentifier); send SIGUSR1 for new pairing links")
        signal(SIGHUP, SIG_IGN)
        let sighup = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
        sighup.setEventHandler { server.reloadClients(); print("reloaded paired clients (\(store.allClients.count)) and app rules") }
        sighup.resume()
        signal(SIGUSR1, SIG_IGN)
        let sigusr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        sigusr1.setEventHandler { printLinks() }
        sigusr1.resume()
        signal(SIGINT, SIG_IGN)
        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler { server.stop(); exit(0) }
        sigint.resume()
        if Bundle.main.bundleIdentifier != nil {
            let t = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in MainActor.assumeIsolated { stayInBackground() } }
            t.tolerance = 1
        }
        // The app was replaced (an update, or a newer one dragged over it): launchd starts this
        // service again, as the new release. Not while someone is watching.
        let watch = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "matrix.replaced"))
        if let copy, copy.installed, getppid() == 1 {
            var replaced = ReplacedApp(started: copy)
            watch.schedule(deadline: .now() + 15, repeating: 15, leeway: .seconds(5))
            watch.setEventHandler {
                let app = URL(fileURLWithPath: copy.path)
                guard replaced.look(now: AppCopy(at: app), valid: { (try? CodeCheck.validate(app: app, requirement: nil)) != nil }),
                      server.status().viewers.allSatisfy(\.viewing.isEmpty) else { return }
                print("Matrix \(copy.version) has been replaced; starting again as the new one")
                server.stop(); exit(0)
            }
            watch.resume()
        }
        if Bundle.main.bundleIdentifier != nil { MainActor.assumeIsolated { ServiceApp.run { server.stop() } } }
        // A run loop, not `dispatchMain`: macOS tells of a switched keyboard layout through it.
        while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
    } catch {
        print("failed to start: \(error)")
        exit(1)
    }
}

/// Answers for Matrix when macOS takes this process for it. Opening Matrix.app (Finder, the Dock,
/// Spotlight) goes to whichever of its processes macOS picks, and that can be the service: also when
/// it is background-only, and also when the menu bar app is running. macOS then makes a menu bar app
/// of it and sends it a "reopen" event; without an answer the person is told "The application Matrix
/// is not open anymore". So it runs as an application that takes the event, and starts a Matrix that
/// has windows (which hands over to the one in the menu bar, if there is one).
@MainActor private final class ServiceApp: NSObject, NSApplicationDelegate {
    private static var shared: ServiceApp?
    private let stop: () -> Void
    private var opening = false
    private init(stop: @escaping () -> Void) { self.stop = stop }

    static func run(stop: @escaping () -> Void) {
        let d = ServiceApp(stop: stop); shared = d
        NSApplication.shared.delegate = d
        NSApplication.shared.run()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !opening else { return false }             // an impatient second click
        opening = true
        print("Matrix was opened; showing its window")
        let c = NSWorkspace.OpenConfiguration(); c.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: c) { _, error in
            if let error { print("could not open Matrix: \(error.localizedDescription)") }
            DispatchQueue.main.async { MainActor.assumeIsolated { ServiceApp.shared?.opening = false; stayInBackground() } }
        }
        return false
    }

    func applicationWillTerminate(_ note: Notification) { stop() }
}

/// Being opened makes this a menu bar app to macOS (see `ServiceApp`), and being refused a permission
/// can too. That is looked at now and then, and put right.
@MainActor private func stayInBackground() {
    guard NSApplication.shared.activationPolicy() != .prohibited else { return }
    NSApplication.shared.setActivationPolicy(.prohibited)
}

/// Asks the person at this Mac whether a client may use an app that needs approval. Return, Esc
/// and closing the alert all mean no.
enum ApprovalPrompt {
    static func ask(_ r: AppApprovalRequest, answered: @escaping (AppApprovalAnswer) -> Void) -> (() -> Void) {
        let app = r.app?.name ?? "this machine", minutes = Int(r.minutes.rounded(.up))
        var fields: [CFString: Any] = [
            kCFUserNotificationAlertHeaderKey: "Allow “\(r.client)” to use \(app)?",
            kCFUserNotificationAlertMessageKey: "It wants to type or click in \(app) on \(r.target).\n\nYou can change what is asked in Matrix, under Sharing > App Rules.",
            kCFUserNotificationDefaultButtonTitleKey: "Don’t Allow",
            kCFUserNotificationAlternateButtonTitleKey: minutes == 60 ? "Allow for 1 Hour" : "Allow for \(minutes) Minute\(minutes == 1 ? "" : "s")",
        ]
        // Without knowing the app there is nothing to write a rule about.
        if r.app != nil { fields[kCFUserNotificationOtherButtonTitleKey] = "Always Allow" }
        var error: Int32 = 0
        guard let n = CFUserNotificationCreate(nil, 0, CFOptionFlags(kCFUserNotificationNoteAlertLevel), &error, fields as CFDictionary) else {
            print("[server] cannot ask about \(app) (\(error)); refusing \(r.client)")
            answered(.deny)
            return {}
        }
        Thread.detachNewThread {
            var response: CFOptionFlags = 0
            guard CFUserNotificationReceiveResponse(n, 0, &response) == 0 else { answered(.deny); return }
            switch response & 0x3 {
            case CFOptionFlags(kCFUserNotificationAlternateResponse): answered(.allow)
            case CFOptionFlags(kCFUserNotificationOtherResponse): answered(.always)
            default: answered(.deny)
            }
        }
        return { CFUserNotificationCancel(n) }
    }
}

/// Shows the pairing code on this Mac's screen with a system alert, which works from a background
/// process without an app of its own. Its buttons cancel, or cancel and ignore further requests for
/// a while (for someone being pestered with them); the server takes it down once the code has been
/// typed into the viewer. The name is the requester's own claim, and is shown as one.
enum PairingPrompt {
    static func ask(clientName: String, code: String, dismissed: @escaping () -> Void, ignore: @escaping () -> Void) -> (() -> Void) {
        let fields: [CFString: Any] = [
            kCFUserNotificationAlertHeaderKey: "Pairing code for a device calling itself “\(clientName)”",
            kCFUserNotificationAlertMessageKey: "Type this code into Matrix on that device yourself to let it view and control this Mac:\n\n\(code)\n\nNever read or send this code to anyone: whoever has it can control this Mac. This closes by itself when pairing is done. If you did not ask for this, cancel.",
            kCFUserNotificationDefaultButtonTitleKey: "Cancel",
            kCFUserNotificationAlternateButtonTitleKey: "Ignore Requests for 15 Minutes",
        ]
        var error: Int32 = 0
        guard let n = CFUserNotificationCreate(nil, 0, CFOptionFlags(kCFUserNotificationNoteAlertLevel), &error, fields as CFDictionary) else {
            print("[server] cannot show the pairing code (\(error)); refusing \(clientName)")
            DispatchQueue.global().async { dismissed() }
            return {}
        }
        let lock = NSLock(); var takenDown = false
        Thread.detachNewThread {
            var response: CFOptionFlags = 0
            _ = CFUserNotificationReceiveResponse(n, 0, &response)
            lock.lock(); let byServer = takenDown; lock.unlock()
            guard !byServer else { return }
            if response & 0x3 == CFOptionFlags(kCFUserNotificationAlternateResponse) { ignore() }
            dismissed()                                    // the person pressed a button
        }
        return {
            lock.lock(); takenDown = true; lock.unlock()
            CFUserNotificationCancel(n)
        }
    }
}

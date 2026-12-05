import Foundation
import AVFoundation
import MatrixProtocol
import MatrixMedia
import MatrixServerCore

// matrix-server [--config file.json] [--state-dir dir] [--port n] [--host name] [--web-dir dir] [--tls-p12 file --tls-password pw]
//               [--relay wss://relay.example [--relay-secret s]]
//               [--log file] [--list-devices] [--list-clients] [--unpair <key prefix or name>] [--bitrate n] [--calm]
// Without --config it serves one synthetic test-pattern target with a simulated HID bridge.
// Capture cards need camera permission, which macOS only grants to app bundles: run the bundled
// "Matrix Server.app" (scripts/bundle) for targets with a "uvc" source.

let args = CommandLine.arguments
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: "--" + name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
if let log = opt("log") {       // an app bundle started with `open` has no terminal
    let path = (log as NSString).expandingTildeInPath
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
if config.webDir == nil {
    // Look for the browser client next to the app bundle or in the working directory.
    let candidates = [Bundle.main.resourceURL?.appendingPathComponent("web").path, FileManager.default.currentDirectoryPath + "/web"].compactMap { $0 }
    config.webDir = candidates.first { FileManager.default.fileExists(atPath: $0 + "/index.html") }
}

if config.targets.contains(where: { $0.source.kind == "uvc" }) && AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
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
    let port = try server.start()
    let host = opt("host") ?? ProcessInfo.processInfo.hostName
    print("targets: \(config.targets.map { "\($0.id) (\($0.source.kind))" }.joined(separator: ", "))")
    print("paired clients: \(store.allClients.count)")
    // A fresh pairing link on every start; it works once and expires after ten minutes.
    let pk = store.identity.publicKey.hex
    // Pairing links work once and expire after ten minutes. `kill -USR1 <pid>` prints a fresh pair.
    // --tenant name: the links printed pair clients into that tenant, which then see only its targets.
    let pairTenant = opt("tenant") ?? ServerConfig.defaultTenant
    if !config.targets.contains(where: { $0.tenant == pairTenant }) { print("note: no target belongs to tenant \(pairTenant)") }
    func printLinks() {
        print("pair: matrix://\(host):\(port)?pk=\(pk)&token=\(server.createPairingToken(tenant: pairTenant))\(config.tls != nil ? "&tls=1" : "")")
        if server.httpPort != 0 {
            let scheme = config.tls != nil ? "https" : "http"
            print("web:  \(scheme)://\(host):\(server.httpPort)/#pk=\(pk)&token=\(server.createPairingToken(tenant: pairTenant))&ws=\(port)")
            if config.tls == nil { print("      (browsers only run the web client over https or on localhost; see docs/running.md)") }
        }
        if let relay = config.relay, let u = URLComponents(string: relay.url), let rhost = u.host {
            let secure = u.scheme == "wss"
            let rport = u.port ?? (secure ? 443 : 80)
            print("relay pair: matrix://\(rhost):\(rport)/v1/client/\(server.relayRoom)?pk=\(pk)&token=\(server.createPairingToken(tenant: pairTenant))\(secure ? "&tls=1" : "")")
            print("relay web:  \(secure ? "https" : "http")://\(rhost)\(u.port.map { ":\($0)" } ?? "")/#pk=\(pk)&token=\(server.createPairingToken(tenant: pairTenant))&relay=\(server.relayRoom)")
        }
    }
    printLinks()
    print("pid \(ProcessInfo.processInfo.processIdentifier); send SIGUSR1 for new pairing links")
    signal(SIGHUP, SIG_IGN)
    let sighup = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
    sighup.setEventHandler { server.reloadClients(); print("reloaded paired clients: \(store.allClients.count)") }
    sighup.resume()
    signal(SIGUSR1, SIG_IGN)
    let sigusr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    sigusr1.setEventHandler { printLinks() }
    sigusr1.resume()
    signal(SIGINT, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigint.setEventHandler { server.stop(); exit(0) }
    sigint.resume()
    dispatchMain()
} catch {
    print("failed to start: \(error)")
    exit(1)
}

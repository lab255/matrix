import SwiftUI
import AVFoundation
import MatrixClient
import MatrixRemote

@main struct MatrixApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scene

    var body: some Scene {
        WindowGroup {
            Group {
                if let open = model.open { SessionView(open: open) { model.close() } } else { HomeView(model: model) }
            }
            .onOpenURL { model.offered($0) }
            .alert("Pair with \(model.offer?.host ?? "this Mac")?", isPresented: .init(get: { model.offer != nil }, set: { if !$0 { model.offer = nil } }), presenting: model.offer) { o in
                Button("Pair") { model.accept(o) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in Text("A link asks Matrix to connect to this Mac. Go on only if you made the link yourself.") }
        }
        .onChange(of: scene) { _, now in
            switch now {
            case .background: model.open?.session.suspend(); model.nearby.stop()
            case .inactive: model.open?.session.releaseKeys()
            case .active: model.open?.session.resume(); model.nearby.start()
            @unknown default: break
            }
        }
    }
}

/// A Mac being used, and the view its picture is in.
@MainActor final class OpenMac: Identifiable {
    let session: RemoteSession, screen: ScreenView
    init(name: String, attempts: [MatrixClient.Options], saved: SavedMacs) {
        screen = ScreenView()
        session = RemoteSession(name: name, attempts: attempts, saved: saved, sink: screen.sink)
        screen.session = session
        session.prepareSound = {
            try AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers)
            try AVAudioSession.sharedInstance().setActive(true)
        }
    }
}

@MainActor @Observable final class AppModel {
    struct Offer { let link: String, host: String }

    let saved = SavedMacs(file: URL.applicationSupportDirectory.appending(path: "Matrix/macs.json"))
    let nearby = NearbyMacs()
    private(set) var open: OpenMac?
    /// A pairing link another app opened, until the person says yes to it.
    var offer: Offer?
    /// What is wrong with what was typed, or with this device's key.
    var problem: String?

    private func me() -> RemoteDevice? {
        do {
            let pad = UIDevice.current.userInterfaceIdiom == .pad
            return RemoteDevice(name: UIDevice.current.name, kind: pad ? "ipad" : "iphone", identity: try Identity.load())
        } catch {
            problem = "This device's key could not be read from the keychain (\((error as? Identity.Unreadable)?.status ?? 0)). Unlock the device and try again."
            return nil
        }
    }

    func connect(_ mac: SavedMac) { if let me = me() { start(mac.name, Attempts.saved(mac, nearby: nearby.macs.first { $0.id == mac.id }, as: me)) } }
    func connect(_ mac: NearbyMac) { if let me = me() { start(mac.name, Attempts.nearby(mac, as: me)) } }
    @discardableResult func connect(typed text: String) -> Bool {
        guard let me = me() else { return false }
        let attempts = Attempts.typed(text, as: me)
        guard let first = attempts.first else { problem = "Enter a pairing link, or an address such as mini.local or 192.168.1.20."; return false }
        start(first.host, attempts); return true
    }

    func offered(_ url: URL) {
        guard let me = me(), let o = Attempts.typed(url.absoluteString, as: me).first else { problem = "That is not a complete Matrix pairing link."; return }
        offer = Offer(link: url.absoluteString, host: o.host)
    }
    func accept(_ o: Offer) { offer = nil; connect(typed: o.link) }

    private func start(_ name: String, _ attempts: [MatrixClient.Options]) {
        open?.session.end(); problem = nil
        let o = OpenMac(name: name, attempts: attempts, saved: saved)
        open = o; o.session.start()
        UIApplication.shared.isIdleTimerDisabled = true       // reading a screen is not touching it
    }
    func close() {
        open?.session.end(); open = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }
}

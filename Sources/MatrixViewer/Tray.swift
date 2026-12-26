import AppKit
import MatrixServerCore

/// The menu bar icon: sharing state at a glance, who is connected, and shortcuts to everything else.
/// Lives in whichever Matrix process is running; at login that is `Matrix --tray`, started by the
/// LaunchAgent `online.able.matrix.mac.tray` that `install-host` sets up.
final class TrayController: NSObject, NSMenuDelegate {
    private var item: NSStatusItem?
    private var timer: Timer?
    private var lastSymbol = ""

    // Set by the app delegate.
    var onStatus: (() -> Void)?
    var onSetup: (() -> Void)?
    var onPicker: (() -> Void)?
    var onConnect: ((SavedServer) -> Void)?
    /// The Macs this one is viewing now, each in its own window.
    var sessions: (() -> [ViewerSession])?

    var isInstalled: Bool { item != nil }

    func install() {
        guard item == nil else { return }
        let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu(); menu.delegate = self
        i.menu = menu
        item = i
        updateIcon()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.updateIcon() }
        timer?.tolerance = 0.5              // it runs all day: let macOS fold it in with other wake-ups
    }

    /// The sharing state, as the icon and the menu's first line show it.
    private enum State { case notShared, off, down, needsPermission, idle, watched, controlled }

    private func state(_ s: ServerStatus?) -> State {
        guard SharingService.installed else { return .notShared }
        if SharingService.isOff { return .off }
        guard let s else { return .down }
        if s.targets.contains(where: { ($0.problem ?? "").contains("not been allowed") || ($0.input && !$0.inputReady) }) { return .needsPermission }
        if s.viewers.contains(where: { !$0.controlling.isEmpty }) { return .controlled }
        if !s.viewers.isEmpty { return .watched }
        return .idle
    }

    private func updateIcon() {
        let symbol: String
        switch state(SharingService.status()) {
        case .notShared, .off: symbol = "display"
        case .down, .needsPermission: symbol = "exclamationmark.triangle"
        case .idle: symbol = "rectangle.on.rectangle"
        case .watched: symbol = "eye"
        case .controlled: symbol = "hand.point.up.left.fill"
        }
        guard symbol != lastSymbol, let button = item?.button else { return }
        lastSymbol = symbol
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Matrix")
        image?.isTemplate = true
        button.image = image
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = SharingService.status()
        let headline: String
        switch state(s) {
        case .notShared: headline = "This Mac is not shared"
        case .off: headline = "Sharing is off"
        case .down: headline = "Sharing is not running"
        case .needsPermission: headline = "Sharing needs permission"
        case .idle: headline = "Sharing is on: nobody connected"
        case .watched, .controlled: headline = "Sharing is on: \(s!.viewers.count) connected"
        }
        menu.addItem(disabled(headline))
        for v in s?.viewers ?? [] {
            menu.addItem(disabled("    \(v.name) — \(!v.controlling.isEmpty ? "in control" : !v.viewing.isEmpty ? "watching" : "connected")"))
        }
        menu.addItem(.separator())

        let off = SharingService.isOff
        if SharingService.installed {
            let onOff = action(off ? "Turn Sharing On" : "Turn Sharing Off", #selector(turn(_:)))
            onOff.representedObject = off
            if SharingService.switching { onOff.action = nil }
            menu.addItem(onOff)
        }
        if off {
        } else if SharingService.installed {
            if state(s) == .needsPermission || state(s) == .down { menu.addItem(action("Fix Sharing…", #selector(setup))) }
            let addresses = NSMenuItem(title: "Copy Address", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for a in SharingService.addresses() {
                let i = action("\(a.address)   \(a.label)", #selector(copyAddress(_:))); i.representedObject = a.address
                sub.addItem(i)
            }
            addresses.submenu = sub
            menu.addItem(addresses)
            menu.addItem(action("Copy New Pairing Link", #selector(copyLink)))
        } else {
            menu.addItem(action("Share This Mac…", #selector(setup)))
        }

        // Viewing other Macs.
        menu.addItem(.separator())
        let open = sessions?() ?? []
        if !open.isEmpty { menu.addItem(disabled("Viewing \(open.count == 1 ? "1 Mac" : "\(open.count) Macs")")) }
        for s in open {
            let item = NSMenuItem(title: "    \(s.displayName)\(s.haveControl ? " — in control" : "")", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let show = action("Show", #selector(showSession(_:))); show.representedObject = s
            let leave = action("Disconnect", #selector(disconnect(_:))); leave.representedObject = s
            sub.addItem(show); sub.addItem(leave)
            item.submenu = sub
            menu.addItem(item)
        }
        let connect = NSMenuItem(title: open.isEmpty ? "Connect to" : "Also Connect to", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for server in loadSavedServers() {
            let i = action(server.name ?? server.host, #selector(connectSaved(_:))); i.representedObject = server.serverKey
            sub.addItem(i)
        }
        if !sub.items.isEmpty { sub.addItem(.separator()) }
        sub.addItem(action("Other Server…", #selector(picker)))
        connect.submenu = sub
        menu.addItem(connect)

        menu.addItem(.separator())
        if SharingService.installed {
            menu.addItem(action("Sharing…", #selector(status)))
            if !off { menu.addItem(action("Restart Sharing", #selector(restart))) }
        }
        menu.addItem(.separator())
        menu.addItem(action(SharingService.installed && !off ? "Quit Matrix (sharing stays on)" : "Quit Matrix", #selector(quit)))
    }

    private func disabled(_ title: String) -> NSMenuItem { let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.isEnabled = false; return i }
    private func action(_ title: String, _ sel: Selector) -> NSMenuItem { let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self; return i }

    @objc private func status() { onStatus?() }
    @objc private func setup() { onSetup?() }
    @objc private func picker() { onPicker?() }
    @objc private func disconnect(_ sender: NSMenuItem) { (sender.representedObject as? ViewerSession)?.disconnect() }
    @objc private func showSession(_ sender: NSMenuItem) { (sender.representedObject as? ViewerSession)?.showWindow() }
    @objc private func restart() { SharingService.restart() }
    @objc private func turn(_ sender: NSMenuItem) {
        SharingService.askToTurn(on: sender.representedObject as? Bool == true) { [weak self] in self?.updateIcon() }
    }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func connectSaved(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, let s = loadSavedServers().first(where: { $0.serverKey == key }) else { return }
        onConnect?(s)
    }

    @objc private func copyAddress(_ sender: NSMenuItem) {
        guard let a = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(a, forType: .string)
    }

    @objc private func copyLink() {
        SharingService.newPairingLink { link in
            guard let link else { NSSound.beep(); return }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(link, forType: .string)
            // A quiet confirmation: a checkmark in the menu bar for a moment.
            let check = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: "Copied"); check?.isTemplate = true
            self.item?.button?.image = check
            self.lastSymbol = ""
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.updateIcon() }
        }
    }
}

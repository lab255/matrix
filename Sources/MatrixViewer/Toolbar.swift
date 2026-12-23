import AppKit
import MatrixProtocol

/// The toolbar of a Matrix window. Everything in it acts on the Mac on show, and says how that
/// Mac is: who has control, whether sound plays, whether it is being recorded, how good the
/// connection is. Controls for what a target does not have (other targets, several displays,
/// power buttons, recording) are not shown for it.
///
/// Every command here is in the menu bar too (see `AppDelegate.buildMenu`), built from the same
/// lists (`ViewerMenus`).
final class WorkspaceToolbar: NSObject, NSToolbarDelegate, NSMenuDelegate {
    private unowned let workspace: Workspace
    // A new identifier when the default set changes, so that a saved arrangement does not hide what is new.
    let toolbar = NSToolbar(identifier: "matrix.workspace.3")
    private var session: ViewerSession? { workspace.selectedSession }

    private enum ID {
        static let connect = NSToolbarItem.Identifier("connect")
        static let target = NSToolbarItem.Identifier("target")
        static let display = NSToolbarItem.Identifier("display")
        static let input = NSToolbarItem.Identifier("input")
        static let control = NSToolbarItem.Identifier("control")
        static let paste = NSToolbarItem.Identifier("paste")
        static let keys = NSToolbarItem.Identifier("keys")
        static let media = NSToolbarItem.Identifier("media")
        static let audio = NSToolbarItem.Identifier("audio")
        static let record = NSToolbarItem.Identifier("record")
        static let capture = NSToolbarItem.Identifier("capture")
        static let power = NSToolbarItem.Identifier("power")
        static let quality = NSToolbarItem.Identifier("quality")
        static let recording = NSToolbarItem.Identifier("recording")
        static let fullScreen = NSToolbarItem.Identifier("fullScreen")
    }

    /// The items in the toolbar now (not the copies the customisation sheet shows).
    private var items = [NSToolbarItem.Identifier: NSToolbarItem]()
    /// The displays the display control was last built for.
    private var displaysShown = [DisplayInfo]()
    private var popover: NSPopover?
    private let details = QualityDetails()

    init(workspace: Workspace) {
        self.workspace = workspace
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        // A test run with its own state directory leaves nothing in the person's preferences.
        toolbar.autosavesConfiguration = opt("state-dir") == nil
    }

    // MARK: what is in it

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, ID.connect, ID.target, ID.display, .flexibleSpace,
         ID.recording, ID.quality, ID.input, ID.keys, ID.media, ID.capture, ID.power, ID.fullScreen]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space]
    }
    /// The sidebar button stays where the sidebar is.
    func toolbarImmovableItemIdentifiers(_ toolbar: NSToolbar) -> Set<NSToolbarItem.Identifier> { [.toggleSidebar, .sidebarTrackingSeparator] }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar inserted: Bool) -> NSToolbarItem? {
        guard let item = make(id) else { return nil }
        if inserted {
            items[id] = item
            if let group = item as? NSToolbarItemGroup { for sub in group.subitems { items[sub.itemIdentifier] = sub } }
            DispatchQueue.main.async { [weak self] in self?.displaysShown = []; self?.update() }
        }
        return item
    }

    private func make(_ id: NSToolbarItem.Identifier) -> NSToolbarItem? {
        switch id {
        case ID.connect:
            return button(id, "Connect", palette: "Connect to a Mac", symbol: "plus", action: #selector(AppDelegate.showPicker), tip: "Connect to another Mac")
        case ID.target:
            let item = menuItem(id, "Target", palette: "Target", symbol: "server.rack", tip: "Show another of this Mac's targets")
            item.title = "Target"
            return item
        case ID.display:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Display"; item.paletteLabel = "Display"; item.toolTip = "Show another of the target's displays"
            // What the customisation sheet shows; `update` builds the real one for the target's displays.
            item.view = displayControl(for: [DisplayInfo(id: "1", name: "1", video: nil), DisplayInfo(id: "2", name: "2", video: nil)], selected: "1")
            return item
        case ID.input:
            let control = button(ID.control, "Take Control", palette: "Take Control", symbol: "hand.point.up.left", action: #selector(ViewerSession.toggleControl),
                                 tip: "Take control of the target's keyboard and pointer")
            let paste = button(ID.paste, "Type Clipboard", palette: "Type Clipboard", symbol: "doc.on.clipboard", action: #selector(ViewerSession.pasteClipboard),
                               tip: "Type this Mac's clipboard on the target")
            return group(id, "Control", palette: "Control and Type Clipboard", [control, paste])
        case ID.keys:
            return menuItem(id, "Send Keys", palette: "Send Keys", symbol: "keyboard", tip: "Send a key combination to the target")
        case ID.media:
            let audio = button(ID.audio, "Sound", palette: "Sound", symbol: "speaker.slash", action: #selector(ViewerSession.toggleAudio), tip: "Play the target's sound")
            let record = button(ID.record, "Record", palette: "Record", symbol: "record.circle", action: #selector(ViewerSession.toggleRecording),
                                tip: "Record the target's screen on the server")
            return group(id, "Sound", palette: "Sound and Record", [audio, record])
        case ID.capture:
            return menuItem(id, "Capture", palette: "Screenshot and Text", symbol: "camera", tip: "Save or copy a screenshot, or copy text from the screen")
        case ID.power:
            return menuItem(id, "Power", palette: "Power", symbol: "power", tip: "Press the target's power or reset button, or wake it")
        case ID.quality:
            let item = button(id, "Connection", palette: "Connection Quality", symbol: "cellularbars", action: #selector(Workspace.showQuality(_:)), tip: "Connection quality")
            item.target = workspace
            return item
        case ID.fullScreen:
            // The window's, not the Mac's: ⌃⌘F goes to a target that has the keyboard, and this does not.
            let item = button(id, "Full Screen", palette: "Full Screen", symbol: "arrow.up.left.and.arrow.down.right",
                              action: #selector(NSWindow.toggleFullScreen(_:)), tip: "Enter full screen")
            item.target = workspace.window
            item.visibilityPriority = .high
            return item
        case ID.recording:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Recording"; item.paletteLabel = "Recording Indicator"
            item.toolTip = "The server is recording this screen"
            item.view = RecordingLabel()
            item.isBordered = false
            // Never the first thing to be pushed into the overflow menu: it is there to be seen.
            item.visibilityPriority = .high
            return item
        default: return nil
        }
    }

    /// An item that does one thing. Enabled and disabled here (`update`), where the state is known.
    private func button(_ id: NSToolbarItem.Identifier, _ label: String, palette: String, symbol: String, action: Selector, tip: String) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        set(item, label: label, symbol: symbol, tip: tip)
        item.paletteLabel = palette
        item.action = action
        item.isBordered = true
        item.autovalidates = false
        return item
    }

    /// An item that opens a menu, filled in when it opens (`menuNeedsUpdate`).
    private func menuItem(_ id: NSToolbarItem.Identifier, _ label: String, palette: String, symbol: String, tip: String) -> NSMenuToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: id)
        set(item, label: label, symbol: symbol, tip: tip)
        item.paletteLabel = palette
        item.showsIndicator = true
        item.autovalidates = false
        let menu = NSMenu(title: label)
        menu.identifier = NSUserInterfaceItemIdentifier(id.rawValue)
        menu.delegate = self
        item.menu = menu
        return item
    }

    /// Related items side by side, as one control.
    private func group(_ id: NSToolbarItem.Identifier, _ label: String, palette: String, _ subitems: [NSToolbarItem]) -> NSToolbarItemGroup {
        let group = NSToolbarItemGroup(itemIdentifier: id)
        group.label = label; group.paletteLabel = palette
        group.subitems = subitems
        group.autovalidates = false
        return group
    }

    /// The label is also what VoiceOver calls the item, and the tooltip what it says it is for.
    /// - Parameter tint: for an item that is on (in control, sound playing, recording): its symbol
    ///   changes too, so the colour is never the only sign.
    private func set(_ item: NSToolbarItem, label: String, symbol: String, tip: String, tint: NSColor? = nil) {
        if item.label != label { item.label = label }
        if item.toolTip != tip { item.toolTip = tip }
        let key = "\(symbol)|\(tint?.description ?? "")"
        guard item.image?.accessibilityDescription != label || symbols[item.itemIdentifier] != key else { return }
        symbols[item.itemIdentifier] = key
        var image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        if let tint { image = image?.withSymbolConfiguration(.init(paletteColors: [tint])) }
        item.image = image
    }
    /// The symbol each item shows now, so that nothing is redrawn each second for no change.
    private var symbols = [NSToolbarItem.Identifier: String]()

    // MARK: keeping it in step

    /// Bring every item in line with the Mac on show. Called whenever that Mac, or anything about it, changes.
    func update() {
        let s = session, live = s?.isIn == true
        let t = live ? s?.target : nil
        let name = t?.name ?? "the target"
        // A target without a HID bridge, or one this Mac may only watch.
        let canControl = t?.hid == true && t?.viewOnly != true

        if let item = items[ID.control] {
            let have = s?.haveControl == true && live
            // Another viewer has control: the button says that pressing it takes over from them (and it asks first).
            let other = live && !have && s?.otherInControl == true
            set(item, label: have ? "Release Control" : other ? "Take Over" : "Take Control", symbol: have ? "hand.point.up.left.fill" : "hand.point.up.left",
                tip: have ? "Release control of \(name)" : !canControl && t != nil ? "\(name) can only be watched"
                    : other ? "Another viewer is in control of \(name). Take over its keyboard and pointer…" : "Take control of \(name)'s keyboard and pointer",
                tint: have ? .controlAccentColor : nil)
            item.isEnabled = canControl
        }
        if let item = items[ID.paste] {
            item.isEnabled = canControl
            item.toolTip = "Type this Mac's clipboard on \(name)"
        }
        if let item = items[ID.keys] {
            item.isEnabled = s?.haveControl == true && live
            item.toolTip = item.isEnabled || !live ? "Send a key combination to \(name)" : "Take control of \(name) to send it keys"
        }
        if let item = items[ID.audio] {
            let playing = s?.audio != nil && live
            set(item, label: playing ? "Mute" : "Sound", symbol: playing ? "speaker.wave.2" : "speaker.slash",
                tip: t?.audio == false ? "\(name) has no sound" : playing ? "Stop playing \(name)'s sound" : "Play \(name)'s sound",
                tint: playing ? .controlAccentColor : nil)
            item.isEnabled = t?.audio == true
        }
        if let item = items[ID.record] {
            let on = s?.isRecording == true && live
            set(item, label: on ? "Stop Recording" : "Record", symbol: "record.circle",
                tip: on ? "Stop the server's recording of \(name)" : "Record \(name)'s screen on the server", tint: on ? .systemRed : nil)
            item.isEnabled = t?.canRecord == true
        }
        if let group = items[ID.media] as? NSToolbarItemGroup, let audio = items[ID.audio], let record = items[ID.record] {
            // Record only where the server lets viewers record.
            let wanted = t?.canRecord == true ? [audio, record] : [audio]
            if group.subitems != wanted { group.subitems = wanted }
        }
        if let item = items[ID.capture] { item.isEnabled = s?.canCapture == true }
        if let item = items[ID.power] {
            // Nothing in it is for a viewer that may only watch.
            item.isHidden = !(t?.power == true || t?.wake == true) || t?.viewOnly == true
            item.isEnabled = !item.isHidden
        }
        if let item = items[ID.target] as? NSMenuToolbarItem {
            item.isHidden = !live || (s?.knownTargets.count ?? 0) < 2
            if let t, item.title != t.name { item.title = t.name }
            item.isEnabled = !item.isHidden
        }
        if let item = items[ID.display] {
            let all = live ? (s?.displays ?? []) : []
            item.isHidden = all.count < 2
            if all.count >= 2 { showDisplays(all, selected: s?.currentDisplay?.id, in: item) }
        }
        if let item = items[ID.recording] { item.isHidden = !(live && s?.isRecording == true) }
        if let item = items[ID.quality] {
            item.isHidden = s == nil
            let stats = live ? (s?.stats ?? StreamStats()) : StreamStats()
            let summary = live ? stats.summary : "Not connected"
            if item.toolTip != summary {
                item.toolTip = summary
                item.image = QualityIcon.image(stats.quality, description: summary)
            }
            item.isEnabled = s != nil
        }
        if let item = items[ID.fullScreen] {
            let full = workspace.inFullScreen
            set(item, label: full ? "Exit Full Screen" : "Full Screen",
                symbol: full ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                tip: full ? "Exit full screen" : "Enter full screen")
        }
        if popover?.isShown == true { refreshDetails() }
    }

    // MARK: displays

    private func showDisplays(_ all: [DisplayInfo], selected: String?, in item: NSToolbarItem) {
        let index = all.firstIndex { $0.id == selected } ?? 0
        if all.map(\.id) != displaysShown.map(\.id) || all.map(\.name) != displaysShown.map(\.name) {
            displaysShown = all
            item.view = displayControl(for: all, selected: selected)
            let form = NSMenuItem(title: "Display", action: nil, keyEquivalent: "")
            let menu = NSMenu(title: "Display"); menu.identifier = NSUserInterfaceItemIdentifier(ID.display.rawValue); menu.delegate = self
            form.submenu = menu
            item.menuFormRepresentation = form             // when the window is too narrow for the control
        }
        if let segments = item.view as? NSSegmentedControl, segments.selectedSegment != index { segments.selectedSegment = index }
        if let popup = item.view as? NSPopUpButton, popup.indexOfSelectedItem != index { popup.selectItem(at: index) }
        item.toolTip = "Showing \(all[index].name)"
    }

    /// Two or three displays side by side; more in a pop-up.
    private func displayControl(for all: [DisplayInfo], selected: String?) -> NSView {
        let index = all.firstIndex { $0.id == selected } ?? 0
        if DisplaySwitcher.usesSegments(count: all.count) {
            let control = NSSegmentedControl(labels: DisplaySwitcher.segmentTitles(all.map(\.name)), trackingMode: .selectOne, target: self, action: #selector(segmentChosen(_:)))
            for (i, d) in all.enumerated() { control.setToolTip(d.name, forSegment: i) }
            control.selectedSegment = index
            control.setAccessibilityLabel("Display")
            return control
        }
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: all.map(\.name))
        popup.selectItem(at: index)
        popup.target = self; popup.action = #selector(popupChosen(_:))
        popup.setAccessibilityLabel("Display")
        return popup
    }
    @objc private func segmentChosen(_ sender: NSSegmentedControl) { choose(display: sender.selectedSegment) }
    @objc private func popupChosen(_ sender: NSPopUpButton) { choose(display: sender.indexOfSelectedItem) }
    private func choose(display index: Int) {
        guard let s = session, s.displays.indices.contains(index) else { return }
        s.showDisplay(s.displays[index].id)
        workspace.focusSelected()                   // the control took the keyboard; the picture gets it back
    }

    // MARK: menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let s = session else { return }
        switch menu.identifier?.rawValue {
        case ID.target.rawValue: ViewerMenus.targets(into: menu, of: s)
        case ID.display.rawValue: ViewerMenus.displays(into: menu, of: s, shortcuts: false)
        case ID.keys.rawValue: ViewerMenus.sendKeys(into: menu, target: s)
        case ID.capture.rawValue: ViewerMenus.capture(into: menu, target: s, shortcuts: false)
        case ID.power.rawValue: ViewerMenus.power(into: menu, target: s, for: s.target)
        default: break
        }
    }

    // MARK: connection quality

    /// The figures behind the signal bars, in a popover under them.
    func showQuality() {
        guard let s = session else { return }
        if let popover, popover.isShown { popover.close(); return }
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = details
        popover = p
        refreshDetails()
        if let item = items[ID.quality], item.isVisible {
            p.show(relativeTo: item)
        } else {
            // The bars were taken out of the toolbar (or do not fit): from the picture's top corner instead.
            let v = s.view
            p.show(relativeTo: NSRect(x: v.bounds.maxX - 40, y: v.bounds.maxY - 8, width: 1, height: 1), of: v, preferredEdge: .minY)
        }
    }

    private func refreshDetails() {
        guard let s = session else { popover?.close(); return }
        details.show(s.isIn ? s.stats : StreamStats(), live: s.isIn, name: s.title.isEmpty ? s.displayName : s.title)
        details.showChoices(of: s)
    }
}

/// The lists of commands that the toolbar's menus and the menu bar share.
enum ViewerMenus {
    @discardableResult
    private static func add(_ menu: NSMenu, _ title: String, _ action: Selector, target: AnyObject?, key: String = "", modifiers: NSEvent.ModifierFlags = [.command, .shift]) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.target = target
        if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
        return item
    }

    /// - Parameter target: the session to act on, or nil for whichever is in front (the menu bar).
    static func sendKeys(into menu: NSMenu, target: AnyObject?) {
        for (i, keys) in ViewerSession.keysToSend.enumerated() {
            guard let keys else { menu.addItem(.separator()); continue }
            add(menu, keys.title, #selector(ViewerSession.sendKeys(_:)), target: target).tag = i
        }
    }

    /// - Parameter info: the target the menu is for: what it cannot do is left out. Nil (the menu
    ///   bar) lists everything, and what the target in front cannot do is disabled.
    static func power(into menu: NSMenu, target: AnyObject?, for info: TargetInfo? = nil) {
        let buttons = info?.power ?? true, wake = info?.wake ?? true
        // Wake first and on its own: it harms nothing, and must not be one slip of the pointer
        // away from the commands that switch a machine off.
        // Wake-on-LAN for a machine on the server's network; for the server's own Mac, its displays
        // woken as a person at it would. The viewer is not told which, and need not be.
        if wake { add(menu, "Wake", #selector(ViewerSession.powerWake), target: target) }
        guard buttons else { return }
        if wake { menu.addItem(.separator()) }
        // The buttons on the machine itself. Each may ask first (see `ViewerSession.confirmPower`),
        // hence the ellipses: the three that cut power always, the short press when the machine is
        // running or someone else is in control of it.
        add(menu, "Press Power Button…", #selector(ViewerSession.powerPress), target: target)
        add(menu, "Force Off…", #selector(ViewerSession.powerHold), target: target)
        add(menu, "Reset…", #selector(ViewerSession.powerReset), target: target)
        add(menu, "Power Cycle…", #selector(ViewerSession.powerCycle), target: target)
        if info == nil || info?.powerStep != nil {
            menu.addItem(.separator())
            // Not "Cancel": what has been switched off stays off (see `PowerCycle.stopTitle`).
            add(menu, "Stop Power Cycle and Leave Off", #selector(ViewerSession.powerCancel), target: target)
        }
    }

    /// - Parameter shortcuts: the menu bar's copy carries the shortcuts (one copy must, and only one).
    static func capture(into menu: NSMenu, target: AnyObject?, shortcuts: Bool) {
        add(menu, "Save Screenshot", #selector(ViewerSession.saveScreenshot), target: target, key: shortcuts ? "s" : "")
        add(menu, "Copy Screenshot", #selector(ViewerSession.copyScreenshot), target: target, key: shortcuts ? "s" : "", modifiers: [.command, .shift, .control])
        add(menu, "Copy Text from Screen…", #selector(ViewerSession.copyTextFromScreen), target: target, key: shortcuts ? "t" : "")
    }

    static func targets(into menu: NSMenu, of s: ViewerSession) {
        for t in s.knownTargets {
            let item = add(menu, t.name, #selector(ViewerSession.pickTarget(_:)), target: s)
            item.representedObject = t.tid
            item.state = t.tid == s.target?.tid ? .on : .off
        }
    }

    /// The layout the target's system is set to: read from it, or for the person to say.
    static func keyboard(into menu: NSMenu, of s: ViewerSession) {
        menu.autoenablesItems = false
        func note(_ text: String) { menu.addItem(withTitle: text, action: nil, keyEquivalent: "").isEnabled = false }
        guard let t = s.target else { return }
        guard t.layoutSource != "detected" else { note("\(LayoutName.title(t.layout)), as \(t.name) is set"); return }
        guard s.canSetLayout else { note("\(LayoutName.title(t.layout)), as the server is configured"); return }
        note("What \(t.name)’s own system is set to")
        let auto = add(menu, "Not Chosen Here", #selector(ViewerSession.pickLayout(_:)), target: s)
        auto.state = t.layoutSource == "chosen" ? .off : .on
        if t.layoutSource == "configured" { auto.title = "As the Server Is Configured (\(LayoutName.title(t.layout)))" }
        menu.addItem(.separator())
        for name in s.layoutsOffered {
            let item = add(menu, LayoutName.title(name), #selector(ViewerSession.pickLayout(_:)), target: s)
            item.representedObject = name
            item.state = t.layoutSource == "chosen" && t.layout == name ? .on : .off
        }
    }

    /// Add one choice of a quality: the menu item carries the whole of what it would give.
    private static func choice(_ menu: NSMenu, _ title: String, _ q: PictureQuality, of s: ViewerSession, detail: String? = nil) {
        let item = add(menu, title, #selector(ViewerSession.pickQuality(_:)), target: s)
        item.representedObject = q
        item.state = q == s.quality ? .on : .off
        item.toolTip = detail
    }

    /// View > Picture Quality: the simple choices, then each part by itself.
    static func quality(into menu: NSMenu, of s: ViewerSession) {
        menu.autoenablesItems = false
        guard s.takesQuality else { menu.addItem(withTitle: "\(s.displayName) needs a newer Matrix for this", action: nil, keyEquivalent: "").isEnabled = false; return }
        presets(into: menu, of: s)
        menu.addItem(.separator())
        for (title, fill) in [("Resolution", resolutions), ("Data Rate", bitrates), ("Frame Rate", frameRates)] as [(String, (NSMenu, ViewerSession) -> Void)] {
            let sub = NSMenu(title: title); sub.autoenablesItems = false
            fill(sub, s)
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = sub
        }
        var kept = s.quality; kept.keepsSize = kept.keepsSize == true ? nil : true
        choice(menu, "Keep Resolution on a Slow Connection", kept, of: s)
        menu.items.last?.state = s.quality.keepsSize == true ? .on : .off
        menu.addItem(.separator())
        add(menu, "Try Full Quality Now", #selector(ViewerSession.retryQuality), target: s).isEnabled = s.stats.reduced
    }

    static func presets(into menu: NSMenu, of s: ViewerSession) {
        for p in PictureQuality.presets { choice(menu, p.name, p.quality, of: s, detail: p.detail) }
        if s.quality.preset == nil { choice(menu, "Custom", s.quality, of: s) }
    }
    static func resolutions(into menu: NSMenu, of s: ViewerSession) {
        var q = s.quality; q.height = nil
        choice(menu, s.screenSize.map { "Full Size (\($0.width) × \($0.height))" } ?? "Full Size", q, of: s)
        for h in PictureQuality.heights(below: s.screenSize?.height, chosen: s.quality.height) {
            q.height = h
            choice(menu, PictureQuality.sizeName(height: h, of: s.screenSize), q, of: s)
        }
    }
    static func bitrates(into menu: NSMenu, of s: ViewerSession) {
        var q = s.quality; q.bitrate = nil
        choice(menu, "Automatic", q, of: s)
        for b in Set(PictureQuality.bitrates + [s.quality.bitrate].compactMap { $0 }).sorted(by: >) { q.bitrate = b; choice(menu, "Up to \(b / 1_000_000) Mbit/s", q, of: s) }
    }
    static func frameRates(into menu: NSMenu, of s: ViewerSession) {
        var q = s.quality; q.fps = nil
        choice(menu, "Automatic", q, of: s)
        for f in Set(PictureQuality.frameRates + [s.quality.fps].compactMap { $0 }).sorted(by: >) { q.fps = f; choice(menu, "Up to \(f) fps", q, of: s) }
    }

    /// The resolution of the shared Mac's own display, which everyone looking at it sees change.
    static func displayResolution(into menu: NSMenu, of s: ViewerSession) {
        menu.autoenablesItems = false
        let modes = s.displayModes
        guard !modes.isEmpty else { menu.addItem(withTitle: "Cannot be set from here", action: nil, keyEquivalent: "").isEnabled = false; return }
        func wish(_ title: String, _ w: DisplayWish?) {
            let item = add(menu, title, #selector(ViewerSession.pickDisplayWish(_:)), target: s)
            item.representedObject = w
            item.state = w == s.displayWish ? .on : .off
        }
        wish("Its Own Resolution", nil)
        wish("Match This Window", .matchWindow)
        menu.addItem(.separator())
        let sharp = modes.contains { $0.hidpi == true }
        for m in modes { wish("\(m.width) × \(m.height)" + (sharp && m.hidpi != true ? " (Low Resolution)" : ""), .mode(m)) }
    }

    static func displays(into menu: NSMenu, of s: ViewerSession, shortcuts: Bool) {
        for (i, d) in s.displays.enumerated() {
            let item = add(menu, d.name, #selector(ViewerSession.pickDisplay(_:)), target: s, key: shortcuts && i < 9 ? "\(i + 1)" : "", modifiers: [.command, .option])
            item.representedObject = d.id
            item.state = d.id == s.currentDisplay?.id ? .on : .off
        }
    }
}

/// The signal bars: how many are filled says the quality, and so does the colour.
enum QualityIcon {
    static func color(_ quality: ConnectionQuality) -> NSColor {
        switch quality {
        case .good: return .systemGreen
        case .fair: return .systemOrange
        case .poor: return .systemRed
        case .unknown: return .secondaryLabelColor
        }
    }

    /// - Parameter description: what VoiceOver reads for it ("Connection good, 12 ms").
    static func image(_ quality: ConnectionQuality, description: String?, pointSize: CGFloat? = nil) -> NSImage? {
        var config = NSImage.SymbolConfiguration(paletteColors: [color(quality)])
        if let pointSize { config = config.applying(.init(pointSize: pointSize, weight: .semibold)) }
        return NSImage(systemSymbolName: "cellularbars", variableValue: quality.bars, accessibilityDescription: description)?.withSymbolConfiguration(config)
    }

    /// A small copy for the sidebar and the full-screen tabs, with its words as tooltip and for VoiceOver.
    static func view(_ stats: StreamStats, pointSize: CGFloat = 11) -> NSImageView {
        let v = NSImageView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.setContentHuggingPriority(.required, for: .horizontal)
        show(stats, in: v, pointSize: pointSize)
        return v
    }

    static func show(_ stats: StreamStats, in v: NSImageView, pointSize: CGFloat = 11) {
        v.image = image(stats.quality, description: stats.summary, pointSize: pointSize)
        v.toolTip = stats.summary
        v.setAccessibilityLabel(stats.summary)
    }
}

/// "Recording", with its red dot, in the toolbar while the screen on show is being recorded.
final class RecordingLabel: NSView {
    init() {
        super.init(frame: .zero)
        let label = NSTextField(labelWithString: "Recording")
        label.font = .preferredFont(forTextStyle: .body).withWeight(.medium)
        label.textColor = .labelColor
        let row = NSStackView(views: [RecordingDot(size: 9), label]); row.spacing = 6; row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 4), row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Recording")
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// What the popover under the signal bars shows: the stream's figures, refreshed each second.
final class QualityDetails: NSViewController {
    private let icon = NSImageView()
    private let headline = NSTextField(labelWithString: "")
    private let caption = NSTextField(labelWithString: "")
    private var values = [String: NSTextField]()
    /// What can be chosen: the picture's quality in one word, its parts, and the display behind it.
    private let reducedNote = NSTextField(wrappingLabelWithString: "")
    private let retry = NSButton(title: "Try Full Quality Now", target: nil, action: nil)
    private let presets = NSPopUpButton(), resolution = NSPopUpButton(), bitrate = NSPopUpButton(), frameRate = NSPopUpButton(), display = NSPopUpButton()
    private let presetNote = NSTextField(wrappingLabelWithString: "")
    private let keep = NSButton(checkboxWithTitle: "Keep resolution on a slow connection", target: nil, action: nil)
    private let advanced = NSButton(title: "Advanced", target: nil, action: nil)
    private var choices = NSStackView(), simpleGrid = NSGridView(), displayGrid = NSGridView(), advancedGrid = NSGridView()
    private let displayRule = NSBox.separator()
    private var column = NSStackView()
    private var showsAdvanced = false
    /// What the pop-up menus were last filled from: refilling them each second would close an open one.
    private var filledFrom = ""
    private weak var session: ViewerSession?
    private static let rows = ["Latency", "Frame Rate", "Resolution", "Codec", "Bitrate", "Missed Frames", "Decode Errors"]

    override func loadView() {
        headline.font = .preferredFont(forTextStyle: .headline)
        caption.font = .preferredFont(forTextStyle: .subheadline); caption.textColor = .secondaryLabelColor
        caption.lineBreakMode = .byTruncatingTail
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setAccessibilityElement(false)                 // the headline says it in words
        let titles = NSStackView(views: [headline, caption]); titles.orientation = .vertical; titles.alignment = .leading; titles.spacing = 1
        let header = NSStackView(views: [icon, titles]); header.spacing = 10; header.alignment = .centerY

        let grid = NSGridView()
        for title in Self.rows {
            let name = NSTextField(labelWithString: title)
            name.font = .preferredFont(forTextStyle: .body); name.textColor = .secondaryLabelColor
            name.setAccessibilityElement(false)             // read together with its value
            let value = NSTextField(labelWithString: "–")
            // Figures that change each second must not make the column jiggle.
            value.font = .monospacedDigitSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular)
            value.isSelectable = true
            values[title] = value
            grid.addRow(with: [name, value])
        }
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 6; grid.columnSpacing = 10
        grid.rowAlignment = .firstBaseline

        let rule = NSBox.separator()
        choices = makeChoices()
        column = NSStackView(views: [header, rule, grid, choices])
        column.orientation = .vertical; column.alignment = .leading; column.spacing = 12
        column.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        column.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: root.topAnchor), column.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor),
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor), column.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            root.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
            rule.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -36),
            choices.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -36),
        ])
        view = root
    }

    private func makeChoices() -> NSStackView {
        func grid(_ rows: [(String, NSPopUpButton)]) -> NSGridView {
            let g = NSGridView()
            for (title, popup) in rows {
                let name = NSTextField(labelWithString: title)
                name.font = .preferredFont(forTextStyle: .body); name.textColor = .secondaryLabelColor
                name.setAccessibilityElement(false)
                popup.setAccessibilityLabel(title)
                popup.widthAnchor.constraint(equalToConstant: 200).isActive = true
                g.addRow(with: [name, popup])
            }
            g.column(at: 0).xPlacement = .trailing
            g.column(at: 0).width = 92                     // the two grids line up
            g.rowSpacing = 8; g.columnSpacing = 10; g.rowAlignment = .firstBaseline
            return g
        }
        for note in [reducedNote, presetNote] {
            note.font = .preferredFont(forTextStyle: .subheadline); note.textColor = .secondaryLabelColor
            note.preferredMaxLayoutWidth = 314
        }
        retry.target = self; retry.action = #selector(retryChosen); retry.controlSize = .small
        keep.target = self; keep.action = #selector(keepChosen)
        advanced.setButtonType(.onOff); advanced.bezelStyle = .disclosure; advanced.title = ""
        advanced.target = self; advanced.action = #selector(advancedChosen)
        advanced.setAccessibilityLabel("Advanced")
        let word = NSButton(title: "Advanced", target: self, action: #selector(advancedWordChosen))
        word.isBordered = false; word.setAccessibilityElement(false)
        let toggle = NSStackView(views: [advanced, word]); toggle.spacing = 4
        simpleGrid = grid([("Picture", presets)])
        displayGrid = grid([("Display", display)])
        advancedGrid = grid([("Resolution", resolution), ("Data Rate", bitrate), ("Frame Rate", frameRate)])
        let rule = NSBox.separator()
        let stack = NSStackView(views: [reducedNote, retry, rule, simpleGrid, presetNote, toggle, advancedGrid, keep, displayRule, displayGrid])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        for r in [rule, displayRule] { r.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    @objc private func retryChosen() { session?.retryQuality() }
    @objc private func keepChosen() {
        guard let s = session else { return }
        var q = s.quality; q.keepsSize = keep.state == .on ? true : nil
        s.setQuality(q)
    }
    @objc private func advancedWordChosen() { advanced.state = advanced.state == .on ? .off : .on; advancedChosen() }
    @objc private func advancedChosen() {
        showsAdvanced = advanced.state == .on
        if let session { showChoices(of: session) }
    }

    /// The choices, for a server that takes them.
    func showChoices(of s: ViewerSession) {
        _ = view
        if session !== s { session = s; filledFrom = ""; showsAdvanced = s.quality.preset == nil }
        choices.isHidden = !(s.isIn && s.takesQuality)
        reducedNote.isHidden = !s.stats.reduced; retry.isHidden = !s.stats.reduced
        reducedNote.stringValue = "The picture is reduced to \(s.stats.width) × \(s.stats.height) while the connection is slow. It goes back by itself."
        let now = "\(s.quality) \(String(describing: s.screenSize)) \(String(describing: s.displayWish)) \(s.displayModes)"
        if now != filledFrom {
            filledFrom = now
            for (popup, fill) in [(presets, ViewerMenus.presets), (resolution, ViewerMenus.resolutions), (bitrate, ViewerMenus.bitrates),
                                  (frameRate, ViewerMenus.frameRates), (display, ViewerMenus.displayResolution)] as [(NSPopUpButton, (NSMenu, ViewerSession) -> Void)] {
                let menu = NSMenu(); menu.autoenablesItems = false
                fill(menu, s)
                popup.menu = menu
                popup.select(menu.items.first { $0.state == .on } ?? menu.items.first)
            }
            displayGrid.isHidden = s.displayModes.isEmpty; displayRule.isHidden = s.displayModes.isEmpty
            keep.state = s.quality.keepsSize == true ? .on : .off
            presetNote.stringValue = s.quality.preset?.detail ?? "As set under Advanced."
        }
        advanced.state = showsAdvanced ? .on : .off
        advancedGrid.isHidden = !showsAdvanced; keep.isHidden = !showsAdvanced
        fit()
    }

    func show(_ stats: StreamStats, live: Bool, name: String) {
        _ = view
        let quality = live ? stats.quality : .unknown
        icon.image = QualityIcon.image(quality, description: nil, pointSize: 22)
        headline.stringValue = !live ? "Not connected" : quality == .unknown ? "Measuring the connection…" : "Connection is \(quality.word)"
        caption.stringValue = name
        let have = live && !stats.codec.isEmpty
        set("Latency", stats.p50.map { p50 in StreamStats.milliseconds(p50) + (stats.p95.map { " (p95 \(StreamStats.milliseconds($0)))" } ?? "") })
        set("Frame Rate", have ? "\(stats.fps) fps" : nil)
        set("Resolution", have ? "\(stats.width) × \(stats.height)" : nil)
        set("Codec", have ? StreamStats.codecName(stats.codec) : nil)
        set("Bitrate", have ? stats.bitsPerSecond.map(StreamStats.bitrate) : nil)
        set("Missed Frames", have ? "\(stats.gaps.formatted())" + (stats.gaps > 0 ? " (\(stats.recentGaps.formatted()) in the last \(StreamStats.gapWindow) s)" : "") : nil)
        set("Decode Errors", have ? stats.decodeErrors.formatted() : nil)
        fit()
    }

    /// The popover grows and shrinks with what it says. Measured without the view's own frame, which
    /// is still the size it had.
    private func fit() {
        var size = column.fittingSize
        size.width = max(size.width, 350)
        if preferredContentSize != size { preferredContentSize = size }
    }

    private func set(_ row: String, _ value: String?) {
        guard let field = values[row] else { return }
        let text = value ?? "–"
        if field.stringValue != text { field.stringValue = text }
        field.setAccessibilityLabel("\(row): \(value ?? "not known")")
    }
}

private extension NSBox {
    static func separator() -> NSBox {
        let box = NSBox(); box.boxType = .separator
        return box
    }
}

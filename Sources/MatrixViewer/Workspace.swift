import AppKit

/// A Matrix window: a sidebar listing Home and the Macs open in it, and the one selected on the
/// right. In full screen the sidebar hides and a row of tabs (top or bottom, see Settings) takes
/// its place. The main window has Home; with "each Mac in a window of its own" the others hold one
/// Mac each and start with the sidebar hidden.
///
/// Menu commands reach the selected Mac's session through the window (`supplementalTarget`), so
/// the menu bar always acts on the machine being looked at.
final class Workspace: NSObject, NSWindowDelegate, NSMenuItemValidation, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSToolbarDelegate {
    enum Item: Equatable {
        case home, session(ViewerSession)
        static func == (a: Item, b: Item) -> Bool {
            switch (a, b) {
            case (.home, .home): return true
            case (.session(let x), .session(let y)): return x === y
            default: return false
            }
        }
    }

    unowned let app: AppDelegate
    let window: WorkspaceWindow
    /// Only the main window has Home.
    let home: HomeView?
    private(set) var sessions = [ViewerSession]()
    private(set) var selected: Item?
    var selectedSession: ViewerSession? { if case .session(let s) = selected { return s }; return nil }

    let split = NSSplitViewController()
    private var sidebarItem: NSSplitViewItem!
    private let table = NSTableView()
    private let detail = DetailView()
    private var rows = [Row]()
    private var syncingSelection = false
    private(set) var inFullScreen = false
    private var sidebarCollapsedBeforeFullScreen = false

    private enum Row { case header(String), home, session(ViewerSession), favorite(SavedServer) }

    init(app: AppDelegate, home: HomeView?) {
        self.app = app; self.home = home
        window = WorkspaceWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 760),
                                 styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.workspace = self
        window.title = "Matrix"
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.tabbingMode = .disallowed               // the sidebar and the full-screen tabs do this job
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.minSize = NSSize(width: 640, height: 420)
        window.delegate = self

        // Sidebar.
        let column = NSTableColumn(identifier: .init("item"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .sourceList
        table.dataSource = self; table.delegate = self
        table.floatsGroupRows = false
        table.menu = NSMenu(); table.menu?.delegate = self
        let sidebarScroll = NSScrollView()
        sidebarScroll.documentView = table
        sidebarScroll.hasVerticalScroller = true; sidebarScroll.drawsBackground = false
        let sidebarVC = NSViewController(); sidebarVC.view = sidebarScroll
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarVC)
        sidebarItem.minimumThickness = 190; sidebarItem.maximumThickness = 320
        sidebarItem.canCollapse = true
        split.addSplitViewItem(sidebarItem)

        // Detail.
        let detailVC = NSViewController(); detailVC.view = detail
        detail.tabBar.onSelect = { [weak self] item in self?.select(item) }
        detail.tabBar.onClose = { [weak self] s in self?.app.close(s) }
        if let home { detail.addContent(home) }
        let detailItem = NSSplitViewItem(viewController: detailVC)
        detailItem.minimumThickness = 420
        split.addSplitViewItem(detailItem)
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1240, height: 760))

        let toolbar = NSToolbar(identifier: "matrix.workspace")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        if home != nil {
            window.setFrameAutosaveName("Matrix Main")
        } else {
            sidebarItem.isCollapsed = true          // one Mac: the picture gets the whole window
        }
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged), name: ViewerSettings.changed, object: nil)
        reloadSidebar()
        if home != nil { select(.home) }
    }

    // MARK: items

    func add(_ s: ViewerSession) {
        guard !sessions.contains(where: { $0 === s }) else { return }
        sessions.append(s)
        s.workspace = self
        detail.addContent(s.view)
        reloadSidebar()
        select(.session(s))
    }

    func remove(_ s: ViewerSession) {
        guard let i = sessions.firstIndex(where: { $0 === s }) else { return }
        let wasSelected = selectedSession === s
        if wasSelected { s.leaveFront(); window.makeFirstResponder(nil) }
        sessions.remove(at: i)
        s.view.removeFromSuperview()
        if s.workspace === self { s.workspace = nil }
        if wasSelected {
            selected = nil
            // The next Mac down the list, else the one above, else Home.
            if !sessions.isEmpty { select(.session(sessions[min(i, sessions.count - 1)])) }
            else if home != nil { select(.home) }
        }
        reloadSidebar()
        if sessions.isEmpty && home == nil { window.close() }
    }

    func select(_ item: Item) {
        if item == selected { focusSelected(); return }
        selectedSession?.leaveFront()
        window.makeFirstResponder(nil)
        selected = item
        switch item {
        case .home: detail.show(home)
        case .session(let s): detail.show(s.view)
        }
        syncSidebarSelection()
        updateTitle()
        updateTabs()
        focusSelected()
        app.selectionChanged(self)
    }

    /// The keyboard goes to the Mac on show (it can be got back with ⌃⌥⌘).
    func focusSelected() {
        if let s = selectedSession { window.makeFirstResponder(s.view) }
    }

    func showHome() {
        guard home != nil else { return }
        select(.home)
        window.makeKeyAndOrderFront(nil)
    }

    /// Everything that can be selected, in sidebar order.
    var items: [Item] { (home != nil ? [Item.home] : []) + sessions.map { .session($0) } }

    // MARK: titles

    /// A session's title, status or picture details changed.
    func sessionChanged(_ s: ViewerSession) {
        if selectedSession === s { updateTitle() }
        if let row = rows.firstIndex(where: { if case .session(let x) = $0 { return x === s }; return false }) {
            table.reloadData(forRowIndexes: [row], columnIndexes: [0])
        }
        detail.tabBar.refresh(s)
    }

    private func updateTitle() {
        switch selected {
        case .session(let s):
            window.title = s.title.isEmpty ? s.displayName : s.title
            window.subtitle = s.subtitle
        default:
            window.title = "Matrix"
            window.subtitle = sessions.isEmpty ? "" : "\(sessions.count) open"
        }
    }

    // MARK: full screen and tabs

    @objc private func settingsChanged() { updateTabs() }

    private func updateTabs() {
        let pos = ViewerSettings.current.fullScreenTabs
        detail.tabBar.set(items: items, selected: selected)
        detail.tabPosition = inFullScreen && pos != .hidden && items.count > 1 ? pos : nil
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        inFullScreen = true
        sidebarCollapsedBeforeFullScreen = sidebarItem.isCollapsed
        sidebarItem.isCollapsed = true
        updateTabs()
    }
    func windowWillExitFullScreen(_ notification: Notification) {
        inFullScreen = false
        sidebarItem.isCollapsed = sidebarCollapsedBeforeFullScreen
        updateTabs()
    }
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposed: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        proposed.union([.autoHideToolbar, .autoHideMenuBar, .fullScreen])
    }

    // MARK: window

    func windowDidResignKey(_ notification: Notification) { selectedSession?.leaveFront() }
    func windowDidBecomeKey(_ notification: Notification) { app.selectionChanged(self) }
    func windowWillClose(_ notification: Notification) {
        // Closing a window disconnects the Macs in it (⌘W closes only the one on show).
        for s in sessions { app.close(s) }
        app.workspaceClosed(self)
    }

    /// ⌘W: the Mac on show; with Home on show, the window.
    @objc func closeTab(_ sender: Any?) {
        if let s = selectedSession { app.close(s) } else { window.performClose(sender) }
    }
    @objc func showHomeItem(_ sender: Any?) { if home != nil { select(.home) } else { app.showHome() } }
    /// ⌘1…⌘9: the open Macs in sidebar order.
    @objc func selectNumbered(_ sender: NSMenuItem) {
        if sessions.indices.contains(sender.tag - 1) { select(.session(sessions[sender.tag - 1])) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(selectNumbered(_:)):
            let i = item.tag - 1
            item.isHidden = !sessions.indices.contains(i)
            if !item.isHidden { item.title = sessions[i].displayName; item.state = selectedSession === sessions[i] ? .on : .off }
            return !item.isHidden
        case #selector(showHomeItem(_:)):
            item.state = selected == .home ? .on : .off
            return true
        default: return true
        }
    }

    // MARK: sidebar

    private func reloadSidebar() {
        var r = [Row]()
        if home != nil { r.append(.home) }
        if !sessions.isEmpty {
            if home != nil { r.append(.header("Open")) }
            r += sessions.map { .session($0) }
        }
        if let home {
            let openKeys = Set(sessions.compactMap { $0.serverKey?.hex })
            let favs = home.favorites.filter { !openKeys.contains($0.serverKey) }
            if !favs.isEmpty { r.append(.header("Favourites")); r += favs.map { .favorite($0) } }
        }
        rows = r
        table.reloadData()
        syncSidebarSelection()
        updateTabs()
        updateTitle()
    }

    /// Home's list changed (favourites, what is online).
    func savedChanged() { reloadSidebar() }

    private func syncSidebarSelection() {
        syncingSelection = true; defer { syncingSelection = false }
        let index = rows.firstIndex { row in
            switch (row, selected) {
            case (.home, .home?): return true
            case (.session(let s), .session(let t)?): return s === t
            default: return false
            }
        }
        if let index { table.selectRowIndexes([index], byExtendingSelection: false) } else { table.deselectAll(nil) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { if case .header = rows[row] { return true }; return false }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { if case .header = rows[row] { return false }; return true }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] { case .header: return 26; case .home: return 32; default: return 40 }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let title):
            let l = NSTextField(labelWithString: title)
            l.font = .systemFont(ofSize: 11, weight: .semibold); l.textColor = .secondaryLabelColor
            return l
        case .home:
            return SidebarCell(symbol: "house", name: "Home", detail: nil, dot: nil)
        case .session(let s):
            return SidebarCell(symbol: "display", name: s.displayName, detail: s.sidebarStatus, dot: s.sidebarDot)
        case .favorite(let f):
            let online = home?.isOnline(f) == true
            return SidebarCell(symbol: "star", name: f.name ?? f.host, detail: online ? "Online" : "Not on this network",
                               dot: online ? NSColor.systemGreen.withAlphaComponent(0.55) : nil, dimmed: true)
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncingSelection, rows.indices.contains(table.selectedRow) else { return }
        switch rows[table.selectedRow] {
        case .home: select(.home)
        case .session(let s): select(.session(s))
        case .favorite(let f):
            // Not open yet: connect, and watch it happen on Home.
            select(.home)
            app.choose(.saved(f))
        case .header: break
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard rows.indices.contains(table.clickedRow) else { return }
        switch rows[table.clickedRow] {
        case .session(let s):
            menu.addItem(MenuAction("Show") { [weak self] in self?.select(.session(s)) })
            if let key = s.serverKey?.hex, let saved = home?.saved.first(where: { $0.serverKey == key }) {
                let fav = saved.favorite == true
                menu.addItem(MenuAction(fav ? "Remove from Favourites" : "Add to Favourites") { [weak self] in self?.home?.favorite(saved, !fav) })
            }
            menu.addItem(.separator())
            menu.addItem(MenuAction("Disconnect") { [weak self] in self?.app.close(s) })
        case .favorite(let f):
            menu.addItem(MenuAction("Connect") { [weak self] in self?.select(.home); self?.app.choose(.saved(f)) })
            menu.addItem(MenuAction("Remove from Favourites") { [weak self] in self?.home?.favorite(f, false) })
        default: break
        }
    }

    // MARK: toolbar

    private static let connectItem = NSToolbarItem.Identifier("connect")
    private static let controlItem = NSToolbarItem.Identifier("control")
    private static let pasteItem = NSToolbarItem.Identifier("paste")
    private static let audioItem = NSToolbarItem.Identifier("audio")
    private static let fullScreenItem = NSToolbarItem.Identifier("fullscreen")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, Self.connectItem, .flexibleSpace, Self.controlItem, Self.pasteItem, Self.audioItem]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let spec: (String, String, Selector)
        switch id {
        case Self.connectItem: spec = ("Connect to a Mac", "plus", #selector(AppDelegate.showPicker))
        case Self.controlItem: spec = ("Take Control", "hand.point.up.left", #selector(ViewerSession.takeControl))
        case Self.pasteItem: spec = ("Type Clipboard on Target", "doc.on.clipboard", #selector(ViewerSession.pasteClipboard))
        case Self.audioItem: spec = ("Play Target Audio", "speaker.wave.2", #selector(ViewerSession.toggleAudio))
        case Self.fullScreenItem: spec = ("Full Screen", "arrow.up.left.and.arrow.down.right", #selector(NSWindow.toggleFullScreen(_:)))
        default: return nil
        }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = spec.0; item.toolTip = spec.0
        item.image = NSImage(systemSymbolName: spec.1, accessibilityDescription: spec.0)
        item.action = spec.2
        item.isBordered = true
        return item
    }
}

/// The window of a `Workspace`: hands menu and toolbar commands to the Mac on show.
final class WorkspaceWindow: NSWindow {
    weak var workspace: Workspace?
    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        if let s = workspace?.selectedSession, s.responds(to: action) { return s }
        if let w = workspace, w.responds(to: action) { return w }
        if let split = workspace?.split, split.responds(to: action) { return split }
        return super.supplementalTarget(forAction: action, sender: sender)
    }
}

/// The right-hand side: the selected item's view, and in full screen the tabs above or below it.
final class DetailView: NSView {
    let tabBar = TabBar()
    var tabPosition: ViewerSettings.TabBar? { didSet { if tabPosition != oldValue { needsLayout = true } } }
    private var shown: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addSubview(tabBar)
    }
    required init?(coder: NSCoder) { fatalError() }

    func addContent(_ v: NSView) {
        v.translatesAutoresizingMaskIntoConstraints = true
        v.isHidden = v !== shown
        addSubview(v, positioned: .below, relativeTo: tabBar)
        needsLayout = true
    }

    /// Show one view. The others stay in place, hidden, so their pictures keep running.
    func show(_ v: NSView?) {
        shown = v
        for s in subviews where s !== tabBar { s.isHidden = s !== v }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        var r = bounds
        r.size.height -= safeAreaInsets.top                 // below the title bar and toolbar
        let h: CGFloat = 34
        switch tabPosition {
        case .top?:
            tabBar.frame = NSRect(x: r.minX, y: r.maxY - h, width: r.width, height: h)
            r.size.height -= h
        case .bottom?:
            tabBar.frame = NSRect(x: r.minX, y: r.minY, width: r.width, height: h)
            r.origin.y += h; r.size.height -= h
        default: break
        }
        tabBar.isHidden = tabPosition == nil || tabPosition == .hidden
        for s in subviews where s !== tabBar { s.frame = r }
    }
}

/// Tabs for Home and each open Mac, shown in full screen in place of the sidebar.
final class TabBar: NSVisualEffectView {
    var onSelect: ((Workspace.Item) -> Void)?
    var onClose: ((ViewerSession) -> Void)?
    private let stack = NSStackView()
    private var tabs = [(item: Workspace.Item, view: Tab)]()

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .headerView; blendingMode = .withinWindow; state = .active
        stack.orientation = .horizontal; stack.spacing = 4; stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(items: [Workspace.Item], selected: Workspace.Item?) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        tabs = items.map { item in
            let t: Tab
            switch item {
            case .home: t = Tab(symbol: "house", title: "Home", dot: nil)
            case .session(let s):
                t = Tab(symbol: nil, title: s.displayName, dot: s.sidebarDot)
                t.onClose = { [weak self] in self?.onClose?(s) }
            }
            t.selected = item == selected
            t.onClick = { [weak self] in self?.onSelect?(item) }
            stack.addArrangedSubview(t)
            return (item, t)
        }
    }

    func refresh(_ s: ViewerSession) {
        for t in tabs where t.item == .session(s) { t.view.update(title: s.displayName, dot: s.sidebarDot) }
    }
}

/// One tab: a dot or icon, the name, and (for a Mac, on hover) a close button.
final class Tab: NSView {
    var onClick: (() -> Void)?
    var onClose: (() -> Void)? { didSet { close.isHidden = onClose == nil || !hovering } }
    var selected = false { didSet { updateLook() } }
    private let label = NSTextField(labelWithString: "")
    private let dot = StatusDot(color: .clear, size: 7)
    private let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Disconnect") ?? NSImage(), target: nil, action: nil)
    private var hovering = false { didSet { updateLook() } }

    init(symbol: String?, title: String, dot color: NSColor?) {
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = 6
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        close.isBordered = false; close.symbolConfiguration = .init(pointSize: 9, weight: .bold)
        close.target = self; close.action = #selector(closePressed); close.isHidden = true
        var views: [NSView] = []
        if let symbol {
            let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
            icon.symbolConfiguration = .init(pointSize: 12, weight: .medium)
            views.append(icon)
        } else {
            views.append(dot)
        }
        views += [label, close]
        let s = NSStackView(views: views); s.spacing = 6; s.alignment = .centerY
        s.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 8)
        s.translatesAutoresizingMaskIntoConstraints = false
        addSubview(s)
        NSLayoutConstraint.activate([
            s.leadingAnchor.constraint(equalTo: leadingAnchor), s.trailingAnchor.constraint(equalTo: trailingAnchor),
            s.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(equalToConstant: 26),
            widthAnchor.constraint(lessThanOrEqualToConstant: 220), widthAnchor.constraint(greaterThanOrEqualToConstant: 90),
        ])
        update(title: title, dot: color)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(title: String, dot color: NSColor?) {
        label.stringValue = title
        dot.color = color ?? .clear
    }

    private func updateLook() {
        close.isHidden = onClose == nil || !hovering
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = selected ? NSColor.controlAccentColor.withAlphaComponent(0.25).cgColor
                : hovering ? NSColor.labelColor.withAlphaComponent(0.08).cgColor : NSColor.clear.cgColor
        }
        label.textColor = selected ? .labelColor : .secondaryLabelColor
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() } }
    @objc private func closePressed() { onClose?() }
}

/// A sidebar row: icon, name, an optional line of status, and an optional dot.
final class SidebarCell: NSTableCellView {
    init(symbol: String, name: String, detail: String?, dot: NSColor?, dimmed: Bool = false) {
        super.init(frame: .zero)
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        icon.contentTintColor = dimmed ? .secondaryLabelColor : .controlAccentColor
        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .systemFont(ofSize: 13, weight: detail == nil ? .regular : .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.textColor = dimmed ? .secondaryLabelColor : .labelColor
        textField = nameLabel; imageView = icon
        let text = NSStackView(views: [nameLabel]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 1
        if let detail {
            let d = NSTextField(labelWithString: detail)
            d.font = .systemFont(ofSize: 11); d.textColor = .secondaryLabelColor; d.lineBreakMode = .byTruncatingTail
            text.addArrangedSubview(d)
        }
        for v in text.arrangedSubviews { v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        var views: [NSView] = [icon, text]
        if let dot { views.append(NSView()); views.append(StatusDot(color: dot, size: 8)) }
        let s = NSStackView(views: views); s.spacing = 8; s.alignment = .centerY
        s.translatesAutoresizingMaskIntoConstraints = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        addSubview(s)
        NSLayoutConstraint.activate([
            s.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), s.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            s.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

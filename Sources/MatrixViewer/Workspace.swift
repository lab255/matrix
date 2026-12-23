import AppKit

/// A Matrix window: a sidebar listing Home and the Macs open in it, and the one selected on the
/// right. In full screen the sidebar hides and a row of tabs (top or bottom, see Settings) takes
/// its place. The main window has Home; with "each Mac in a window of its own" the others hold one
/// Mac each and start with the sidebar hidden.
///
/// Menu commands reach the selected Mac's session through the window (`supplementalTarget`), so
/// the menu bar always acts on the machine being looked at.
final class Workspace: NSObject, NSWindowDelegate, NSMenuItemValidation, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    enum Item: Equatable {
        /// `favorite` is a starred Mac that is not open, by its key: selecting it shows a page
        /// that offers to connect, rather than connecting.
        case home, session(ViewerSession), favorite(String)
        static func == (a: Item, b: Item) -> Bool {
            switch (a, b) {
            case (.home, .home): return true
            case (.session(let x), .session(let y)): return x === y
            case (.favorite(let x), .favorite(let y)): return x == y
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
    private let table = SidebarTable()
    /// Settings, at the foot of the sidebar: the same window as Matrix > Settings… (⌘,).
    let sharingButton = SidebarButton(symbol: "rectangle.on.rectangle", title: "Sharing", help: "Shows who can use this Mac, and what they may do", shortcut: "⌘I")
    let settingsButton = SidebarButton(symbol: "gearshape", title: "Settings", help: "Opens Matrix settings", shortcut: "⌘,")
    private let detail = DetailView()
    /// The page for a favourite that is selected but not open.
    private let prompt = ConnectPrompt()
    private var rows = [Row]()
    private var syncingSelection = false
    private(set) var inFullScreen = false
    private var sidebarCollapsedBeforeFullScreen = false
    private(set) lazy var bar = WorkspaceToolbar(workspace: self)
    /// Test hook (`--preview tabs`): show the full-screen tabs in a window, to look at them.
    static var showsTabsInWindow = false

    private enum Row { case header(String), note(String), home, session(ViewerSession), favorite(SavedServer) }
    /// The open Macs in sidebar order (favourites first), which ⌘1…⌘9 and the tabs follow.
    private(set) var orderedSessions = [ViewerSession]()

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
        table.target = self; table.doubleAction = #selector(activateRow)
        table.onReturn = { [weak self] in self?.activateRow() }
        table.onTab = { [weak self] in
            // Tab from a Mac's row goes into its picture; from any other row, wherever Tab goes next.
            guard let self, self.selectedSession != nil else { return false }
            self.focusSelected(); return true
        }
        table.setAccessibilityLabel("Macs")
        let sidebarScroll = NSScrollView()
        sidebarScroll.documentView = table
        sidebarScroll.hasVerticalScroller = true; sidebarScroll.drawsBackground = false
        // The list of other Macs above; this Mac's own sharing, and Settings, pinned below it.
        settingsButton.target = app; settingsButton.action = #selector(AppDelegate.showSettings)
        sharingButton.target = app; sharingButton.action = #selector(AppDelegate.showSharing)
        let sidebarView = NSView()
        for v in [sidebarScroll, sharingButton, settingsButton] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; sidebarView.addSubview(v) }
        NSLayoutConstraint.activate([
            sidebarScroll.topAnchor.constraint(equalTo: sidebarView.topAnchor),
            sidebarScroll.leadingAnchor.constraint(equalTo: sidebarView.leadingAnchor),
            sidebarScroll.trailingAnchor.constraint(equalTo: sidebarView.trailingAnchor),
            sidebarScroll.bottomAnchor.constraint(equalTo: sharingButton.topAnchor, constant: -6),
            sharingButton.leadingAnchor.constraint(equalTo: settingsButton.leadingAnchor),
            sharingButton.trailingAnchor.constraint(equalTo: settingsButton.trailingAnchor),
            sharingButton.bottomAnchor.constraint(equalTo: settingsButton.topAnchor),
            sharingButton.heightAnchor.constraint(equalToConstant: 32),
            // As wide as the list's row highlights.
            settingsButton.leadingAnchor.constraint(equalTo: sidebarView.leadingAnchor, constant: 10),
            settingsButton.trailingAnchor.constraint(equalTo: sidebarView.trailingAnchor, constant: -10),
            settingsButton.bottomAnchor.constraint(equalTo: sidebarView.bottomAnchor, constant: -10),
            settingsButton.heightAnchor.constraint(equalToConstant: 32),
        ])
        // Tab from the list (from any row but an open Mac's, whose Tab goes into its picture) reaches it.
        table.nextKeyView = sharingButton
        sharingButton.nextKeyView = settingsButton
        settingsButton.nextKeyView = table
        let sidebarVC = NSViewController(); sidebarVC.view = sidebarView
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarVC)
        sidebarItem.minimumThickness = 190; sidebarItem.maximumThickness = 320
        sidebarItem.canCollapse = true
        split.addSplitViewItem(sidebarItem)

        // Detail.
        let detailVC = NSViewController(); detailVC.view = detail
        detail.tabBar.onSelect = { [weak self] item in self?.select(item) }
        detail.tabBar.onClose = { [weak self] s in self?.app.close(s) }
        if let home { detail.addContent(home) }
        detail.addContent(prompt)
        let detailItem = NSSplitViewItem(viewController: detailVC)
        detailItem.minimumThickness = 420
        split.addSplitViewItem(detailItem)
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1240, height: 760))

        window.toolbar = bar.toolbar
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
        bar.update()
        if sessions.isEmpty && home == nil { window.close() }
    }

    /// Put an item on show.
    /// - Parameter focus: also give a Mac's picture the keyboard. False when the sidebar is being
    ///   walked with the arrow keys: the keyboard stays there until Return or Tab sends it across.
    func select(_ item: Item, focus: Bool = true) {
        if item == selected { if focus { focusSelected() }; return }
        selectedSession?.leaveFront()
        if window.firstResponder !== table { window.makeFirstResponder(nil) }
        selected = item
        switch item {
        case .home: detail.show(home)
        case .session(let s): detail.show(s.view)
        case .favorite: updatePrompt(); detail.show(prompt)
        }
        syncSidebarSelection()
        updateTitle()
        updateTabs()
        bar.update()
        if focus { focusSelected() }
        app.selectionChanged(self)
        // Once the keyboard has settled where it is going (the picture hears of it a moment later).
        if case .session(let s) = item { DispatchQueue.main.async { if self.selectedSession === s { s.cameOnShow() } } }
        app.updateVideoVisibility()
    }

    /// Whether a Mac's picture can be seen: it is the one selected, and the window is on screen,
    /// not minimised, and not wholly covered.
    func isOnShow(_ s: ViewerSession) -> Bool {
        selectedSession === s && window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    /// The keyboard goes to the Mac on show (it can be got back with ⌃⌥⌘).
    func focusSelected() {
        if let s = selectedSession { window.makeFirstResponder(s.view) }
    }

    /// The favourite whose page is on show, if it is still one.
    private var selectedFavorite: SavedServer? {
        guard case .favorite(let key)? = selected else { return nil }
        return home?.favorites.first { $0.serverKey == key }
    }

    /// Fill in the page of the selected favourite: who it is, and how connecting to it is going.
    private func updatePrompt() {
        guard let home, let f = selectedFavorite else { return }
        prompt.show(name: f.name ?? f.host, detail: home.detail(f), attempt: home.attempts[f.serverKey])
        prompt.onConnect = { [weak self] in self?.app.choose(.saved(f)) }
    }

    /// Return or a double click on a sidebar row: connect to a favourite, type into an open Mac.
    @objc private func activateRow() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard rows.indices.contains(row) else { return }
        switch rows[row] {
        case .favorite(let f): select(.favorite(f.serverKey), focus: false); app.choose(.saved(f))
        case .session(let s): select(.session(s))
        case .home: select(.home); home?.focusAddress()
        case .header, .note: break
        }
    }

    func showHome() {
        guard home != nil else { return }
        select(.home)
        window.makeKeyAndOrderFront(nil)
    }

    /// Everything that can be selected, in sidebar order.
    var items: [Item] { (home != nil ? [Item.home] : []) + orderedSessions.map { .session($0) } }

    // MARK: titles

    /// A session's title, status or picture details changed.
    func sessionChanged(_ s: ViewerSession) {
        if selectedSession === s { updateTitle(); bar.update() }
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
        case .favorite:
            window.title = selectedFavorite.map { $0.name ?? $0.host } ?? "Matrix"
            window.subtitle = "Not connected"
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
        detail.tabPosition = (inFullScreen || Self.showsTabsInWindow) && pos != .hidden && items.count > 1 ? pos : nil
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
    func windowDidEnterFullScreen(_ notification: Notification) { bar.update() }
    func windowDidExitFullScreen(_ notification: Notification) { bar.update() }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { inFullScreen = false; sidebarItem.isCollapsed = sidebarCollapsedBeforeFullScreen; updateTabs(); bar.update() }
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
    /// View > Connection Quality, and the signal bars in the toolbar.
    @objc func showQuality(_ sender: Any?) { bar.showQuality() }
    /// ⌘1…⌘9: the open Macs in sidebar order.
    @objc func selectNumbered(_ sender: NSMenuItem) {
        if orderedSessions.indices.contains(sender.tag - 1) { select(.session(orderedSessions[sender.tag - 1])) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(selectNumbered(_:)):
            let i = item.tag - 1
            item.isHidden = !orderedSessions.indices.contains(i)
            if !item.isHidden { item.title = orderedSessions[i].displayName; item.state = selectedSession === orderedSessions[i] ? .on : .off }
            return !item.isHidden
        case #selector(showHomeItem(_:)):
            item.state = selected == .home ? .on : .off
            return true
        case #selector(showQuality(_:)): return selectedSession != nil
        default: return true
        }
    }

    // MARK: sidebar

    /// Home, then every favourite (an open one as its live Mac, the others offering to connect),
    /// then the other open Macs. A window of its own for one Mac has just that Mac.
    private func reloadSidebar() {
        var r = [Row]()
        var listed = [ViewerSession]()
        if let home {
            r.append(.home)
            r.append(.header("Favourites"))
            if home.favorites.isEmpty { r.append(.note("Star a Mac on Home to keep it here.")) }
            for f in home.favorites {
                if let s = sessions.first(where: { $0.serverKey?.hex == f.serverKey }) { r.append(.session(s)); listed.append(s) }
                else { r.append(.favorite(f)) }
            }
        }
        let others = sessions.filter { s in !listed.contains { $0 === s } }
        if !others.isEmpty {
            if home != nil { r.append(.header("Open")) }
            r += others.map { .session($0) }
        }
        orderedSessions = listed + others
        rows = r
        table.reloadData()
        if case .favorite(let key)? = selected {
            if selectedFavorite != nil, !sessions.contains(where: { $0.serverKey?.hex == key }) {
                updatePrompt()
            } else if let s = sessions.first(where: { $0.serverKey?.hex == key }) {
                select(.session(s), focus: false)       // it has just been opened
            } else {
                select(.home, focus: false)             // no longer a favourite
            }
        }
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
            case (.favorite(let f), .favorite(let key)?): return f.serverKey == key
            default: return false
            }
        }
        if let index { table.selectRowIndexes([index], byExtendingSelection: false) } else { table.deselectAll(nil) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { if case .header = rows[row] { return true }; return false }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        switch rows[row] { case .header, .note: return false; default: return true }
    }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] { case .header: return 26; case .home, .note: return 32; default: return 40 }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let title):
            let l = NSTextField(labelWithString: title)
            l.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold); l.textColor = .secondaryLabelColor
            return l
        case .note(let text):
            let l = NSTextField(wrappingLabelWithString: text)
            l.font = .preferredFont(forTextStyle: .subheadline); l.textColor = .tertiaryLabelColor
            let cell = NSTableCellView(); cell.addSubview(l); l.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), l.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
                l.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        case .home:
            return SidebarCell(symbol: "house", name: "Home", detail: nil, indicator: .none)
        case .session(let s):
            return SidebarCell(symbol: "display", name: s.displayName, detail: s.sidebarStatus, indicator: s.indicator,
                               stats: s.isIn && !s.noSignal ? s.stats : nil, recording: s.isIn && s.isRecording)
        case .favorite(let f):
            let online = home?.isOnline(f) == true
            let elsewhere = app.sessions.contains { $0.serverKey?.hex == f.serverKey }
            let detail: String
            switch home?.attempts[f.serverKey] {
            case .connecting?: detail = "Connecting…"
            case .failed?: detail = "Could not connect"
            case nil: detail = elsewhere ? "Open in another window" : online ? "Online" : "Not on this network"
            }
            return SidebarCell(symbol: "star", name: f.name ?? f.host, detail: detail, indicator: online ? .online : .none, dimmed: true)
        }
    }

    /// Selecting a row shows it, and no more: a favourite's page offers to connect (Return or a
    /// double click does it), and a Mac picked with the arrow keys leaves the keyboard in the
    /// sidebar. A Mac picked with the mouse gets the keyboard, as clicking its picture would give it.
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncingSelection, rows.indices.contains(table.selectedRow) else { return }
        let byKeyboard = NSApp.currentEvent?.type == .keyDown
        switch rows[table.selectedRow] {
        case .home: select(.home, focus: false)
        case .session(let s): select(.session(s), focus: !byKeyboard)
        case .favorite(let f): select(.favorite(f.serverKey), focus: false)
        case .header, .note: break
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
            menu.addItem(MenuAction("Connect") { [weak self] in self?.select(.favorite(f.serverKey), focus: false); self?.app.choose(.saved(f)) })
            menu.addItem(MenuAction("Remove from Favourites") { [weak self] in self?.home?.favorite(f, false) })
        default: break
        }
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

    /// Esc with the keyboard on this Mac (the picture gets it first when it has the keyboard):
    /// it still stops a paste being typed on the Mac on show.
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 0x35, workspace?.selectedSession?.stopTyping() == true { return }
        super.keyDown(with: event)
    }
}

/// The sidebar's table: Return acts on the selected row, and Tab can be sent on into the picture.
final class SidebarTable: NSTableView {
    var onReturn: (() -> Void)?
    /// True if Tab was used; false to let it move to the next control as usual.
    var onTab: (() -> Bool)?
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: onReturn?()                                    // Return, Enter
        case 48 where !event.modifierFlags.contains(.shift):        // Tab
            if onTab?() != true { super.keyDown(with: event) }
        default: super.keyDown(with: event)
        }
    }
}

/// The page for a favourite that is selected in the sidebar but not open: who it is, how
/// connecting to it is going, and a button to connect.
final class ConnectPrompt: NSView {
    var onConnect: (() -> Void)?
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let statusIcon = NSImageView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let connect = NSButton(title: "Connect", target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        let icon = NSImageView(image: NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 56, weight: .light)
        icon.contentTintColor = .secondaryLabelColor
        nameLabel.font = .preferredFont(forTextStyle: .title1).withWeight(.semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .preferredFont(forTextStyle: .body); detailLabel.textColor = .secondaryLabelColor
        detailLabel.alignment = .center
        statusLabel.font = .preferredFont(forTextStyle: .body); statusLabel.alignment = .center
        statusIcon.symbolConfiguration = .init(textStyle: .body)
        statusIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Failed")
        statusIcon.contentTintColor = .systemOrange
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityElement(false)
        let status = NSStackView(views: [spinner, statusIcon, statusLabel]); status.spacing = 6; status.alignment = .centerY
        connect.target = self; connect.action = #selector(pressed)
        connect.bezelStyle = .rounded; connect.controlSize = .large; connect.keyEquivalent = "\r"
        let column = NSStackView(views: [icon, nameLabel, detailLabel, status, connect])
        column.orientation = .vertical; column.alignment = .centerX; column.spacing = 8
        column.setCustomSpacing(14, after: icon); column.setCustomSpacing(18, after: detailLabel); column.setCustomSpacing(18, after: status)
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.centerXAnchor.constraint(equalTo: centerXAnchor), column.centerYAnchor.constraint(equalTo: centerYAnchor),
            column.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -64),
            column.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(name: String, detail: String, attempt: HomeView.Attempt?) {
        nameLabel.stringValue = name
        detailLabel.stringValue = detail
        let busy = attempt == .connecting
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        spinner.isHidden = !busy
        switch attempt {
        case .connecting?: statusLabel.stringValue = "Connecting…"; statusIcon.isHidden = true
        case .failed(let why)?: statusLabel.stringValue = why; statusIcon.isHidden = false
        case nil: statusLabel.stringValue = ""; statusIcon.isHidden = true
        }
        statusLabel.superview?.isHidden = attempt == nil
        connect.title = attempt == nil || busy ? "Connect" : "Try Again"
        connect.isEnabled = !busy
    }

    @objc private func pressed() { onConnect?() }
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
        let h = TabBar.height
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

/// Tabs for Home and each open Mac, shown in full screen in place of the sidebar: a capsule of
/// glass holding the tabs, or a solid one where transparency is to be reduced.
final class TabBar: NSView {
    static let height: CGFloat = 40
    var onSelect: ((Workspace.Item) -> Void)?
    var onClose: ((ViewerSession) -> Void)?
    private let stack = NSStackView()
    private var backdrop: NSView?
    private var tabs = [(item: Workspace.Item, view: Tab)]()

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .horizontal; stack.spacing = 2; stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 3, bottom: 0, right: 3)
        stack.translatesAutoresizingMaskIntoConstraints = false
        buildBackdrop()
        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Open Macs")
        // Reduce Transparency and Increase Contrast can be switched while the tabs are up.
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(buildBackdrop),
                                                          name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { NSWorkspace.shared.notificationCenter.removeObserver(self) }

    @objc private func buildBackdrop() {
        backdrop?.removeFromSuperview()
        stack.removeFromSuperview()
        let radius = (Self.height - 8) / 2
        let holder: NSView
        if HUD.reduceTransparency {
            // No glass: a solid capsule with an edge, which is what the system's own bars turn into.
            let solid = TabBackdrop(radius: radius)
            solid.addSubview(stack)
            holder = solid
        } else {
            let glass = NSGlassEffectView()
            glass.cornerRadius = radius
            glass.contentView = stack
            holder = glass
        }
        holder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(holder)
        NSLayoutConstraint.activate([
            holder.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), holder.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            holder.topAnchor.constraint(equalTo: topAnchor, constant: 4), holder.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: holder.leadingAnchor), stack.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            stack.topAnchor.constraint(equalTo: holder.topAnchor), stack.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
        ])
        backdrop = holder
    }

    func set(items: [Workspace.Item], selected: Workspace.Item?) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        tabs = items.compactMap { item in
            let t: Tab
            switch item {
            case .home: t = Tab(symbol: "house", title: "Home", indicator: .none)
            case .session(let s):
                t = Tab(symbol: nil, title: s.displayName, indicator: s.indicator)
                t.onClose = { [weak self] in self?.onClose?(s) }
                t.update(title: s.displayName, indicator: s.indicator, stats: s.isIn && !s.noSignal ? s.stats : nil, recording: s.isIn && s.isRecording)
            case .favorite: return nil              // not open: it has no tab
            }
            t.selected = item == selected
            t.onClick = { [weak self] in self?.onSelect?(item) }
            stack.addArrangedSubview(t)
            return (item, t)
        }
        setAccessibilityChildren(tabs.map(\.view))
    }

    func refresh(_ s: ViewerSession) {
        for t in tabs where t.item == .session(s) {
            t.view.update(title: s.displayName, indicator: s.indicator, stats: s.isIn && !s.noSignal ? s.stats : nil, recording: s.isIn && s.isRecording)
        }
    }
}

/// What the tabs sit on where there is to be no glass: the window's own colour, with an edge.
private final class TabBackdrop: NSView {
    private let radius: CGFloat
    init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.cornerRadius = radius; layer?.cornerCurve = .continuous
        layer?.borderWidth = HUD.increaseContrast ? 1.5 : 1
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            layer?.borderColor = (HUD.increaseContrast ? NSColor.labelColor : NSColor.separatorColor).cgColor
        }
    }
}

/// One tab: a dot or icon, the name, the Mac's signal bars and a red dot while it is recorded, and
/// (for a Mac, on hover) a close button.
final class Tab: NSView {
    var onClick: (() -> Void)?
    var onClose: (() -> Void)? { didSet { close.isHidden = onClose == nil || !hovering } }
    var selected = false { didSet { updateLook() } }
    private let label = NSTextField(labelWithString: "")
    private let dot = StatusDot(.none, size: 9)
    private let bars = QualityIcon.view(StreamStats())
    private let recording = RecordingDot(size: 7)
    private let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Disconnect") ?? NSImage(), target: nil, action: nil)
    private var hovering = false { didSet { updateLook() } }

    init(symbol: String?, title: String, indicator: StatusIndicator) {
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = 13; layer?.cornerCurve = .continuous
        label.font = .preferredFont(forTextStyle: .callout).withWeight(.medium)
        // To VoiceOver the tab is one thing: its name and state, selected or not, and a way to close it.
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityRoleDescription("tab")
        dot.setAccessibilityElement(false)
        bars.setAccessibilityElement(false)
        bars.isHidden = true; recording.isHidden = true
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
        views += [label, recording, bars, close]
        let s = NSStackView(views: views); s.spacing = 6; s.alignment = .centerY
        s.edgeInsets = NSEdgeInsets(top: 0, left: 11, bottom: 0, right: 9)
        s.translatesAutoresizingMaskIntoConstraints = false
        addSubview(s)
        NSLayoutConstraint.activate([
            s.leadingAnchor.constraint(equalTo: leadingAnchor), s.trailingAnchor.constraint(equalTo: trailingAnchor),
            s.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(equalToConstant: 26),
            widthAnchor.constraint(lessThanOrEqualToConstant: 240), widthAnchor.constraint(greaterThanOrEqualToConstant: 90),
        ])
        update(title: title, indicator: indicator)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// - Parameters:
    ///   - stats: the stream's figures, for the signal bars; nil where there is no picture to measure.
    ///   - recording: the screen it shows is being recorded.
    func update(title: String, indicator: StatusIndicator, stats: StreamStats? = nil, recording isRecording: Bool = false) {
        label.stringValue = title
        dot.indicator = indicator
        dot.setAccessibilityElement(false)
        bars.isHidden = stats == nil
        if let stats { QualityIcon.show(stats, in: bars) }
        bars.setAccessibilityElement(false)
        recording.isHidden = !isRecording
        recording.toolTip = "Recording"
        let said = [title, indicator.label.isEmpty ? nil : indicator.label.lowercased(), isRecording ? "recording" : nil, stats.map { $0.summary.lowercased() }]
        setAccessibilityLabel(said.compactMap { $0 }.joined(separator: ", "))
        close.setAccessibilityLabel("Disconnect \(title)")
        toolTip = indicator.label.isEmpty ? nil : "\(title): " + ([indicator.label.lowercased()] + (isRecording ? ["recording"] : [])).joined(separator: ", ")
    }

    override func accessibilityPerformPress() -> Bool { onClick?(); return true }

    private func updateLook() {
        setAccessibilityValue(selected)
        close.isHidden = onClose == nil || !hovering
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // Increase Contrast: the selected tab is told apart by more than a tint.
            let strong = HUD.increaseContrast
            layer?.backgroundColor = selected ? NSColor.controlAccentColor.withAlphaComponent(strong ? 0.45 : 0.25).cgColor
                : hovering ? NSColor.labelColor.withAlphaComponent(0.08).cgColor : NSColor.clear.cgColor
            layer?.borderWidth = selected && strong ? 1.5 : 0
            layer?.borderColor = NSColor.labelColor.cgColor
        }
        label.textColor = selected ? .labelColor : .secondaryLabelColor
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateLook() }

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

/// A command at the foot of the sidebar, laid out like a row of it (symbol, then name) and drawn
/// like one when the pointer is over it. It is a button to VoiceOver, named as the rows are, by
/// its title; Tab reaches it whether or not keyboard navigation is on, and Return or Space presses it.
final class SidebarButton: NSView {
    weak var target: AnyObject?
    var action: Selector?
    private let icon: NSImageView
    private let label: NSTextField
    private var hovering = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet { needsDisplay = true } }

    /// - Parameters:
    ///   - help: what pressing it does, for VoiceOver's hint.
    ///   - shortcut: the menu's key equivalent for the same command, shown in the tooltip.
    init(symbol: String, title: String, help: String, shortcut: String? = nil) {
        icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        label = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        icon.symbolConfiguration = .init(textStyle: .body)
        icon.contentTintColor = .controlAccentColor
        label.font = .preferredFont(forTextStyle: .body)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let s = NSStackView(views: [icon, label]); s.spacing = 8; s.alignment = .centerY
        s.translatesAutoresizingMaskIntoConstraints = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(s)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 20),
            // The highlight spans the button as a row's spans the row; the symbol sits where the rows' do.
            s.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            s.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            s.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        toolTip = shortcut.map { "\(title) (\($0))" } ?? title
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        setAccessibilityHelp(help)
        // The parts are read as the button, not one by one.
        icon.setAccessibilityElement(false); label.setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError() }

    var title: String { label.stringValue }

    private func press() { if let action { NSApp.sendAction(action, to: target, from: self) } }
    override func accessibilityPerformPress() -> Bool { press(); return true }

    override func draw(_ dirtyRect: NSRect) {
        guard hovering || pressed else { return }
        (pressed ? NSColor.tertiaryLabelColor : NSColor.quaternaryLabelColor).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    // The pointer: drawn as hovered, pressed while the button is held over it, pressed on release over it.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseDragged(with event: NSEvent) { pressed = bounds.contains(convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if inside { press() }
    }

    // The keyboard.
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill() }
    override var focusRingMaskBounds: NSRect { bounds }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76, 49: press()                    // Return, Enter, Space
        default: super.keyDown(with: event)
        }
    }
}

/// A sidebar row: icon, name, an optional line of status, and an optional dot.
final class SidebarCell: NSTableCellView {
    /// - Parameters:
    ///   - stats: an open Mac's stream, shown as small signal bars; nil for anything else.
    ///   - recording: the screen it shows is being recorded (the line of status says so in words).
    init(symbol: String, name: String, detail: String?, indicator: StatusIndicator, dimmed: Bool = false, stats: StreamStats? = nil, recording: Bool = false) {
        super.init(frame: .zero)
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(textStyle: .body)
        icon.contentTintColor = dimmed ? .secondaryLabelColor : .controlAccentColor
        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .preferredFont(forTextStyle: .body).withWeight(detail == nil ? .regular : .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.textColor = dimmed ? .secondaryLabelColor : .labelColor
        textField = nameLabel; imageView = icon
        let text = NSStackView(views: [nameLabel]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 1
        if let detail {
            let d = NSTextField(labelWithString: detail)
            d.font = .preferredFont(forTextStyle: .subheadline); d.textColor = .secondaryLabelColor; d.lineBreakMode = .byTruncatingTail
            text.addArrangedSubview(d)
        }
        for v in text.arrangedSubviews { v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        var marks: NSView?
        // The marks keep to the trailing edge, in two rows like the text, so that the name keeps its room:
        // the state beside the name, and beside the line of status the red dot and the signal bars.
        var upper = [NSView](), lower = [NSView]()
        if indicator != .none {
            let dot = StatusDot(indicator, size: 9)
            dot.toolTip = indicator.label
            // The line under the name says the state in words; the mark would only repeat it to VoiceOver.
            dot.setAccessibilityElement(false)
            upper.append(dot)
        }
        if recording {
            let dot = RecordingDot(size: 7)
            dot.toolTip = "Recording"
            lower.append(dot)
        }
        if let stats { lower.append(QualityIcon.view(stats, pointSize: 10)) }
        if !upper.isEmpty || !lower.isEmpty {
            let top = NSStackView(views: upper); top.spacing = 5; top.alignment = .centerY
            let bottom = NSStackView(views: lower); bottom.spacing = 5; bottom.alignment = .centerY
            let column = NSStackView(views: [top, bottom].filter { !$0.arrangedSubviews.isEmpty })
            column.orientation = .vertical; column.alignment = .trailing; column.spacing = 3
            column.setContentHuggingPriority(.required, for: .horizontal)
            column.setContentCompressionResistancePriority(.required, for: .horizontal)
            marks = column
        }
        // The icon and text from the leading edge, the marks against the trailing one: the gap
        // between them is what gives way, then the text (which truncates).
        let s = NSStackView(); s.spacing = 8; s.alignment = .centerY
        s.setViews([icon, text], in: .leading)
        if let marks { s.setViews([marks], in: .trailing) }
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

import AppKit
import MatrixCrypto

/// The viewer's preferences, kept beside its other state (`settings.json` in the state directory)
/// so a test run with its own `--state-dir` starts from the defaults.
struct ViewerSettings: Codable, Equatable {
    /// Where a newly opened Mac goes.
    enum Layout: String, Codable, CaseIterable {
        /// One window: Home and every open Mac in its sidebar.
        case sidebar
        /// A window per Mac (Home keeps a window of its own).
        case windows
    }
    /// Where the switcher between open Macs sits in full screen, where the sidebar is hidden.
    enum TabBar: String, Codable, CaseIterable { case top, bottom, hidden }

    var layout: Layout = .sidebar
    var fullScreenTabs: TabBar = .top
    /// Reopen the Macs that were open when Matrix quit.
    var reopenAtLaunch = true
    /// Ask before quitting while Macs are open (⌘Q is easily pressed meaning the target's app).
    var confirmQuit = true
    /// Where screenshots are saved; nil for the Desktop.
    var screenshotFolder: String?
    /// While a target has the keyboard, the shortcuts macOS keeps for itself (⌘Tab, ⌘Space,
    /// Mission Control, screenshots) go to the target too (see `SystemShortcuts`).
    var systemShortcuts = true
    /// What a key means to a target whose keyboard layout differs from this Mac's.
    enum Keys: String, Codable {
        /// The character it types here.
        case characters
        /// The key in the same place, whatever that types there.
        case positions
    }
    var keys = Keys.characters

    init() {}
    init(from decoder: Decoder) throws {
        // Every field optional on disk: a file from an older version (or edited by hand) keeps working.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        layout = (try? c.decodeIfPresent(Layout.self, forKey: .layout)) ?? .sidebar
        fullScreenTabs = (try? c.decodeIfPresent(TabBar.self, forKey: .fullScreenTabs)) ?? .top
        reopenAtLaunch = (try? c.decodeIfPresent(Bool.self, forKey: .reopenAtLaunch)) ?? true
        confirmQuit = (try? c.decodeIfPresent(Bool.self, forKey: .confirmQuit)) ?? true
        screenshotFolder = try? c.decodeIfPresent(String.self, forKey: .screenshotFolder)
        systemShortcuts = (try? c.decodeIfPresent(Bool.self, forKey: .systemShortcuts)) ?? true
        keys = (try? c.decodeIfPresent(Keys.self, forKey: .keys)) ?? .characters
    }

    static let changed = Notification.Name("ViewerSettingsChanged")
    private static let url = stateDir.appendingPathComponent("settings.json")

    /// The settings in force. Setting it saves them and tells the windows.
    static var current: ViewerSettings = load() {
        didSet {
            guard current != oldValue else { return }
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? PrivateFile.prepare(directory: stateDir)
            if let data = try? enc.encode(current) { try? PrivateFile.write(data, to: url) }
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    private static func load() -> ViewerSettings {
        (try? JSONDecoder().decode(ViewerSettings.self, from: Data(contentsOf: url))) ?? ViewerSettings()
    }
}

/// Matrix > Settings… (⌘,).
final class SettingsWindow: NSObject {
    private(set) lazy var window: NSWindow = build()
    private var layoutButtons = [NSButton]()
    private let tabsPopup = NSPopUpButton()
    private let reopen = NSButton(checkboxWithTitle: "Reopen the Macs that were open when Matrix quit", target: nil, action: nil)
    private let confirmQuit = NSButton(checkboxWithTitle: "Ask before quitting while Macs are open", target: nil, action: nil)
    private let screenshotsPopup = NSPopUpButton()
    private let systemShortcuts = NSButton(checkboxWithTitle: "Send ⌘Tab, ⌘Space and other macOS shortcuts to the target", target: nil, action: nil)

    private var keysButtons = [NSButton]()
    private let thisKeyboard = NSTextField(labelWithString: "")
    private let tabs = NSTabViewController()

    /// - Parameter pane: 0 General, 1 Keyboard, 2 Updates; nil for the one last open.
    func show(pane: Int? = nil) {
        refresh()
        if let pane { tabs.selectedTabViewItemIndex = pane }
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func build() -> NSWindow {
        let sidebar = NSButton(radioButtonWithTitle: "In one window, listed in its sidebar", target: self, action: #selector(layoutChanged(_:)))
        let windows = NSButton(radioButtonWithTitle: "Each in a window of its own", target: self, action: #selector(layoutChanged(_:)))
        sidebar.tag = 0; windows.tag = 1
        layoutButtons = [sidebar, windows]

        tabsPopup.removeAllItems()
        tabsPopup.addItems(withTitles: ["Tabs along the top", "Tabs along the bottom", "No tabs"])
        tabsPopup.target = self; tabsPopup.action = #selector(tabsChanged)

        reopen.target = self; reopen.action = #selector(reopenChanged)
        confirmQuit.target = self; confirmQuit.action = #selector(confirmQuitChanged)
        systemShortcuts.target = self; systemShortcuts.action = #selector(systemShortcutsChanged)
        screenshotsPopup.target = self; screenshotsPopup.action = #selector(screenshotsChanged)
        screenshotsPopup.setAccessibilityLabel("Save screenshots to")

        let characters = NSButton(radioButtonWithTitle: "Type what this Mac’s keyboard types", target: self, action: #selector(keysChanged(_:)))
        let positions = NSButton(radioButtonWithTitle: "Press the key in the same place", target: self, action: #selector(keysChanged(_:)))
        characters.tag = 0; positions.tag = 1
        keysButtons = [characters, positions]

        tabs.tabStyle = .toolbar
        add("General", "gearshape", [
            [label("Open Macs:"), column([sidebar, windows, hint("Either way, ⌘` moves to the next open Mac.")])],
            [label("In full screen:"), column([tabsPopup, hint("The sidebar hides in full screen; these tabs switch between Home and the open Macs.")])],
            [label("At launch:"), reopen],
            [label("When quitting:"), confirmQuit],
            [label("Save screenshots to:"), screenshotsPopup],
        ])
        add("Keyboard", "keyboard", [
            [label("This Mac’s keyboard:"), thisKeyboard],
            [label("Where layouts differ:"), column([
                characters, hint("Letters, symbols and shortcuts come out as they are marked on your keyboard, whatever the target’s layout. Choose a target’s layout under Target > Keyboard Layout if Matrix cannot tell it."),
                positions, hint("For games, and anything else that goes by where a key is.")])],
            [label("Shortcuts:"), column([systemShortcuts, hint("While you control a target. Press and release ⌃⌥⌘ to have them back on this Mac.")])],
        ])
        add("Updates", "arrow.down.circle", [[label("Updates:"), MainActor.assumeIsolated { UpdateController.shared.settingsColumn() }]])

        let w = NSWindow(contentViewController: tabs)
        w.styleMask = [.titled, .closable]
        w.toolbarStyle = .preference
        w.isReleasedWhenClosed = false
        // The menu bar can change a setting while this is open (Control > Send System Shortcuts).
        for name in [ViewerSettings.changed, ThisKeyboard.changed] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                if self?.window.isVisible == true { self?.refresh() }
            }
        }
        return w
    }

    private func add(_ title: String, _ symbol: String, _ rows: [[NSView]]) {
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 18; grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
            content.widthAnchor.constraint(equalToConstant: 540),
        ])
        let pane = NSViewController(); pane.view = content; pane.title = title
        content.layoutSubtreeIfNeeded()
        pane.preferredContentSize = content.fittingSize
        let item = NSTabViewItem(viewController: pane)
        item.label = title; item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        tabs.addTabViewItem(item)
    }

    private func column(_ views: [NSView]) -> NSView {
        let s = NSStackView(views: views); s.orientation = .vertical; s.alignment = .leading; s.spacing = 6
        for v in views where (v as? NSTextField)?.maximumNumberOfLines == 0 {
            v.widthAnchor.constraint(lessThanOrEqualToConstant: 330).isActive = true
            (v as? NSTextField)?.preferredMaxLayoutWidth = 330
        }
        return s
    }

    private func label(_ text: String) -> NSTextField { NSTextField(labelWithString: text) }
    private func hint(_ text: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: NSFont.smallSystemFontSize); l.textColor = .secondaryLabelColor
        return l
    }

    private func refresh() {
        _ = window
        let s = ViewerSettings.current
        for b in layoutButtons { b.state = (b.tag == 0) == (s.layout == .sidebar) ? .on : .off }
        tabsPopup.selectItem(at: ViewerSettings.TabBar.allCases.firstIndex(of: s.fullScreenTabs) ?? 0)
        reopen.state = s.reopenAtLaunch ? .on : .off
        confirmQuit.state = s.confirmQuit ? .on : .off
        systemShortcuts.state = s.systemShortcuts ? .on : .off
        for b in keysButtons { b.state = (b.tag == 0) == (s.keys == .characters) ? .on : .off }
        thisKeyboard.stringValue = ThisKeyboard.layout?.name ?? "Not known"
        // The folder in use, the Desktop if that is another, and a way to choose.
        screenshotsPopup.removeAllItems()
        let folder = Screenshot.folder
        screenshotsPopup.addItem(withTitle: FileManager.default.displayName(atPath: folder.path))
        screenshotsPopup.lastItem?.image = folderIcon(folder)
        if s.screenshotFolder != nil { screenshotsPopup.addItem(withTitle: "Desktop"); screenshotsPopup.lastItem?.tag = 1 }
        screenshotsPopup.menu?.addItem(.separator())
        screenshotsPopup.addItem(withTitle: "Other…"); screenshotsPopup.lastItem?.tag = 2
        screenshotsPopup.selectItem(at: 0)
    }

    private func folderIcon(_ url: URL) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }

    @objc private func screenshotsChanged() {
        switch screenshotsPopup.selectedItem?.tag {
        case 1: ViewerSettings.current.screenshotFolder = nil; refresh()
        case 2:
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
            panel.directoryURL = Screenshot.folder
            panel.prompt = "Choose"; panel.message = "Choose where Matrix saves screenshots."
            panel.beginSheetModal(for: window) { [weak self] response in
                if response == .OK, let url = panel.url { ViewerSettings.current.screenshotFolder = url.path }
                self?.refresh()
            }
        default: break
        }
    }

    @objc private func layoutChanged(_ sender: NSButton) {
        ViewerSettings.current.layout = sender.tag == 0 ? .sidebar : .windows
        refresh()
    }
    @objc private func keysChanged(_ sender: NSButton) {
        ViewerSettings.current.keys = sender.tag == 0 ? .characters : .positions
        refresh()
    }
    @objc private func tabsChanged() {
        ViewerSettings.current.fullScreenTabs = ViewerSettings.TabBar.allCases[max(0, tabsPopup.indexOfSelectedItem)]
    }
    @objc private func reopenChanged() { ViewerSettings.current.reopenAtLaunch = reopen.state == .on }
    @objc private func systemShortcutsChanged() { ViewerSettings.current.systemShortcuts = systemShortcuts.state == .on }
    @objc private func confirmQuitChanged() { ViewerSettings.current.confirmQuit = confirmQuit.state == .on }
}

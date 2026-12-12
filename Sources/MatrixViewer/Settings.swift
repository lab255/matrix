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

    func show() {
        refresh()
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func build() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 560), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Settings"
        w.isReleasedWhenClosed = false

        let sidebar = NSButton(radioButtonWithTitle: "In one window, listed in its sidebar", target: self, action: #selector(layoutChanged(_:)))
        let windows = NSButton(radioButtonWithTitle: "Each in a window of its own", target: self, action: #selector(layoutChanged(_:)))
        sidebar.tag = 0; windows.tag = 1
        layoutButtons = [sidebar, windows]
        let layoutHint = hint("Either way, ⌘` moves to the next open Mac.")
        let layoutColumn = NSStackView(views: [sidebar, windows, layoutHint])
        layoutColumn.orientation = .vertical; layoutColumn.alignment = .leading; layoutColumn.spacing = 6

        tabsPopup.removeAllItems()
        tabsPopup.addItems(withTitles: ["Tabs along the top", "Tabs along the bottom", "No tabs"])
        tabsPopup.target = self; tabsPopup.action = #selector(tabsChanged)
        let tabsHint = hint("The sidebar hides in full screen; these tabs switch between Home and the open Macs.")
        let tabsColumn = NSStackView(views: [tabsPopup, tabsHint])
        tabsColumn.orientation = .vertical; tabsColumn.alignment = .leading; tabsColumn.spacing = 6

        reopen.target = self; reopen.action = #selector(reopenChanged)
        confirmQuit.target = self; confirmQuit.action = #selector(confirmQuitChanged)
        systemShortcuts.target = self; systemShortcuts.action = #selector(systemShortcutsChanged)
        let shortcutsHint = hint("While you control a target. Press and release ⌃⌥⌘ to have them back on this Mac.")
        let shortcutsColumn = NSStackView(views: [systemShortcuts, shortcutsHint])
        shortcutsColumn.orientation = .vertical; shortcutsColumn.alignment = .leading; shortcutsColumn.spacing = 6

        screenshotsPopup.target = self; screenshotsPopup.action = #selector(screenshotsChanged)
        screenshotsPopup.setAccessibilityLabel("Save screenshots to")

        let grid = NSGridView(views: [
            [label("Open Macs:"), layoutColumn],
            [label("In full screen:"), tabsColumn],
            [label("Keyboard:"), shortcutsColumn],
            [label("At launch:"), reopen],
            [label("When quitting:"), confirmQuit],
            [label("Save screenshots to:"), screenshotsPopup],
            [label("Updates:"), MainActor.assumeIsolated { UpdateController.shared.settingsColumn() }],
        ])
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
            grid.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -24),
            layoutHint.widthAnchor.constraint(lessThanOrEqualToConstant: 330),
            tabsHint.widthAnchor.constraint(lessThanOrEqualToConstant: 330),
            shortcutsHint.widthAnchor.constraint(lessThanOrEqualToConstant: 330),
        ])
        w.contentView = content
        // The menu bar can change a setting while this is open (Control > Send System Shortcuts).
        NotificationCenter.default.addObserver(forName: ViewerSettings.changed, object: nil, queue: .main) { [weak self] _ in
            if self?.window.isVisible == true { self?.refresh() }
        }
        return w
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
    @objc private func tabsChanged() {
        ViewerSettings.current.fullScreenTabs = ViewerSettings.TabBar.allCases[max(0, tabsPopup.indexOfSelectedItem)]
    }
    @objc private func reopenChanged() { ViewerSettings.current.reopenAtLaunch = reopen.state == .on }
    @objc private func systemShortcutsChanged() { ViewerSettings.current.systemShortcuts = systemShortcuts.state == .on }
    @objc private func confirmQuitChanged() { ViewerSettings.current.confirmQuit = confirmQuit.state == .on }
}

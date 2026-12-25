import SwiftUI
import MatrixProtocol
import MatrixRemote

/// A Mac being used: its screen, a bar over it, and the keys iOS's keyboard lacks.
struct SessionView: View {
    let open: OpenMac
    var onClose: () -> Void
    private var s: RemoteSession { open.session }

    @AppStorage("touchMode") private var mode = UIDevice.current.userInterfaceIdiom == .pad ? TouchMode.direct : .trackpad
    @State private var keyboard = false
    @State private var bar = true
    @State private var takingOver = false
    @State private var notice: String?

    private var size: CGSize {
        if let v = s.display?.video ?? s.target?.video { return CGSize(width: v.width, height: v.height) }
        return s.stream.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
    }

    var body: some View {
        VStack(spacing: 0) {
            if bar { SessionBar(s: s, screen: open.screen, mode: $mode, keyboard: $keyboard, bar: $bar, takeOver: { takingOver = true }, onClose: onClose) }
            ZStack {
                Screen(view: open.screen, size: size, mode: mode, keyboard: keyboard && s.haveControl) { takingOver = true }
                status
            }
            .overlay(alignment: .topTrailing) { if !bar { showBar } }
            .overlay(alignment: .bottom) { message }
            if keyboard && s.haveControl { KeyBar(s: s) }
        }
        .background(.black)
        .ignoresSafeArea(.container, edges: bar ? .horizontal : [.horizontal, .top])
        .statusBarHidden(!bar)
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .confirmationDialog("Another viewer is in control of \(s.name).", isPresented: $takingOver, titleVisibility: .visible) {
            Button("Take Over") { s.takeControl(force: true) }
            Button("Keep Watching", role: .cancel) {}
        }
        .onChange(of: s.noticeCount) { show(s.notice) }
        .onChange(of: s.haveControl) { _, have in
            if have { show(mode == .trackpad ? "You are in control. Drag to move the pointer, tap to click." : "You are in control. Tap to click.") } else { keyboard = false }
        }
        .onChange(of: s.phase) { _, now in if now == .connected { show(s.viewOnly ? "This device may only watch \(s.name)." : "Tap the screen to take control.") } }
    }

    private func show(_ text: String?) {
        guard let text else { return }
        withAnimation { notice = text }
        AccessibilityNotification.Announcement(text).post()
        Task { try? await Task.sleep(for: .seconds(3)); if notice == text { withAnimation { notice = nil } } }
    }

    @ViewBuilder private var message: some View {
        if let notice {
            Text(notice).font(.subheadline).multilineTextAlignment(.center).padding(.horizontal, 16).padding(.vertical, 10)
                .glassEffect().padding().allowsHitTesting(false).transition(.opacity)
        }
    }

    private var showBar: some View {
        Button { withAnimation { bar = true } } label: { Image(systemName: "chevron.down").padding(12) }
            .glassEffect(.regular.interactive(), in: .circle).padding(12).accessibilityLabel("Show Controls")
    }

    @ViewBuilder private var status: some View {
        switch s.phase {
        case .connecting: card { ProgressView(); Text("Connecting to \(s.name)…") } buttons: { Button("Cancel", action: onClose) }
        case .code: CodeEntry(name: s.name, submit: s.submit(code:), cancel: onClose)
        case .reconnecting: card { ProgressView(); Text("Reconnecting to \(s.name)…") } buttons: { Button("Close", action: onClose); Button("Try Now") { s.tryAgain() } }
        case .failed(let f):
            card {
                Image(systemName: f.security ? "exclamationmark.shield.fill" : "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(f.security ? .red : .orange)
                Text(f.title).font(.headline); Text(f.text).font(.subheadline).foregroundStyle(.secondary)
            } buttons: { Button("Close", action: onClose); Button("Try Again") { s.tryAgain() } }
        case .connected:
            if let why = s.noSignal {
                card { Image(systemName: "display.trianglebadge.exclamationmark").font(.largeTitle); Text(why) } buttons: {
                    if s.target?.wake == true && !s.viewOnly { Button("Wake") { s.wake() } }
                }
            } else if !s.hasPicture { card { ProgressView(); Text("Waiting for picture…") } buttons: {} }
        case .suspended, .ended: EmptyView()
        }
    }

    private func card(@ViewBuilder _ content: () -> some View, @ViewBuilder buttons: () -> some View) -> some View {
        VStack(spacing: 14) { content(); HStack { buttons() }.buttonStyle(.bordered) }
            .multilineTextAlignment(.center).padding(24).frame(maxWidth: 380).glassEffect(in: .rect(cornerRadius: 24)).padding()
    }
}

/// The six digits the Mac shows.
struct CodeEntry: View {
    let name: String
    let submit: (String) -> Void, cancel: () -> Void
    @State private var code = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield").font(.largeTitle).foregroundStyle(.tint)
            Text("Type the code shown on \(name)").font(.headline)
            TextField("000000", text: $code)
                .keyboardType(.numberPad).font(.system(size: 36, weight: .medium, design: .monospaced)).multilineTextAlignment(.center)
                .focused($focused).accessibilityLabel("Pairing code").accessibilityIdentifier("code")
                .onChange(of: code) { _, new in
                    let digits = String(new.compactMap { $0.wholeNumberValue }.prefix(6).map(String.init).joined())
                    if digits != new { code = digits; return }
                    if digits.count == 6 { focused = false; submit(digits) }
                }
            Text("Only type it here. Do not read it out or send it to anyone.").font(.footnote).foregroundStyle(.secondary)
            Button("Cancel", action: cancel).buttonStyle(.bordered)
        }
        .multilineTextAlignment(.center).padding(24).frame(maxWidth: 380).glassEffect(in: .rect(cornerRadius: 24)).padding()
        .onAppear { focused = true }
    }
}

struct SessionBar: View {
    let s: RemoteSession, screen: ScreenView
    @Binding var mode: TouchMode
    @Binding var keyboard: Bool
    @Binding var bar: Bool
    let takeOver: () -> Void, onClose: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button("Disconnect", systemImage: "xmark", action: onClose)
            Text(s.target.map { s.targets.count > 1 ? $0.name : s.name } ?? s.name).font(.headline).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            if s.phase == .connected {
                if s.viewOnly { Label("View Only", systemImage: "eye").labelStyle(.titleAndIcon).font(.subheadline).foregroundStyle(.secondary) }
                else if s.canControl {
                    Button(s.haveControl ? "Release Control" : "Take Control", systemImage: s.haveControl ? "hand.point.up.left.fill" : "hand.point.up.left") {
                        if s.haveControl { s.releaseControl() } else if s.otherInControl { takeOver() } else { s.takeControl() }
                    }.tint(s.haveControl ? .accentColor : .primary)
                    Button("Keyboard", systemImage: keyboard ? "keyboard.fill" : "keyboard") { keyboard.toggle() }.disabled(!s.haveControl)
                }
                menu
            }
            Button("Hide Controls", systemImage: "chevron.up") { withAnimation { bar = false } }
        }
        .labelStyle(.iconOnly).buttonStyle(BarButton()).tint(.primary)
        .padding(.horizontal, 8).frame(height: 48).background(.bar)
    }

    private var menu: some View {
        Menu("More", systemImage: "ellipsis.circle") {
            Picker("Touch", systemImage: "hand.draw", selection: $mode) {
                Text("Like a Trackpad").tag(TouchMode.trackpad); Text("Point Where I Touch").tag(TouchMode.direct)
            }.pickerStyle(.menu)
            if s.targets.count > 1 {
                Menu("Screen Of", systemImage: "desktopcomputer") { ForEach(s.targets, id: \.tid) { t in Button(t.name) { screen.resetZoom(); s.show(t) } } }
            }
            if s.displays.count > 1 {
                Menu("Display", systemImage: "display.2") {
                    ForEach(s.displays, id: \.id) { d in Button { screen.resetZoom(); s.show(display: d) } label: { if d.id == s.display?.id { Label(d.name, systemImage: "checkmark") } else { Text(d.name) } } }
                }
            }
            Picker("Picture", systemImage: "sparkles.tv", selection: .init(get: { s.quality }, set: { s.setQuality($0) })) {
                Text("Automatic").tag(PictureChoice.automatic); Text("Sharpest").tag(PictureChoice.sharpest); Text("Low Data").tag(PictureChoice.lowData)
            }.pickerStyle(.menu)
            Button("Whole Screen", systemImage: "arrow.down.right.and.arrow.up.left") { screen.resetZoom() }
            if s.target?.audio == true { Button(s.soundOn ? "Mute" : "Play Sound", systemImage: s.soundOn ? "speaker.slash" : "speaker.wave.2") { s.setSound(!s.soundOn) } }
            if s.haveControl {
                Section("Keys") {
                    Button("Type Clipboard", systemImage: "doc.on.clipboard") { if let t = UIPasteboard.general.string { s.type(t) } }
                    if s.typing { Button("Stop Typing", systemImage: "stop") { s.stopTyping() } }
                    Button("Switch App (⌘ Tab)") { s.press(usage: SpecialKey.tab.rawValue, holding: [.command]) }
                    Button("Spotlight (⌘ Space)") { s.press(usage: SpecialKey.space.rawValue, holding: [.command]) }
                    Button("Mission Control (⌃ ↑)") { s.press(usage: SpecialKey.up.rawValue, holding: [.control]) }
                }
            }
        }
    }
}

private struct BarButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.title3).foregroundStyle(.tint).frame(width: 44, height: 44).contentShape(.rect).opacity(!enabled ? 0.35 : configuration.isPressed ? 0.5 : 1)
    }
}

/// Modifiers and the keys a phone's keyboard does not have.
struct KeyBar: View {
    let s: RemoteSession
    private static let keys: [(String, String, SpecialKey)] = [("esc", "Escape", .escape), ("tab", "Tab", .tab), ("←", "Left", .left), ("↓", "Down", .down), ("↑", "Up", .up), ("→", "Right", .right),
        ("⌦", "Forward Delete", .forwardDelete), ("home", "Home", .home), ("end", "End", .end), ("pg up", "Page Up", .pageUp), ("pg dn", "Page Down", .pageDown)]
    private static let functions: [SpecialKey] = [.f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                modifier("⌘", "Command", .command); modifier("⌥", "Option", .option); modifier("⌃", "Control", .control); modifier("⇧", "Shift", .shift)
                ForEach(Self.keys, id: \.0) { k in key(k.0, k.1) { s.press(k.2) } }
                ForEach(Array(Self.functions.enumerated()), id: \.0) { i, k in key("F\(i + 1)", "F\(i + 1)") { s.press(k) } }
            }.padding(.horizontal, 8)
        }.frame(height: 50).background(.bar)
    }
    private func key(_ title: String, _ name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(minWidth: 40, minHeight: 38).padding(.horizontal, 4).background(.quaternary, in: .rect(cornerRadius: 8)) }
            .buttonStyle(.plain).accessibilityLabel(name)
    }
    private func modifier(_ symbol: String, _ name: String, _ m: ModifierKey) -> some View {
        let state = s.modifiers[m]
        return Button { s.tap(modifier: m) } label: {
            Text(symbol).font(.title3).underline(state == .locked).frame(minWidth: 40, minHeight: 38).padding(.horizontal, 4)
                .background(state == .off ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.tint), in: .rect(cornerRadius: 8))
        }.buttonStyle(.plain).accessibilityLabel(name).accessibilityValue(state == .off ? "Off" : state == .once ? "For the next key" : "Held").accessibilityIdentifier("mod-\(name)")
    }
}

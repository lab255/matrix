import AppKit

/// What one HUD pill says: an optional spinner or symbol, a line of text, an optional second
/// line, and optional buttons.
struct HUDMessage {
    struct Button {
        var title: String
        var action: () -> Void
    }
    var symbol: String?
    /// The symbol's colour; nil for the text's colour.
    var tint: NSColor?
    var spinner = false
    var text: String
    var detail: String?
    var buttons = [Button]()
    /// Read out by VoiceOver when the pill appears; nil for `text`. An empty string says nothing.
    var announcement: String?

    /// Two messages with the same identity are the same pill: only its second line is updated
    /// (a countdown, say), without animating it out and in again.
    fileprivate var identity: String { "\(symbol ?? "")|\(spinner)|\(text)|\(buttons.map(\.title).joined(separator: "|"))" }
}

enum HUD {
    /// The standard durations for something small appearing and leaving.
    static let appear: TimeInterval = 0.25, leave: TimeInterval = 0.2
    /// How long a passing message stays up.
    static let flash: TimeInterval = 2.5

    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var reduceTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    static var increaseContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }

    /// Have VoiceOver say something that changed without the person asking for it.
    static func announce(_ text: String, in view: NSView?) {
        guard !text.isEmpty, let element = view?.window ?? NSApp.mainWindow else { return }
        NSAccessibility.post(element: element, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
}

/// A rounded pill of glass with a message in it. Always dark, like the system's own HUDs: it sits
/// over a picture that can be anything, and light text on dark glass reads over all of it, in
/// light mode and dark.
final class HUDPill: NSView {
    private(set) var message: HUDMessage
    private let detailLabel = NSTextField(labelWithString: "")
    private let backdrop: NSView
    private var actions = [() -> Void]()

    init(_ message: HUDMessage) {
        self.message = message
        let content = NSView()
        if HUD.reduceTransparency {
            // No glass: a solid panel, which is what the system's own materials turn into.
            let solid = NSView(); solid.wantsLayer = true
            solid.layer?.backgroundColor = NSColor(white: 0.13, alpha: 1).cgColor
            solid.addSubview(content)
            backdrop = solid
        } else {
            let glass = NSGlassEffectView()
            glass.contentView = content
            // Smoked glass: left clear it takes on the brightness of the picture behind it, and
            // light text over a bright picture cannot be read.
            glass.tintColor = NSColor(white: 0.08, alpha: 0.82)
            backdrop = glass
        }
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        translatesAutoresizingMaskIntoConstraints = false
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdrop)

        let row = NSStackView(); row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 10
        if message.spinner {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning; spinner.controlSize = .small; spinner.isIndeterminate = true
            spinner.startAnimation(nil)
            spinner.setAccessibilityElement(false)          // the text beside it says what is going on
            row.addArrangedSubview(spinner)
        } else if let symbol = message.symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let icon = NSImageView(image: image)
            icon.symbolConfiguration = .init(textStyle: .title3, scale: .medium)
            icon.contentTintColor = message.tint ?? .labelColor
            icon.setContentHuggingPriority(.required, for: .horizontal)
            row.addArrangedSubview(icon)
        }
        let label = NSTextField(labelWithString: message.text)
        label.font = .preferredFont(forTextStyle: .body).withWeight(.medium)
        label.textColor = .labelColor
        detailLabel.font = .preferredFont(forTextStyle: .callout)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.stringValue = message.detail ?? ""; detailLabel.isHidden = message.detail == nil
        let text = NSStackView(views: [label, detailLabel]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 2
        for l in [label, detailLabel] {
            // One line while it fits in a comfortable measure, and wrapped beyond that.
            l.lineBreakMode = .byWordWrapping; l.maximumNumberOfLines = 0
            l.preferredMaxLayoutWidth = 380
            l.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        }
        row.addArrangedSubview(text)
        if !message.buttons.isEmpty { row.setCustomSpacing(16, after: text) }
        for b in message.buttons {
            let button = NSButton(title: b.title, target: self, action: #selector(pressed(_:)))
            button.bezelStyle = .rounded; button.controlSize = .regular
            button.tag = actions.count; actions.append(b.action)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(button)
        }
        row.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(row)
        let side: CGFloat = message.buttons.isEmpty ? 18 : 14
        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: topAnchor), backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor), backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: content.topAnchor, constant: 10), row.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18), row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -side),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel([message.text, message.detail].compactMap { $0 }.joined(separator: ". "))
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The same pill with a new second line.
    func update(_ new: HUDMessage) {
        message = new
        if detailLabel.stringValue != (new.detail ?? "") { detailLabel.stringValue = new.detail ?? "" }
        detailLabel.isHidden = new.detail == nil
        actions = new.buttons.map(\.action)
        setAccessibilityLabel([new.text, new.detail].compactMap { $0 }.joined(separator: ". "))
    }

    override func layout() {
        super.layout()
        // A capsule for one line, and a rounded rectangle once it grows taller.
        let radius = min(bounds.height / 2, 20)
        if let glass = backdrop as? NSGlassEffectView {
            glass.cornerRadius = radius
        } else {
            backdrop.layer?.cornerRadius = radius; backdrop.layer?.cornerCurve = .continuous
        }
        if HUD.increaseContrast || HUD.reduceTransparency {
            wantsLayer = true
            layer?.cornerRadius = radius; layer?.cornerCurve = .continuous
            layer?.borderWidth = 1; layer?.borderColor = NSColor(white: 1, alpha: HUD.increaseContrast ? 0.9 : 0.25).cgColor
        }
    }

    @objc private func pressed(_ sender: NSButton) { if actions.indices.contains(sender.tag) { actions[sender.tag]() } }
}

/// A small mark that stays at the top of the picture for as long as it is true: the screen is
/// being recorded. Dark glass like the pills, and small enough to hide next to nothing.
final class HUDBadge: NSView {
    init(text: String, dot: NSColor) {
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        translatesAutoresizingMaskIntoConstraints = false
        let mark = RecordingDot(color: dot, size: 8)
        let label = NSTextField(labelWithString: text)
        label.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        label.textColor = .labelColor
        let row = NSStackView(views: [mark, label]); row.spacing = 6; row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        let backdrop: NSView
        if HUD.reduceTransparency {
            backdrop = NSView(); backdrop.wantsLayer = true
            backdrop.layer?.backgroundColor = NSColor(white: 0.13, alpha: 1).cgColor
            backdrop.layer?.cornerRadius = 12; backdrop.layer?.cornerCurve = .continuous
            backdrop.addSubview(row)
        } else {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 12
            glass.tintColor = NSColor(white: 0.08, alpha: 0.82)
            glass.contentView = row
            backdrop = glass
        }
        if HUD.increaseContrast || HUD.reduceTransparency {
            wantsLayer = true
            layer?.cornerRadius = 12; layer?.cornerCurve = .continuous
            layer?.borderWidth = 1; layer?.borderColor = NSColor(white: 1, alpha: HUD.increaseContrast ? 0.9 : 0.25).cgColor
        }
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdrop)
        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: topAnchor), backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor), backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            row.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(equalToConstant: 24),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(text)
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// The red disc that means "recording", wherever it is shown.
final class RecordingDot: NSView {
    private let color: NSColor
    init(color: NSColor = .systemRed, size: CGFloat) {
        self.color = color
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size).isActive = true
        heightAnchor.constraint(equalToConstant: size).isActive = true
        setAccessibilityElement(false)          // the word beside it says it
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

/// The messages over a picture (or over Home): one in the middle for what the picture itself is
/// doing (waiting, no signal, reconnecting), and one along the bottom for what just changed
/// (control gained, clipboard copied) or is going on (pointer captured, typing).
///
/// Clicks pass through to the view underneath, except on a pill's buttons.
final class HUDOverlay: NSView {
    private let dim = NSView()
    private var blur: NSVisualEffectView?
    private var centre: HUDPill?
    private var bottom: HUDPill?
    private var sticky: HUDMessage?
    private var passing: HUDMessage?
    private var passingTimer: Timer?
    private var badge: HUDBadge?
    private var badgeText: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        dim.wantsLayer = true
        dim.layer?.backgroundColor = NSColor(white: 0, alpha: 0.45).cgColor
        dim.alphaValue = 0; dim.isHidden = true
        dim.autoresizingMask = [.width, .height]
        addSubview(dim)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit is NSButton ? hit : nil
    }

    // MARK: the middle

    /// The message in the middle, until it is replaced or cleared with nil.
    /// - Parameter dimmed: the picture underneath is stale (the connection dropped): blur and darken it.
    func setStatus(_ message: HUDMessage?, dimmed: Bool = false) {
        setDimmed(dimmed && message != nil)
        if let message, let centre, centre.message.identity == message.identity { centre.update(message); return }
        if let old = centre { dismiss(old) }
        centre = nil
        guard let message else { return }
        let pill = HUDPill(message)
        addSubview(pill)
        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: centerXAnchor), pill.centerYAnchor.constraint(equalTo: centerYAnchor),
            pill.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
        ])
        centre = pill
        present(pill, rising: false)
        HUD.announce(message.announcement ?? message.text, in: self)
    }

    private func setDimmed(_ on: Bool) {
        guard on != !dim.isHidden else { return }
        if on {
            if !HUD.reduceTransparency, blur == nil {
                let b = NSVisualEffectView(frame: dim.bounds)
                b.material = .fullScreenUI; b.blendingMode = .withinWindow; b.state = .active
                b.appearance = NSAppearance(named: .darkAqua)
                b.autoresizingMask = [.width, .height]
                b.alphaValue = 0.9
                dim.addSubview(b); blur = b
            }
            dim.frame = bounds
            dim.isHidden = false
            NSAnimationContext.runAnimationGroup { $0.duration = HUD.appear; dim.animator().alphaValue = 1 }
        } else {
            NSAnimationContext.runAnimationGroup({ $0.duration = HUD.leave; dim.animator().alphaValue = 0 }) { [weak self] in
                guard let self, self.dim.alphaValue == 0 else { return }
                self.dim.isHidden = true
            }
        }
    }

    // MARK: the top

    /// A mark at the top of the picture for as long as it is true (being recorded); nil takes it away.
    func setBadge(_ text: String?) {
        guard text != badgeText else { return }
        badgeText = text
        if let old = badge { dismiss(old) }
        badge = nil
        guard let text else { return }
        let b = HUDBadge(text: text, dot: .systemRed)
        addSubview(b)
        NSLayoutConstraint.activate([b.centerXAnchor.constraint(equalTo: centerXAnchor), b.topAnchor.constraint(equalTo: topAnchor, constant: 10)])
        badge = b
        b.alphaValue = 0
        NSAnimationContext.runAnimationGroup { $0.duration = HUD.appear; b.animator().alphaValue = 1 }
    }

    // MARK: the bottom

    /// A message that stays along the bottom for as long as it is true (pointer captured, typing).
    func setSticky(_ message: HUDMessage?) {
        sticky = message
        showBottom()
    }

    /// A message that passes: up for a few seconds, then whatever is sticky returns.
    func flash(_ message: HUDMessage, for seconds: TimeInterval = HUD.flash) {
        passing = message
        passingTimer?.invalidate()
        passingTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.passing = nil; self?.showBottom()
        }
        showBottom()
    }

    /// Take a passing message down now (its button was pressed).
    func endFlash() {
        passingTimer?.invalidate(); passingTimer = nil
        passing = nil
        showBottom()
    }

    private func showBottom() {
        let message = passing ?? sticky
        if let message, let bottom, bottom.message.identity == message.identity { bottom.update(message); return }
        if let old = bottom { dismiss(old) }
        bottom = nil
        guard let message else { return }
        let pill = HUDPill(message)
        addSubview(pill)
        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: centerXAnchor),
            pill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -24),
            pill.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
        ])
        bottom = pill
        present(pill, rising: true)
        HUD.announce(message.announcement ?? message.text, in: self)
    }

    // MARK: in and out

    /// Fade in; along the bottom also rise a little, unless motion is to be reduced.
    private func present(_ pill: HUDPill, rising: Bool) {
        pill.alphaValue = 0
        let move = rising && !HUD.reduceMotion
        if move {
            pill.wantsLayer = true
            layoutSubtreeIfNeeded()
            pill.layer?.setAffineTransform(CGAffineTransform(translationX: 0, y: -8))
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = HUD.appear
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = true
            pill.animator().alphaValue = 1
            if move { pill.layer?.setAffineTransform(.identity) }
        }
    }

    private func dismiss(_ pill: NSView) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = HUD.leave
            pill.animator().alphaValue = 0
        }) { pill.removeFromSuperview() }
    }
}

extension NSFont {
    /// The same font at another weight: text styles come in one weight each.
    func withWeight(_ weight: NSFont.Weight) -> NSFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: weight]])
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
    }
}

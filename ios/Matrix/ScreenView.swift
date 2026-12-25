import SwiftUI
import UIKit
import AVFoundation
import MatrixProtocol
import MatrixRemote

/// A display layer as a place for a session's pictures. The renderer may be used from any one
/// queue, here the connection's.
final class LayerSink: PictureSink, @unchecked Sendable {
    private let renderer: AVSampleBufferVideoRenderer
    init(_ layer: AVSampleBufferDisplayLayer) { renderer = layer.sampleBufferRenderer }
    func show(_ sample: CMSampleBuffer) { renderer.enqueue(sample) }
    func flush(blank: Bool) { if blank { renderer.flush(removingDisplayedImage: true, completionHandler: nil) } else { renderer.flush() } }
    var failed: Bool { renderer.status == .failed }
}

/// The remote screen: shows the picture, and turns fingers, Pencil, trackpad, mouse and keyboards into input for it.
///
/// - One finger moves the pointer (as on a trackpad, or straight to where it touches), a tap clicks.
/// - Touch and hold, then move: drag. Two-finger tap: right click. Two fingers: scroll.
/// - Pinch: zoom, on this device only. Three fingers: move the zoomed picture.
final class ScreenView: UIView, UIKeyInput, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    weak var session: RemoteSession?
    var mode = TouchMode.trackpad
    /// Someone else has control: ask before taking it.
    var onTakeOver: (() -> Void)?
    let sink: LayerSink
    private let video = AVSampleBufferDisplayLayer()
    private(set) var viewport = Viewport()
    private var lastTap: (at: Date, place: CGPoint)?
    private var lastPoint = CGPoint.zero
    private let feedback = UIImpactFeedbackGenerator(style: .medium)

    init() {
        sink = LayerSink(video)
        super.init(frame: .zero)
        backgroundColor = .black; clipsToBounds = true; isMultipleTouchEnabled = true
        video.videoGravity = .resize
        layer.addSublayer(video)
        isAccessibilityElement = true; accessibilityTraits = .allowsDirectInteraction; accessibilityIdentifier = "screen"

        let fingers = [UITouch.TouchType.direct, .pencil].map { NSNumber(value: $0.rawValue) }
        func add(_ g: UIGestureRecognizer) { g.allowedTouchTypes = fingers; g.delegate = self; addGestureRecognizer(g) }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped)); add(tap)
        let two = UITapGestureRecognizer(target: self, action: #selector(tappedWithTwo)); two.numberOfTouchesRequired = 2; add(two)
        let one = UIPanGestureRecognizer(target: self, action: #selector(moved)); one.maximumNumberOfTouches = 1; add(one)
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled)); scroll.minimumNumberOfTouches = 2; scroll.maximumNumberOfTouches = 2; add(scroll)
        let three = UIPanGestureRecognizer(target: self, action: #selector(panned)); three.minimumNumberOfTouches = 3; add(three)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(dragged)); hold.minimumPressDuration = 0.35; add(hold)
        add(UIPinchGestureRecognizer(target: self, action: #selector(pinched)))
        // A wheel or a trackpad's two fingers: no touches, only scrolling.
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(scrolled)); wheel.allowedScrollTypesMask = .all; wheel.allowedTouchTypes = []; addGestureRecognizer(wheel)
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered)))
        addInteraction(UIPointerInteraction(delegate: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: picture

    func setPicture(size: CGSize) {
        guard size != viewport.content else { return }
        viewport.content = size; place()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        viewport.view = bounds.size
        // With the keyboard up there is less room: keep what is being worked on in it.
        if viewport.zoom > 1, let p = session?.pointer.position { viewport.reveal(p) }
        place()
    }
    private func place() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        video.frame = viewport.picture
        CATransaction.commit()
    }
    func resetZoom() { viewport.reset(); place() }

    // MARK: fingers

    /// Whether input may go to the Mac now. If not, this touch asks for control, and does nothing else.
    private func ready() -> Bool {
        guard let s = session else { return false }
        if s.haveControl { return true }
        guard s.canControl else { return false }
        if s.otherInControl { onTakeOver?() } else { s.takeControl() }
        return false
    }

    /// Where a point is on the remote screen; `clamped` for a drag that leaves it.
    private func position(_ p: CGPoint, clamped: Bool = false) -> CGPoint? {
        if let at = viewport.position(at: p) { return at }
        let r = viewport.picture
        guard clamped, r.width > 0, r.height > 0 else { return nil }
        return CGPoint(x: min(max((p.x - r.minX) / r.width, 0), 1), y: min(max((p.y - r.minY) / r.height, 0), 1))
    }

    private func track(_ d: CGSize) {
        guard let s = session else { return }
        s.movePointer(by: d, picture: viewport.picture.size)
        if viewport.zoom > 1 { viewport.reveal(s.pointer.position); place() }
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard ready(), let s = session else { return }
        if mode == .direct {
            var p = g.location(in: self)
            // The second tap of a double click lands where the first did: fingers are not that exact.
            if let l = lastTap, Date().timeIntervalSince(l.at) < 0.4, hypot(l.place.x - p.x, l.place.y - p.y) < 30 { p = l.place }
            lastTap = (Date(), p)
            guard let at = position(p) else { return }
            s.movePointer(to: at)
        }
        s.click()
    }
    @objc private func tappedWithTwo(_ g: UITapGestureRecognizer) {
        guard ready(), let s = session else { return }
        if mode == .direct { guard let at = position(g.location(in: self)) else { return }; s.movePointer(to: at) }
        s.click(RemotePointer.right)
    }
    @objc private func moved(_ g: UIPanGestureRecognizer) {
        if g.state == .began, mode == .trackpad || viewport.zoom == 1 { guard ready() else { g.state = .cancelled; return } }
        guard g.state == .began || g.state == .changed else { return }
        let t = g.translation(in: self); g.setTranslation(.zero, in: self)
        if mode == .trackpad { track(CGSize(width: t.x, height: t.y)) }
        else if viewport.zoom > 1 { viewport.pan(by: CGSize(width: t.x, height: t.y)); place() }
        else if let at = position(g.location(in: self), clamped: true) { session?.movePointer(to: at) }
    }
    @objc private func dragged(_ g: UILongPressGestureRecognizer) {
        guard let s = session else { return }
        let p = g.location(in: self)
        switch g.state {
        case .began:
            guard ready() else { g.state = .cancelled; return }
            if mode == .direct { guard let at = position(p) else { g.state = .cancelled; return }; s.movePointer(to: at) }
            lastPoint = p; feedback.impactOccurred()
            s.hold(buttons: RemotePointer.left)
        case .changed:
            if mode == .direct { if let at = position(p, clamped: true) { s.movePointer(to: at) } }
            else { track(CGSize(width: p.x - lastPoint.x, height: p.y - lastPoint.y)) }
            lastPoint = p
        default: s.hold(buttons: 0)
        }
    }
    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        guard session?.haveControl == true else { return }
        let t = g.translation(in: self); g.setTranslation(.zero, in: self)
        if mode == .direct, g.state == .began, g.numberOfTouches > 0, let at = position(g.location(in: self)) { session?.movePointer(to: at) }
        session?.scroll(by: CGSize(width: t.x, height: t.y))
    }
    @objc private func panned(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self); g.setTranslation(.zero, in: self)
        viewport.pan(by: CGSize(width: t.x, height: t.y)); place()
    }
    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        viewport.zoom(by: g.scale, around: g.location(in: self)); g.scale = 1; place()
    }

    // MARK: trackpad and mouse

    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        guard g.state == .began || g.state == .changed, let at = position(g.location(in: self)) else { return }
        session?.movePointer(to: at)
    }
    /// The Mac draws its own pointer in the picture.
    func pointerInteraction(_ i: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { session?.haveControl == true ? .hidden() : nil }

    private func mouse(_ touches: Set<UITouch>, _ event: UIEvent?, down: Bool) -> Bool {
        guard let t = touches.first(where: { $0.type == .indirectPointer }) else { return false }
        guard let s = session, s.haveControl else { return true }
        if let at = position(t.location(in: self), clamped: true) { s.movePointer(to: at) }
        let mask = event?.buttonMask ?? .primary
        s.hold(buttons: !down ? 0 : (mask.contains(.primary) ? RemotePointer.left : 0) | (mask.contains(.secondary) ? RemotePointer.right : 0) | (mask.contains(.button(3)) ? RemotePointer.middle : 0))
        return true
    }
    override func touchesBegan(_ t: Set<UITouch>, with e: UIEvent?) {
        becomeFirstResponder()
        if t.contains(where: { $0.type == .indirectPointer }), !ready() { return }
        if !mouse(t, e, down: true) { super.touchesBegan(t, with: e) }
    }
    override func touchesMoved(_ t: Set<UITouch>, with e: UIEvent?) { if !mouse(t, e, down: true) { super.touchesMoved(t, with: e) } }
    override func touchesEnded(_ t: Set<UITouch>, with e: UIEvent?) { if !mouse(t, e, down: false) { super.touchesEnded(t, with: e) } }
    override func touchesCancelled(_ t: Set<UITouch>, with e: UIEvent?) { if !mouse(t, e, down: false) { super.touchesCancelled(t, with: e) } }

    // MARK: keyboards

    /// The on-screen keyboard. The view has the keyboard either way, for one that is attached.
    var showsKeyboard = false { didSet { if showsKeyboard != oldValue { reloadInputViews() }; if showsKeyboard { becomeFirstResponder() } } }
    private let noKeyboard = UIView(frame: .zero)
    override var inputView: UIView? { showsKeyboard ? nil : noKeyboard }
    override var canBecomeFirstResponder: Bool { true }
    override func didMoveToWindow() { super.didMoveToWindow(); if window != nil { DispatchQueue.main.async { self.becomeFirstResponder() } } }
    override func resignFirstResponder() -> Bool { session?.releaseKeys(); return super.resignFirstResponder() }

    var hasText: Bool { true }
    func insertText(_ text: String) { session?.type(text) }
    func deleteBackward() { session?.press(.delete) }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
    var smartDashesType: UITextSmartDashesType { get { .no } set {} }
    var smartInsertDeleteType: UITextSmartInsertDeleteType { get { .no } set {} }
    var inlinePredictionType: UITextInlinePredictionType { get { .no } set {} }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard session?.haveControl == true else { super.pressesBegan(presses, with: event); return }
        for k in presses.compactMap(\.key) { session?.keyDown(UInt16(k.keyCode.rawValue), text: k.characters, base: k.charactersIgnoringModifiers) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for k in presses.compactMap(\.key) { session?.keyUp(UInt16(k.keyCode.rawValue)) }
        if session?.haveControl != true { super.pressesEnded(presses, with: event) }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for k in presses.compactMap(\.key) { session?.keyUp(UInt16(k.keyCode.rawValue)) }
        super.pressesCancelled(presses, with: event)
    }
}

struct Screen: UIViewRepresentable {
    let view: ScreenView
    var size: CGSize, mode: TouchMode, keyboard: Bool
    var onTakeOver: () -> Void
    func makeUIView(context: Context) -> ScreenView { view }
    func updateUIView(_ v: ScreenView, context: Context) {
        v.setPicture(size: size); v.mode = mode; v.onTakeOver = onTakeOver; v.showsKeyboard = keyboard
    }
}

import CoreGraphics
import Foundation
import MatrixProtocol

/// The resolutions a display offers, and a way to change to one for a while.
public protocol DisplayModeSwitching: AnyObject {
    /// Largest first.
    func modes() -> [DisplayMode]
    func current() -> DisplayMode?
    /// Set the display to one of `modes()`; nil puts back what it had before the first change.
    /// Blocks until macOS has done it, which can take a second or two.
    func set(_ mode: DisplayMode?) throws
}

/// This Mac's own display. Changes are made for as long as this process runs: whatever happens to
/// it, macOS then puts the display back to what the person at this Mac had chosen.
public final class MacDisplayModes: DisplayModeSwitching {
    private let display: () -> CGDirectDisplayID?
    private var original: (display: CGDirectDisplayID, mode: CGDisplayMode)?
    private let lock = NSLock()

    /// - Parameter display: which display, asked each time: identifiers change as displays come and go.
    public init(display: @escaping () -> CGDirectDisplayID?) { self.display = display }

    public func modes() -> [DisplayMode] { display().map { Self.offered(Self.all($0)).map(\.shown) } ?? [] }

    public func current() -> DisplayMode? { display().flatMap(CGDisplayCopyDisplayMode).map(Self.describe) }

    public func set(_ mode: DisplayMode?) throws {
        lock.lock(); defer { lock.unlock() }
        guard let id = display(), let now = CGDisplayCopyDisplayMode(id) else { throw MediaError.source("no such display") }
        guard let mode else {
            guard let before = original else { return }
            if before.display == id { try Self.apply(before.mode, to: id) }
            original = nil
            return
        }
        guard let wanted = Self.offered(Self.all(id)).first(where: { $0.shown == mode })?.mode else {
            throw MediaError.source("the display has no resolution \(mode.width)×\(mode.height)")
        }
        if original?.display != id { original = (id, now) }
        try Self.apply(wanted, to: id)
    }

    private static func apply(_ mode: CGDisplayMode, to id: CGDirectDisplayID) throws {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { throw MediaError.source("macOS did not allow changing the display") }
        guard CGConfigureDisplayWithDisplayMode(config, id, mode, nil) == .success else {
            CGCancelDisplayConfiguration(config); throw MediaError.source("macOS refused that resolution")
        }
        guard CGCompleteDisplayConfiguration(config, .forAppOnly) == .success else { throw MediaError.source("macOS could not change the resolution") }
    }

    private static func all(_ id: CGDirectDisplayID) -> [CGDisplayMode] {
        // Without this option the sharp (HiDPI) versions of the smaller sizes are left out.
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        return (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []).filter { $0.isUsableForDesktopGUI() }
    }

    private static func describe(_ m: CGDisplayMode) -> DisplayMode {
        DisplayMode(width: m.width, height: m.height, hidpi: m.pixelWidth > m.width ? true : nil)
    }

    /// One mode for each size worth offering: the sharpest, then the fastest.
    static func offered(_ all: [CGDisplayMode]) -> [(shown: DisplayMode, mode: CGDisplayMode)] {
        var best = [String: CGDisplayMode]()
        for m in all where m.width >= 1024 && m.height >= 600 {
            let key = "\(m.width)x\(m.height)"
            if let b = best[key], (b.pixelWidth, b.refreshRate) >= (m.pixelWidth, m.refreshRate) { continue }
            best[key] = m
        }
        return best.values.map { (describe($0), $0) }.sorted { ($0.0.width, $0.0.height) > ($1.0.width, $1.0.height) }
    }
}

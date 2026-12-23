import Foundation
import CoreGraphics
import IOKit.pwr_mgt

/// Wakes this Mac's displays the way a person at it would, and the way Apple Remote Desktop does
/// when it connects: by declaring user activity to power management (`caffeinate -u` does the
/// same). That turns a sleeping display on, holds off display sleep and the screen saver for a
/// while, and counts as activity for the screen saver's idle timer.
///
/// Input posted with `CGEventPost` is not enough. Measured on macOS 27 (Apple silicon), a display
/// put to sleep stays dark however many events are posted, while one declaration of user activity
/// turns it on within the second. And while it is dark, ScreenCaptureKit delivers only idle frames,
/// exactly as for a still screen: nothing that is watching the capture can tell the difference.
///
/// A screen saver that is already showing is the opposite case. Declaring user activity leaves it
/// up (measured: still showing 3 s later, every time), and so do posted pointer moves; a posted key
/// press takes it down within 200 ms. So `wake` also presses Shift, but only while a screen saver
/// is showing, where the key goes to the screen saver and nowhere else. Quitting ScreenSaverEngine
/// is no substitute: on macOS 27 the saver is drawn by WallpaperAgent, and it stays on screen.
public final class DisplayWake: @unchecked Sendable {
    public static let shared = DisplayWake()
    private let lock = NSLock()
    // One assertion, declared again each time: power management extends it rather than piling up new ones.
    private var assertion: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)

    /// Declare user activity now. Returns whether power management accepted it. Cheap (one message
    /// to powerd), and safe from any thread. The assertion lapses by itself after a few seconds.
    @discardableResult
    public func declareUserActivity(_ reason: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return IOPMAssertionDeclareUserActivity(reason as CFString, kIOPMUserActiveLocal, &assertion) == kIOReturnSuccess
    }

    /// Wake the displays and take down a screen saver that is showing. Returns whether power
    /// management accepted the wake.
    @discardableResult
    public func wake(_ reason: String) -> Bool {
        let accepted = declareUserActivity(reason)
        dismissScreenSaver()
        return accepted
    }

    /// Whether any display is asleep. With none online there is nothing lit either.
    public static func anyDisplayAsleep() -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &n) == .success, n > 0 else { return true }
        return ids.prefix(Int(n)).contains { CGDisplayIsAsleep($0) != 0 }
    }

    /// Whether a screen saver is on screen now.
    public static func screenSaverShowing() -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return screenSaverShowing(in: windows)
    }

    /// Whether a window list (from `CGWindowListCopyWindowInfo`) shows a screen saver: while one is
    /// up, loginwindow has windows on screen at or above the screen saver level (measured: 2001 and
    /// 2004); otherwise it has none there. Owner names need no screen-recording permission.
    public static func screenSaverShowing(in windows: [[String: Any]]) -> Bool {
        windows.contains { w in
            (w[kCGWindowOwnerName as String] as? String) == "loginwindow"
                && (w[kCGWindowLayer as String] as? Int ?? 0) >= Int(CGWindowLevelForKey(.screenSaverWindow))
        }
    }

    /// Press and release Shift if a screen saver is showing; it goes away on a key press. Returns
    /// whether it pressed. Needs the same permission as posting input (Accessibility).
    @discardableResult
    public func dismissScreenSaver() -> Bool {
        guard Self.screenSaverShowing() else { return false }
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            CGEvent(keyboardEventSource: source, virtualKey: 0x3C, keyDown: down)?.post(tap: .cghidEventTap) // right Shift
        }
        return true
    }
}

import Foundation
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
}

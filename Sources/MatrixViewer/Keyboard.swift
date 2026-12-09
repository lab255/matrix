import AppKit

/// The shortcuts macOS keeps for itself: ⌘Tab, ⌘Space, Mission Control and the Spaces keys, the
/// screenshot keys, Force Quit. The window server acts on them before any app hears of them, so
/// a picture with the keyboard never gets them. Holding them turns the window server's handling
/// off for this login session; they then arrive like any other key (through the picture's
/// `performKeyEquivalent` and `keyDown`) and go to the target. Letting go turns it back on.
///
/// This is the switch virtualisation and remote desktop apps use. It is a private part of
/// CoreGraphics, looked up when first needed so that a macOS without it only loses the feature.
/// The window server ties the setting to this process's connection: it ends with the process, so
/// a crash cannot leave the Mac without its shortcuts.
enum SystemShortcuts {
    private typealias SetMode = @convention(c) (Int32, Int32) -> Int32
    private typealias MainConnection = @convention(c) () -> Int32
    private static let library = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
    private static let setMode: SetMode? = dlsym(library, "CGSSetGlobalHotKeyOperatingMode").map { unsafeBitCast($0, to: SetMode.self) }
    private static let connection: MainConnection? = dlsym(library, "CGSMainConnectionID").map { unsafeBitCast($0, to: MainConnection.self) }
    /// `CGSGlobalHotKeyOperatingMode`: enabled, and disabled.
    private static let enabled: Int32 = 0, disabled: Int32 = 1

    /// True while they go to the target.
    static var held = false {
        didSet {
            guard held != oldValue, let setMode, let connection else { return }
            if setMode(connection(), held ? disabled : enabled) != 0 { held = false }
        }
    }
}

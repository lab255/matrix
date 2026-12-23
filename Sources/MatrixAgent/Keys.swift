import Foundation
import MatrixHID

/// Key combinations named the way people and models write them ("cmd+shift+t", "ctrl+alt+delete",
/// "Return", "F5"), turned into USB HID keyboard usages. Names are case-insensitive; "+" joins the
/// keys of one chord, held together and let go in reverse order.
public enum KeyChord {
    public static let modifiers: [String: UInt16] = [
        "ctrl": 0xE0, "control": 0xE0, "lctrl": 0xE0, "shift": 0xE1, "lshift": 0xE1,
        "alt": 0xE2, "option": 0xE2, "opt": 0xE2, "lalt": 0xE2,
        "cmd": 0xE3, "command": 0xE3, "super": 0xE3, "win": 0xE3, "windows": 0xE3, "meta": 0xE3, "gui": 0xE3,
        "rctrl": 0xE4, "rshift": 0xE5, "ralt": 0xE6, "altgr": 0xE6, "rcmd": 0xE7, "rsuper": 0xE7,
    ]

    public static let keys: [String: UInt16] = {
        var k: [String: UInt16] = [
            "enter": 0x28, "return": 0x28, "escape": 0x29, "esc": 0x29, "backspace": 0x2A, "tab": 0x2B, "space": 0x2C,
            "minus": 0x2D, "-": 0x2D, "equal": 0x2E, "equals": 0x2E, "=": 0x2E, "[": 0x2F, "bracketleft": 0x2F, "]": 0x30, "bracketright": 0x30,
            "backslash": 0x31, "\\": 0x31, "semicolon": 0x33, ";": 0x33, "quote": 0x34, "apostrophe": 0x34, "'": 0x34,
            "grave": 0x35, "backquote": 0x35, "`": 0x35, "comma": 0x36, ",": 0x36, "period": 0x37, ".": 0x37, "slash": 0x38, "/": 0x38,
            "capslock": 0x39, "printscreen": 0x46, "print": 0x46, "sysrq": 0x46, "scrolllock": 0x47, "pause": 0x48, "break": 0x48,
            "insert": 0x49, "home": 0x4A, "pageup": 0x4B, "page_up": 0x4B, "prior": 0x4B, "delete": 0x4C, "del": 0x4C, "forwarddelete": 0x4C,
            "end": 0x4D, "pagedown": 0x4E, "page_down": 0x4E, "next": 0x4E,
            "right": 0x4F, "arrowright": 0x4F, "left": 0x50, "arrowleft": 0x50, "down": 0x51, "arrowdown": 0x51, "up": 0x52, "arrowup": 0x52,
            "numlock": 0x53, "menu": 0x65, "application": 0x65, "contextmenu": 0x65, "power": 0x66,
            "kp_enter": 0x58, "kp_0": 0x62, "kp_decimal": 0x63,
        ]
        for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() { k[String(c)] = 0x04 + UInt16(i) }
        for (i, c) in "1234567890".enumerated() { k[String(c)] = 0x1E + UInt16(i) }
        for n in 1...12 { k["f\(n)"] = 0x3A + UInt16(n - 1) }
        for n in 13...24 { k["f\(n)"] = 0x68 + UInt16(n - 13) }
        for n in 1...9 { k["kp_\(n)"] = 0x59 + UInt16(n - 1) }
        return k
    }()

    /// What each key named here stands for, alone and with Shift: the names are those of a US keyboard.
    static let characters: [UInt16: (plain: UInt32, shifted: UInt32)] = {
        var out = [UInt16: (plain: UInt32, shifted: UInt32)]()
        for (c, chords) in Layouts.us.direct where chords.count == 1 && c.unicodeScalars.first!.value > 0x20 {
            let u = UInt16(chords[0].usage), v = c.unicodeScalars.first!.value
            if chords[0].modifiers.isEmpty { out[u, default: (0, 0)].plain = v } else { out[u, default: (0, 0)].shifted = v }
        }
        return out
    }()

    /// One chord: modifiers first (in the order given), then the other keys.
    public static func parse(_ chord: String) throws -> [UInt16] {
        let trimmed = chord.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw ToolError("empty key combination") }
        // "+" on its own, or at the end ("ctrl++"), is the plus key: shift and "=" on most layouts.
        var parts = trimmed.split(separator: "+", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
        if trimmed == "+" || trimmed.hasSuffix("++") { parts = parts.filter { !$0.isEmpty } + ["shift", "="] }
        var usages = [UInt16]()
        for raw in parts where !raw.isEmpty {
            let name = raw.lowercased().replacingOccurrences(of: " ", with: "")
            guard let u = modifiers[name] ?? keys[name] else {
                throw ToolError("unknown key \"\(raw)\" in \"\(chord)\". Use names such as ctrl, alt, shift, cmd, enter, tab, escape, backspace, delete, up, f5, a, 1. To type text, use type_text.")
            }
            if !usages.contains(u) { usages.append(u) }
        }
        guard !usages.isEmpty else { throw ToolError("no keys in \"\(chord)\"") }
        // Modifiers go down first whatever order they were written in.
        return usages.filter { $0 >= 0xE0 } + usages.filter { $0 < 0xE0 }
    }

    /// Several chords, pressed one after another: "ctrl+a ctrl+c" or a list.
    public static func sequence(_ text: String) throws -> [[UInt16]] {
        try text.split(whereSeparator: { $0 == " " || $0 == "," }).map { try parse(String($0)) }
    }
}

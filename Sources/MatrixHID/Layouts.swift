import Foundation

/// Built-in layouts. Key usages are from the USB HID keyboard page.
public enum Layouts {
    // Physical keys in reading order.
    static let digits: [UInt8] = [0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27]
    static let qRow: [UInt8] = [0x14, 0x1A, 0x08, 0x15, 0x17, 0x1C, 0x18, 0x0C, 0x12, 0x13]   // Q W E R T Y U I O P positions
    static let aRow: [UInt8] = [0x04, 0x16, 0x07, 0x09, 0x0A, 0x0B, 0x0D, 0x0E, 0x0F]         // A S D F G H J K L positions
    static let zRow: [UInt8] = [0x1D, 0x1B, 0x06, 0x19, 0x05, 0x11, 0x10]                     // Z X C V B N M positions
    static let minus: UInt8 = 0x2D, equals: UInt8 = 0x2E, lBracket: UInt8 = 0x2F, rBracket: UInt8 = 0x30
    static let backslash: UInt8 = 0x31, isoHash: UInt8 = 0x32, semicolon: UInt8 = 0x33, quote: UInt8 = 0x34
    static let grave: UInt8 = 0x35, comma: UInt8 = 0x36, period: UInt8 = 0x37, slash: UInt8 = 0x38, isoExtra: UInt8 = 0x64

    /// Built-in layouts are the PC (Windows and Linux) variants. `us` also matches Macs; for other
    /// Mac layouts, or anything else, supply a JSON layout file (see `KeyboardLayout.load`).
    /// Where Windows and Linux disagree there are two variants: the plain name is the part they
    /// share (or, for `fr`, Windows), and the suffix says which system the rest belongs to.
    public static let all: [String: KeyboardLayout] = ["us": us, "uk": uk, "uk-windows": ukWindows, "de": de, "fr": fr, "fr-linux": frLinux]

    /// US ANSI QWERTY.
    public static let us: KeyboardLayout = {
        var l = KeyboardLayout(name: "us")
        l.row(digits, "1234567890", "!@#$%^&*()")
        l.row(qRow, "qwertyuiop", "QWERTYUIOP")
        l.row(aRow, "asdfghjkl", "ASDFGHJKL")
        l.row(zRow, "zxcvbnm", "ZXCVBNM")
        l.row([minus, equals, lBracket, rBracket, backslash, semicolon, quote, grave, comma, period, slash],
              "-=[]\\;'`,./", "_+{}|:\"~<>?")
        return l
    }()

    /// United Kingdom ISO QWERTY: the keys Windows and Linux agree on.
    public static let uk: KeyboardLayout = ukBase(name: "uk")

    /// United Kingdom as Windows has it: also the acute vowels on AltGr and the broken bar.
    /// (Linux puts other characters on those keys, so they are not in plain `uk`.)
    public static let ukWindows: KeyboardLayout = {
        var l = ukBase(name: "uk-windows")
        l.key("¦", grave, .altGr)
        for (c, u) in [("á", 0x04), ("é", 0x08), ("í", 0x0C), ("ó", 0x12), ("ú", 0x18)] as [(Character, UInt8)] {
            l.key(c, u, .altGr)
            l.key(Character(String(c).uppercased()), u, [.altGr, .leftShift])
        }
        return l
    }()

    private static func ukBase(name: String) -> KeyboardLayout {
        var l = KeyboardLayout(name: name)
        l.row(digits, "1234567890", "!\"£$%^&*()")
        l.row(qRow, "qwertyuiop", "QWERTYUIOP")
        l.row(aRow, "asdfghjkl", "ASDFGHJKL")
        l.row(zRow, "zxcvbnm", "ZXCVBNM")
        l.row([minus, equals, lBracket, rBracket, isoHash, semicolon, quote, grave, comma, period, slash, isoExtra],
              "-=[]#;'`,./\\", "_+{}~:@¬<>?|")
        l.key("€", 0x21, .altGr)
        return l
    }

    /// German QWERTZ (T1), with its three dead keys.
    public static let de: KeyboardLayout = {
        var l = KeyboardLayout(name: "de")
        l.row(digits, "1234567890", "!\"§$%&/()=")
        l.row(qRow, "qwertzuiop", "QWERTZUIOP")
        l.row(aRow, "asdfghjkl", "ASDFGHJKL")
        l.row(zRow, "yxcvbnm", "YXCVBNM")
        l.row([minus, lBracket, rBracket, isoHash, semicolon, quote, comma, period, slash, isoExtra],
              "ßü+#öä,.-<", "?Ü*'ÖÄ;:_>")
        l.key("°", grave, .leftShift)
        for (c, u) in [("²", 0x1F), ("³", 0x20), ("{", 0x24), ("[", 0x25), ("]", 0x26), ("}", 0x27), ("\\", minus),
                       ("@", 0x14), ("€", 0x08), ("~", rBracket), ("|", isoExtra), ("µ", 0x10)] as [(Character, UInt8)] {
            l.key(c, u, .altGr)
        }
        l.deadKey(mark: "\u{0302}", spacing: "^", Chord(grave), bases: "aeiouAEIOU")
        l.deadKey(mark: "\u{0301}", spacing: "´", Chord(equals), bases: "aeiouyAEIOUY")
        l.deadKey(mark: "\u{0300}", spacing: "`", Chord(equals, .leftShift), bases: "aeiouAEIOU")
        return l
    }()

    private static func frenchBase(name: String) -> KeyboardLayout {
        var l = KeyboardLayout(name: name)
        l.row(digits, "&é\"'(-è_çà", "1234567890")
        l.row(qRow, "azertyuiop", "AZERTYUIOP")
        l.row(aRow, "qsdfghjkl", "QSDFGHJKL")
        l.row(zRow, "wxcvbn,", "WXCVBN?")
        l.row([semicolon, comma, period, slash, quote, isoHash, rBracket, isoExtra, minus, equals],
              "m;:!ù*$<)=", "M./§%µ£>°+")
        l.key("²", grave)
        for (c, u) in [("#", 0x20), ("{", 0x21), ("[", 0x22), ("|", 0x23), ("\\", 0x25), ("^", 0x26), ("@", 0x27),
                       ("]", minus), ("}", equals), ("€", 0x08), ("¤", rBracket)] as [(Character, UInt8)] {
            l.key(c, u, .altGr)
        }
        l.deadKey(mark: "\u{0302}", spacing: nil, Chord(lBracket), bases: "aeiouAEIOU")
        l.deadKey(mark: "\u{0308}", spacing: "¨", Chord(lBracket, .leftShift), bases: "aeiouyAEIOU")
        return l
    }

    /// French AZERTY as Windows implements it: AltGr+2 and AltGr+7 are dead keys (tilde and grave).
    public static let fr: KeyboardLayout = {
        var l = frenchBase(name: "fr")
        l.deadKey(mark: "\u{0303}", spacing: "~", Chord(0x1F, .altGr), bases: "anoANO")
        l.deadKey(mark: "\u{0300}", spacing: "`", Chord(0x24, .altGr), bases: "aeiouAEIOU")
        return l
    }()

    /// French AZERTY as Linux (xkb `fr`) implements it: AltGr+2 and AltGr+7 type ~ and ` directly.
    public static let frLinux: KeyboardLayout = {
        var l = frenchBase(name: "fr-linux")
        l.key("~", 0x1F, .altGr); l.key("`", 0x24, .altGr)
        return l
    }()
}

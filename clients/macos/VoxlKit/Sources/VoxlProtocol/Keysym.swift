/// X keysyms for Mac keys. The server finds the key that types a keysym on its own layout,
/// so the Mac's layout decides what each key types.
public enum Keysym {
    /// Keys that don't type a character, by Mac virtual key code.
    private static let named: [UInt16: UInt32] = [
        36: 0xff0d, 48: 0xff09, 51: 0xff08, 53: 0xff1b, 76: 0xff0d, 117: 0xffff,
        115: 0xff50, 119: 0xff57, 116: 0xff55, 121: 0xff56, 114: 0xff63, 71: 0xff7f,
        123: 0xff51, 126: 0xff52, 124: 0xff53, 125: 0xff54,
        122: 0xffbe, 120: 0xffbf, 99: 0xffc0, 118: 0xffc1, 96: 0xffc2, 97: 0xffc3,
        98: 0xffc4, 100: 0xffc5, 101: 0xffc6, 109: 0xffc7, 103: 0xffc8, 111: 0xffc9,
        105: 0xffca, 107: 0xffcb, 113: 0xffcc, 106: 0xffcd, 64: 0xffce, 79: 0xffcf, 80: 0xffd0,
    ]

    /// US QWERTY characters of the letter and punctuation keys, by Mac virtual key code.
    private static let qwerty: [UInt16: Character] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v",
        11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t", 31: "o", 32: "u",
        34: "i", 35: "p", 37: "l", 38: "j", 40: "k", 45: "n", 46: "m",
        24: "=", 27: "-", 30: "]", 33: "[", 39: "'", 41: ";", 42: "\\", 43: ",", 44: "/",
        47: ".", 50: "`",
    ]

    /// The keysym for a key press. `characters` is what the key types with Shift applied
    /// but without Command, Control and Option. With `shortcut` (Command or Control held)
    /// a non-Latin layout's letter becomes the US one on that key, which is what desktop
    /// apps match their shortcuts against.
    public static func key(code: UInt16, characters: String, shortcut: Bool = false) -> UInt32? {
        if let sym = named[code] { return sym }
        guard let c = characters.first, characters.count == 1, let scalar = c.unicodeScalars.first else { return nil }
        if shortcut, scalar.value > 0x24f, let latin = qwerty[code] {
            return latin.unicodeScalars.first!.value
        }
        // Control characters, and AppKit's private-use codes for function keys.
        if scalar.value < 0x20 || scalar.value == 0x7f || (0xf700...0xf8ff).contains(scalar.value) { return nil }
        return character(scalar)
    }

    /// Latin-1 characters are their own keysym; the rest go as Unicode.
    public static func character(_ s: Unicode.Scalar) -> UInt32 {
        (0x20...0x7e).contains(s.value) || (0xa0...0xff).contains(s.value) ? s.value : 0x0100_0000 + s.value
    }

    public enum Modifier: Sendable { case shift, control, option, command }

    /// The modifier a Mac key is, and whether it's the right-hand one.
    public static func modifier(code: UInt16) -> (Modifier, right: Bool)? {
        switch code {
        case 56: (.shift, false)
        case 60: (.shift, true)
        case 59: (.control, false)
        case 62: (.control, true)
        case 58: (.option, false)
        case 61: (.option, true)
        case 55: (.command, false)
        case 54: (.command, true)
        default: nil
        }
    }

    /// Command stays Command on a Mac. On Linux and Windows the left one is Control, so
    /// ⌘C copies there too, and the right one is the Super or Windows key.
    public static func modifier(_ m: Modifier, right: Bool, remoteOS: String?) -> UInt32 {
        switch m {
        case .shift: right ? 0xffe2 : 0xffe1
        case .control: right ? 0xffe4 : 0xffe3
        case .option: right ? 0xffea : 0xffe9
        case .command where remoteOS == "macos": right ? 0xffec : 0xffeb
        case .command: right ? 0xffec : 0xffe3
        }
    }
}

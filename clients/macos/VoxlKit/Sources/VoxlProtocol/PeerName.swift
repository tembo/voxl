import Foundation

/// Names that come from another machine, or go to one.
public enum PeerName {
    /// One line without control characters or invisible ones that reorder or hide text, at
    /// most 64 characters long. Nil if nothing is left. voxl cleans device names the same way
    /// (`clean_name` in src/devices.rs), so what this returns is what it lists.
    public static func clean(_ name: String) -> String? {
        var line = String.UnicodeScalarView()
        var gap = false
        for c in name.unicodeScalars {
            if c.properties.isWhitespace {
                gap = !line.isEmpty
            } else if c.properties.generalCategory != .control, !isInvisible(c.value) {
                guard line.count + (gap ? 2 : 1) <= 64 else { break }
                if gap { line.append(" ") }
                gap = false
                line.append(c)
            }
        }
        return line.isEmpty ? nil : String(line)
    }

    private static func isInvisible(_ c: UInt32) -> Bool {
        switch c {
        case 0xAD, 0x34F, 0x61C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180B...0x180F, 0x200B...0x200F, 0x202A...0x202E,
             0x2060...0x206F, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0...0xFFFB, 0xE0000...0xE0FFF: true
        default: false
        }
    }

    /// The command that takes a device off voxl's list, to paste into a shell.
    public static func removalCommand(for device: String) -> String {
        let isPlain = !device.contains { "\"$`\\!".contains($0) }
        let quoted = isPlain ? "\"\(device)\"" : "'\(device.replacingOccurrences(of: "'", with: "'\\''"))'"
        return "voxl devices remove \(quoted)"
    }
}

import Foundation

/// Names for files that come from a machine, safe to create on this Mac. The machine isn't
/// trusted: a name may try to leave the folder, hide itself or look like something else.
public enum LocalName {
    /// Leaves room below the file system's 255 bytes for " 2" or ".zip".
    static let limit = 200

    /// One plain, visible file name, whatever comes in.
    public static func clean(_ name: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar {
            // The Finder shows a colon as a slash.
            case "/", ":": out.append("_")
            // Emoji and some scripts need these joiners.
            case "\u{200C}", "\u{200D}": out.append(scalar)
            default:
                switch scalar.properties.generalCategory {
                case .control, .lineSeparator, .paragraphSeparator, .surrogate: out.append("_")
                // Invisible. Some turn the text around, so that "gpj.app" reads "ppa.jpg".
                case .format: break
                case .spaceSeparator:
                    // A long gap can push the real extension out of sight.
                    if !out.suffix(2).elementsEqual([" ", " "]) { out.append(" ") }
                default: out.append(scalar)
                }
            }
        }
        var clean = String(out).trimmingCharacters(in: .whitespaces)
        // Hidden, or the folder itself or the one above it.
        if clean.hasPrefix(".") { clean = "_" + clean.dropFirst() }
        return clean.isEmpty ? "Untitled" : shorten(clean, to: limit)
    }

    /// What a folder is called when it arrives, as a zip.
    public static func zip(_ folder: String) -> String { clean(folder) + ".zip" }

    /// "name 2.ext", as the Finder numbers copies.
    public static func numbered(_ name: String, _ n: Int) -> String {
        let (stem, ext) = split(name)
        return "\(stem) \(n)\(ext)"
    }

    /// The extension with its dot. A long one is a part of the name.
    private static func split(_ name: String) -> (stem: Substring, ext: Substring) {
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex, name[dot...].utf8.count <= 20 else { return (name[...], "") }
        return (name[..<dot], name[dot...])
    }

    /// At most this many bytes, with the extension kept.
    static func shorten(_ name: String, to limit: Int) -> String {
        guard name.utf8.count > limit else { return name }
        let (stem, ext) = split(name)
        var length = ext.utf8.count
        let kept = stem.unicodeScalars.prefix { scalar in
            length += String(scalar).utf8.count
            return length <= limit
        }
        return String(String.UnicodeScalarView(kept)) + ext
    }
}

/// Names for files sent to a machine: ones voxl accepts (src/files.rs `clean_name`) and the
/// machine's system can store.
public enum RemoteName {
    public static func clean(_ name: String, os: String?) -> String {
        // The Finder's slash is stored as a colon. Windows would take what's after one for a
        // hidden stream of the file.
        let reserved: Set<Unicode.Scalar> = os == "windows" ? ["/", "\\", ":", "<", ">", "\"", "|", "?", "*"] : ["/", "\\"]
        var out = String.UnicodeScalarView()
        for scalar in name.precomposedStringWithCanonicalMapping.unicodeScalars {
            out.append(reserved.contains(scalar) || scalar.properties.generalCategory == .control ? "_" : scalar)
        }
        var clean = String(out).trimmingCharacters(in: .whitespaces)
        if os == "windows" {
            while clean.hasSuffix(".") || clean.hasSuffix(" ") { clean.removeLast() }
        }
        if clean.isEmpty || clean == "." || clean == ".." { return "Untitled" }
        return LocalName.shorten(clean, to: LocalName.limit)
    }
}

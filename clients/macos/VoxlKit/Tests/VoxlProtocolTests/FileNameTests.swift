import Testing
@testable import VoxlProtocol

@Suite struct FileNameTests {
    @Test(arguments: [
        ("report.pdf", "report.pdf"), ("Zoë 日本語 👩‍👩‍👧.txt", "Zoë 日本語 👩‍👩‍👧.txt"),
        // Out of the folder.
        ("../../etc/passwd", "_._.._etc_passwd"), ("/etc/passwd", "_etc_passwd"), ("a:b", "a_b"),
        ("..", "_."), (".", "_"), ("", "Untitled"), ("  ", "Untitled"),
        // Out of sight.
        (".zshrc", "_zshrc"), ("\u{200B}.zshrc", "_zshrc"), (" .zshrc", "_zshrc"),
        // Made to look like something else.
        ("holiday\u{202E}gpj.app", "holidaygpj.app"), ("a\u{2066}b\u{FEFF}c", "abc"),
        ("a\nb\0c\u{1B}[31m\u{2028}d", "a_b_c_[31m_d"),
        ("photo.jpg" + String(repeating: "\u{3000}", count: 80) + ".app", "photo.jpg  .app"),
    ])
    func aNameFromAMachineIsOnePlainVisibleName(raw: String, expected: String) {
        #expect(LocalName.clean(raw) == expected)
    }

    @Test func longNamesKeepTheirExtensionAndWholeCharacters() {
        for unit in ["a", "é", "日", "👍"] {
            let name = LocalName.clean(String(repeating: unit, count: 400) + ".tar.gz")
            #expect(name.utf8.count <= LocalName.limit && name.utf8.count > LocalName.limit - 5)
            #expect(name.hasSuffix(".gz") && !name.contains("\u{FFFD}"))
        }
        #expect(LocalName.clean("a." + String(repeating: "b", count: 400)).utf8.count <= LocalName.limit)
    }

    @Test func copiesAreNumberedBeforeTheExtension() {
        #expect(LocalName.numbered("a.txt", 2) == "a 2.txt")
        #expect(LocalName.numbered("Makefile", 3) == "Makefile 3")
        #expect(LocalName.zip("../x") == "_._x.zip")
    }

    @Test func namesForAMachineAreOnesItCanStore() {
        #expect(RemoteName.clean("a\\b\nc:d", os: "linux") == "a_b_c:d")
        #expect(RemoteName.clean("a:b?.txt. ", os: "windows") == "a_b_.txt")
        #expect(RemoteName.clean("e\u{301}", os: nil).unicodeScalars.count == 1)
        #expect(RemoteName.clean("...", os: "windows") == "Untitled")
        #expect(RemoteName.clean(".env", os: "linux") == ".env")
    }
}

import Foundation
import Testing
@testable import VoxlProtocol

@Suite struct PeerNameTests {
    @Test(arguments: [
        ("framework", "framework"),
        ("Darren's MacBook Pro", "Darren's MacBook Pro"),
        ("  Büro \t 💻\r\n", "Büro 💻"),
        // As tests/pair.py has it, and what voxl makes of it.
        ("Evil\u{1b}[31m\r\n\u{202e}Mac", "Evil[31m Mac"),
        (String(repeating: "x", count: 500), String(repeating: "x", count: 64)),
        (String(repeating: "x", count: 63) + " yz", String(repeating: "x", count: 63)),
    ]) func namesAreCleanedAndCutShort(name: String, clean: String) {
        #expect(PeerName.clean(name) == clean)
    }

    @Test(arguments: ["", " \n", "\u{200b}\u{202e}", "\u{7}"]) func nothingToShowIsNoName(name: String) {
        #expect(PeerName.clean(name) == nil)
    }

    /// It's meant to be pasted into a shell, so nothing in the name may run there.
    @Test(arguments: ["Darren's MacBook Pro", "$(id) `id`", "a\"; id; \"", "it's $HOME\\", "wow!"])
    func theRemovalCommandNamesExactlyThisDevice(name: String) throws {
        let shell = Process()
        let out = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "voxl() { printf '%s|' \"$@\"; }; " + PeerName.removalCommand(for: name)]
        shell.standardOutput = out
        try shell.run()
        shell.waitUntilExit()
        #expect(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "devices|remove|\(name)|")
    }

    @Test func anAddressKeepsItsPortAndSchemeWhenItsNameIsResolved() throws {
        let named = try #require(ServerAddress("framework.local:7000")).at(ip: "192.0.2.1")
        #expect(named.candidates.map(\.absoluteString) == ["https://192.0.2.1:7000", "http://192.0.2.1:7000"])
        #expect(named.host == "192.0.2.1" && named.text == "192.0.2.1:7000")
        let v6 = try #require(ServerAddress("https://framework.local:7000")).at(ip: "2001:db8::1")
        #expect(v6.candidates.map(\.absoluteString) == ["https://[2001:db8::1]:7000"])
    }
}

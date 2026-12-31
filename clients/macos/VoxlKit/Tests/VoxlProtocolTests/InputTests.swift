import Foundation
import Testing
@testable import VoxlProtocol

@Suite struct InputTests {
    /// The wire format src/server.rs `handle_text` parses.
    @Test func commands() {
        #expect(Command.ack(4_294_967_295).text == "a,4294967295")
        #expect(Command.video(true).text == "v,1" && Command.video(false).text == "v,0")
        #expect(Command.move(x: 10, y: 20).text == "m,10,20")
        #expect(Command.button(3, down: true).text == "b,3,1")
        #expect(Command.scroll(dx: 0, dy: -12.34).text == "sp,0.0,-12.3")
        #expect(Command.key(65, down: false).text == "k,65,0")
        #expect(Command.clipboard("hello, 世界\n📝").text == "c,hello, 世界\n📝")
        #expect(Command.keyframe.text == "kf" && Command.releaseAll.text == "r")
    }

    @Test func charactersBecomeKeysyms() {
        #expect(Keysym.key(code: 0, characters: "a") == 0x61)
        #expect(Keysym.key(code: 0, characters: "A") == 0x41)
        #expect(Keysym.key(code: 27, characters: "ß") == 0xdf)
        #expect(Keysym.key(code: 0, characters: "ф") == 0x0100_0444)
        #expect(Keysym.key(code: 36, characters: "\r") == 0xff0d)
        #expect(Keysym.key(code: 126, characters: "\u{f700}") == 0xff52)
        #expect(Keysym.key(code: 200, characters: "\u{f746}") == nil)
        #expect(Keysym.key(code: 200, characters: "") == nil)
    }

    @Test func shortcutsOnANonLatinLayoutUseTheKeysLatinLetter() {
        // ⌘C on a Russian layout, where that key types "с" (Cyrillic).
        #expect(Keysym.key(code: 8, characters: "с", shortcut: true) == 0x63)
        // French AZERTY keeps its own letters.
        #expect(Keysym.key(code: 0, characters: "q", shortcut: true) == 0x71)
    }

    @Test func commandIsControlExceptOnAMac() {
        #expect(Keysym.modifier(.command, right: false, remoteOS: "macos") == 0xffeb)
        #expect(Keysym.modifier(.command, right: false, remoteOS: "linux") == 0xffe3)
        #expect(Keysym.modifier(.command, right: true, remoteOS: "windows") == 0xffec)
        #expect(Keysym.modifier(.control, right: false, remoteOS: "linux") == 0xffe3)
    }

    @Test func addresses() throws {
        let bare = try #require(ServerAddress(" 192.168.1.20 "))
        #expect(bare.candidates.map(\.absoluteString) == [
            "https://192.168.1.20:6901", "https://192.168.1.20:6443", "https://192.168.1.20", "http://192.168.1.20:6901",
        ])
        #expect(bare.password == nil && bare.suggestedName == "192.168.1.20")

        let port = try #require(ServerAddress("pi.local:7000"))
        #expect(port.candidates.map(\.absoluteString) == ["https://pi.local:7000", "http://pi.local:7000"])
        #expect(port.suggestedName == "pi")

        // voxl's sign-in link. The password must not stay in the address.
        let link = try #require(ServerAddress("http://localhost:6901/?token=s%26cret"))
        #expect(link.candidates.map(\.absoluteString) == ["http://localhost:6901"])
        #expect(link.password == "s&cret")

        let v6 = try #require(ServerAddress("fd7a:115c::1"))
        #expect(v6.candidates.first?.absoluteString == "https://[fd7a:115c::1]:6901")

        // The same link for the app: TLS or not is found out by trying.
        let app = try #require(ServerAddress("voxl://studio.local:6901/?token=s%26cret"))
        #expect(app.candidates.map(\.absoluteString) == ["https://studio.local:6901", "http://studio.local:6901"])
        #expect(app.password == "s&cret" && app.text == "studio.local:6901")
        // What the Address field keeps must still reach the same servers.
        #expect(ServerAddress(app.text)?.candidates == app.candidates)
        #expect(ServerAddress(link.text)?.candidates == link.candidates)

        for bad in ["", "   ", "ftp://x", "two words", "https://"] { #expect(ServerAddress(bad) == nil, "\(bad)") }
    }

    @Test func savedMachinesAreRecognised() throws {
        let nearby = try #require(ServerAddress("Studio.local:6901"))
        for same in ["https://studio.local:6901", "http://studio.local:6901"] {
            #expect(nearby.matches(try #require(URL(string: same))))
        }
        // Another voxl on the same machine, and another machine.
        for other in ["https://studio.local:6902", "https://studio.local", "https://pi.local:6901"] {
            #expect(!nearby.matches(try #require(URL(string: other))))
        }
    }
}

import Foundation
import Testing
@testable import VoxlProtocol

@Suite struct ServerMessageTests {
    /// A video message as src/video.rs `encode_loop` lays it out.
    private func video(flags: UInt8, frame: UInt32, stripe: UInt8, parts: UInt8, y: UInt16, payload: [UInt8]) -> Data {
        var d = Data([0x01, flags])
        withUnsafeBytes(of: frame.bigEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(123).bigEndian) { d.append(contentsOf: $0) }
        d.append(contentsOf: [stripe, 4, parts, 0])
        withUnsafeBytes(of: y.bigEndian) { d.append(contentsOf: $0) }
        return d + payload
    }

    @Test func helloDescribesTheDesktop() throws {
        // As voxl 0.4.1 sends it, with fields this app doesn't use.
        let text = #"{"audio":true,"files":{"dir":"Downloads","drop":true},"h":800,"mic":false,"os":"linux","stripes":[[0,400],[400,400]],"t":"hello","w":1280,"future":[1]}"#
        guard case .hello(let h)? = ServerMessage.parse(text: text) else { Issue.record("not a hello"); return }
        #expect(h.width == 1280 && h.height == 800)
        #expect(h.stripes == [.init(y: 0, height: 400), .init(y: 400, height: 400)])
        #expect(h.os == "linux")
        #expect(!h.readOnly)
    }

    @Test func helloWithoutStripesIsOneStripe() {
        guard case .hello(let h)? = ServerMessage.parse(text: #"{"t":"hello","w":640,"h":480,"readOnly":true}"#) else {
            Issue.record("not a hello")
            return
        }
        #expect(h.stripes == [.init(y: 0, height: 480)])
        #expect(h.readOnly)
    }

    @Test func theMicrophoneIsForViewersWhoMayUseIt() throws {
        for (fields, takes) in [(#""mic":true"#, true), (#""mic":false"#, false), (#""os":"linux""#, false), (#""mic":true,"readOnly":true"#, false)] {
            guard case .hello(let h)? = ServerMessage.parse(text: #"{"t":"hello","w":640,"h":480,\#(fields)}"#) else {
                Issue.record("not a hello")
                return
            }
            #expect(h.microphone == takes, "\(fields)")
        }
        #expect(ServerMessage.parse(text: #"{"t":"mic","on":true}"#) == .microphone(true))
        #expect(ServerMessage.parse(text: #"{"t":"mic","on":false}"#) == .microphone(false))
    }

    @Test func pingIsEchoedExactly() {
        // Past 2^53, where a detour through Double would change it.
        #expect(ServerMessage.parse(text: #"{"t":"ping","s":9007199254740993}"#) == .ping("9007199254740993"))
        #expect(ServerMessage.parse(text: #"{"t":"ping","s":"00ff00ff00ff00ff"}"#) == .ping("00ff00ff00ff00ff"))
        #expect(Command.pong("9007199254740993").text == "po,9007199254740993")
    }

    @Test func unknownAndBrokenTextIsIgnored() {
        for text in ["", "{", "[]", #"{"t":"later"}"#, #"{"t":"hello"}"#, #"{"t":"ping"}"#, #"{"t":"clip"}"#] {
            #expect(ServerMessage.parse(text: text) == nil)
        }
        #expect(ServerMessage.parse(text: #"{"t":"close","reason":"stalled"}"#) == .close)
    }

    @Test func clipboardTextAndImage() {
        #expect(ServerMessage.parse(text: #"{"t":"clip","d":"hello, 世界\n📝"}"#) == .clipboard("hello, 世界\n📝"))
        #expect(ServerMessage.parse(binary: Data([0x04])) == nil, "empty image payload")
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let message = Data([0x04]) + png
        for m in [message, (Data([9, 9]) + message).dropFirst(2)] {
            #expect(ServerMessage.parse(binary: m) == .clipboardImage(png))
        }
    }

    @Test func videoHeader() throws {
        let message = video(flags: 0b11, frame: 0xfeed_beef, stripe: 2, parts: 3, y: 1200, payload: [0, 0, 1, 0x65])
        // Also as a slice, whose indices don't start at 0.
        for m in [message, (Data([9, 9, 9]) + message).dropFirst(3)] {
            guard case .video(let p)? = ServerMessage.parse(binary: m) else { Issue.record("not video"); return }
            #expect(p.isKeyframe)
            #expect(p.frame == 0xfeed_beef)
            #expect(p.stripe == 2 && p.parts == 3 && p.y == 1200)
            #expect(Array(p.payload) == [0, 0, 1, 0x65])
        }
    }

    @Test func cursor() {
        var m = Data([0x03, 0, 0, 2, 0, 1, 0, 1, 0, 0, 0, 0, 0, 7])
        #expect(ServerMessage.parse(binary: m) == nil, "pixels missing")
        m.append(contentsOf: [1, 2, 3, 4, 5, 6, 7, 8])
        guard case .cursor(let c)? = ServerMessage.parse(binary: m) else { Issue.record("not a cursor"); return }
        #expect(c.width == 2 && c.height == 1 && c.hotX == 1 && c.hotY == 0)
        #expect(Array(c.rgba) == [1, 2, 3, 4, 5, 6, 7, 8])
        guard case .cursor(let hidden)? = ServerMessage.parse(binary: Data([0x03] + [UInt8](repeating: 0, count: 13)))
        else { Issue.record("not a cursor"); return }
        #expect(hidden.isHidden)
    }

    @Test func truncatedBinaryNeverCrashes() {
        let whole = video(flags: 1, frame: 1, stripe: 0, parts: 1, y: 0, payload: [1])
        for n in 0..<whole.count { #expect(ServerMessage.parse(binary: whole.prefix(n)) == nil) }
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            let bytes = (0..<Int.random(in: 0...40, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            _ = ServerMessage.parse(binary: Data([UInt8.random(in: 0...5, using: &rng)] + bytes))
        }
    }
}

import Foundation
import Testing
@testable import VoxlProtocol

@Suite struct StreamTests {
    @Test func framesComeOutWholeAndInOrder() {
        var a = FrameAssembler<String>()
        a.expect(frame: 1, parts: 2)
        a.expect(frame: 1, parts: 2)
        a.expect(frame: 2, parts: 1)
        #expect(a.finish(frame: 1, part: "1a").isEmpty)
        // Frame 2 is ready first, but waits for frame 1.
        #expect(a.finish(frame: 2, part: "2a").isEmpty)
        let done = a.finish(frame: 1, part: "1b")
        #expect(done.map(\.id) == [1, 2])
        #expect(done.map(\.parts) == [["1a", "1b"], ["2a"]])
    }

    @Test func aFrameThatCannotBeDecodedIsStillHandedOut() {
        // Otherwise it's never acked and the server stops sending.
        var a = FrameAssembler<String>()
        a.expect(frame: 7, parts: 2)
        _ = a.finish(frame: 7, part: nil)
        let done = a.finish(frame: 7, part: nil)
        #expect(done.count == 1 && done[0].id == 7 && done[0].parts.isEmpty)
    }

    @Test func idsWrapAround() {
        var a = FrameAssembler<Int>()
        a.expect(frame: .max, parts: 1)
        a.expect(frame: 0, parts: 1)
        #expect(a.finish(frame: 0, part: 0).isEmpty)
        #expect(a.finish(frame: .max, part: 1).map(\.id) == [.max, 0])
    }

    @Test func resetForgetsOldFrames() {
        var a = FrameAssembler<Int>()
        a.expect(frame: 1, parts: 1)
        a.reset()
        #expect(a.finish(frame: 1, part: 1).isEmpty)
        a.expect(frame: 2, parts: 1)
        #expect(a.finish(frame: 2, part: 2).map(\.id) == [2])
    }

    @Test func annexBBecomesLengthPrefixed() {
        let sps: [UInt8] = [0x67, 100, 0, 52], pps: [UInt8] = [0x68, 0xee, 0x3c]
        let slice1: [UInt8] = [0x65, 0, 0, 3, 1, 9], slice2: [UInt8] = [0x65, 0x42]
        // Both start code lengths, as x264 writes them.
        let long: [UInt8] = [0, 0, 0, 1], short: [UInt8] = [0, 0, 1]
        let stream: [UInt8] = Array([long, sps, long, pps, short, slice1, short, slice2].joined())
        let avcc: [UInt8] = Array([[0, 0, 0, 6], slice1, [0, 0, 0, 2], slice2].joined())
        for data in [Data(stream), Data([7] + stream).dropFirst()] {
            let b = AnnexB(data)
            #expect(b.sps == Data(sps) && b.pps == Data(pps))
            #expect(Array(b.avcc) == avcc)
        }
        #expect(AnnexB(Data()).avcc.isEmpty)
        #expect(AnnexB(Data([0, 0, 1])).avcc.isEmpty)
    }

    @Test func pointsMapThroughTheLetterbox() throws {
        // 1280x800 in 1000x1000: scaled by 0.78125 to 1000x625, 187 down.
        let f = try #require(DesktopFit(desktopWidth: 1280, desktopHeight: 800, viewWidth: 1000, viewHeight: 1000))
        #expect(f.x == 0 && f.y == 187 && f.width == 1000 && f.height == 625)
        #expect(f.desktopPoint(x: 500, y: 187) == (640, 0))
        #expect(f.desktopPoint(x: 999.9, y: 811.9) == (1279, 799))
        // Outside the picture, a drag stays at its edge.
        #expect(f.desktopPoint(x: -50, y: 0) == (0, 0))
        #expect(f.desktopPoint(x: 5000, y: 5000) == (1279, 799))
        #expect(DesktopFit(desktopWidth: 0, desktopHeight: 0, viewWidth: 10, viewHeight: 10) == nil)
    }
}

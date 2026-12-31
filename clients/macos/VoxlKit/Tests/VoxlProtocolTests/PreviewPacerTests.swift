import Testing
@testable import VoxlProtocol

@Suite struct PreviewPacerTests {
    /// The frames, by when they come in milliseconds, up to the one that brings a rest.
    private func frames(at times: [Int], parts: Int = 1) -> Int? {
        var pacer = PreviewPacer()
        let start = ContinuousClock.now
        for (i, ms) in times.enumerated() {
            for part in 1...parts where pacer.received(frame: UInt32(i), parts: parts, at: start + .milliseconds(ms)) {
                #expect(part == parts, "only after a whole frame")
                return i
            }
        }
        return nil
    }

    @Test func aStillDesktopKeepsItsVideo() {
        #expect(frames(at: [0]) == nil)
        #expect(frames(at: [0, 151, 168, 185]) == nil, "the server's sharpening isn't movement")
        #expect(frames(at: [0, 151, 168, 185] + (3...40).map { $0 * 500 }) == nil, "a blinking cursor")
    }

    @Test func aMovingOneRestsOnceItsPictureIsWhole() {
        let video = (0..<60).map { $0 * 16 }
        #expect(frames(at: video) == 13)
        #expect(frames(at: video, parts: 3) == 13)
        #expect(frames(at: (0..<60).map { $0 * 100 }) == 4)
    }

    @Test func aStillOneThatStartsToMoveRests() {
        #expect(frames(at: [0, 151, 168, 185] + (0..<60).map { 5000 + $0 * 16 }) == 8)
    }
}

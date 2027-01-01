import Testing
import VoxlProtocol

@Suite struct SoundPacerTests {
    /// Packets that come and go by the 10 ms; nil for one that was left out.
    private struct Line {
        var pacer = SoundPacer()
        var queued = 0

        @discardableResult mutating func arrive() -> Int? {
            let silence = pacer.next(queued: queued, waiting: 0)
            if let silence { queued += silence + 1 }
            return silence
        }
        mutating func play(_ packets: Int) { queued = max(queued - packets, 0) }
    }

    @Test func soundStartsBehindACushionAndAgainAfterAGap() {
        var line = Line()
        #expect(line.arrive() == SoundPacer.cushion)
        line.play(SoundPacer.cushion)
        #expect(line.arrive() == 0, "late, but in time")
        line.play(2)
        #expect(line.arrive() == SoundPacer.cushion, "it ran out")
    }

    @Test func whatIsWaitingAlreadyIsTheCushion() {
        var pacer = SoundPacer()
        #expect(pacer.next(queued: 0, waiting: 2) == SoundPacer.cushion - 2)
        #expect(pacer.next(queued: 0, waiting: SoundPacer.cushion) == 0)
        #expect(pacer.next(queued: 0, waiting: SoundPacer.cushion + 1) == nil, "more is only delay")
    }

    @Test func theDelayOfABurstGoesAway() {
        var line = Line()
        for _ in 0..<30 { line.arrive() }
        #expect(line.queued == SoundPacer.limit)
        var leftOut = 0
        for _ in 0..<100 {
            line.play(1)
            if line.arrive() == nil { leftOut += 1 }
        }
        #expect(line.queued <= SoundPacer.cushion + 1)
        #expect(leftOut <= SoundPacer.limit, "then nothing is missing any more")
    }
}

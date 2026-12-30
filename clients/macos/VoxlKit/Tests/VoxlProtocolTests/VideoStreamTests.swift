import Foundation
import Testing
@testable import VoxlProtocol

@Suite struct VideoStreamTests {
    private func stream(_ width: Int, _ height: Int, stripes: [[Int]] = []) throws -> VideoStream {
        let text = #"{"t":"hello","w":\#(width),"h":\#(height),"stripes":\#(stripes)}"#
        guard case .hello(let hello)? = ServerMessage.parse(text: text) else { throw CancellationError() }
        return VideoStream(hello)
    }

    @Test func fewerStripesAtTheSameSizeLeaveNoneBehind() throws {
        var canvas = StreamCanvas<String>()
        let two = try stream(640, 480, stripes: [[0, 240], [240, 240]])
        canvas.begin(two)
        canvas.add("top", stripe: 0, stream: two.id)
        #expect(canvas.picture == nil, "half a desktop isn't shown")
        canvas.add("bottom", stripe: 1, stream: two.id)
        #expect(canvas.picture == ["top", "bottom"])

        let one = try stream(640, 480)
        canvas.begin(one)
        #expect(canvas.picture == nil)
        canvas.add("whole", stripe: 0, stream: one.id)
        #expect(canvas.picture == ["whole"])
    }

    @Test func framesOfAnotherStreamAreRejectedAndNewerOnesKept() throws {
        var canvas = StreamCanvas<String>()
        let old = try stream(640, 480), new = try stream(800, 600)
        canvas.begin(old)
        canvas.begin(new)
        let isNewTaken = canvas.add("new", stripe: 0, stream: new.id)
        // A frame the last connection was still decoding, and news of its stream.
        let isLateTaken = canvas.add("late", stripe: 0, stream: old.id)
        canvas.begin(old)
        #expect(isNewTaken && !isLateTaken)
        #expect(canvas.picture == ["new"] && canvas.stream == new)
        let news = [old, new, new].map { canvas.drew(stream: $0.id, stripes: 1, completed: true) }
        #expect(news == [.nothing, .presented, .nothing], "only the first picture is news")
        let isStrayTaken = canvas.add("stray", stripe: 1, stream: new.id)
        #expect(!isStrayTaken, "not in the layout")
    }

    @Test func inputWaitsForAPictureOfEveryStream() {
        var r = StreamReadiness()
        r.began(1)
        #expect(!r.takesInput && !r.hasPicture, "a hello isn't a picture")
        r.presented(1)
        #expect(r.takesInput && r.hasPicture)

        r.disconnected()
        r.began(2)
        #expect(!r.takesInput && !r.hasPicture, "the last connection's picture doesn't count")
        r.presented(1)
        #expect(!r.takesInput && !r.hasPicture)
        r.presented(2)
        #expect(r.takesInput)

        // The desktop is resized: the old picture stays up, but clicks would miss.
        r.began(3)
        #expect(!r.takesInput && r.hasPicture)
        // The first picture can be reported before the stream is.
        r.presented(4)
        #expect(!r.takesInput)
        r.began(4)
        #expect(r.takesInput)

        // The tab is hidden and shown again.
        r.paused()
        #expect(!r.takesInput && r.hasPicture)
    }

    // MARK: The first picture

    /// A renderer without a GPU: draws when a frame comes or a retry is due, with as many
    /// stripes as it can make textures for.
    private struct Screen {
        var canvas = StreamCanvas<Int>()
        var readiness = StreamReadiness()
        /// Whether a stripe's texture can be made.
        var texture: (Int) -> Bool = { _ in true }
        var isGPUWorking = true
        var now = 0.0
        var draws = 0
        var retries: [(at: Double, stream: UInt64)] = []

        mutating func begin(_ stream: VideoStream) {
            canvas.begin(stream)
            readiness.began(stream.id)
        }

        mutating func frame(of stream: VideoStream) {
            for i in stream.stripes.indices { canvas.add(i, stripe: i, stream: stream.id) }
            draw()
        }

        mutating func draw() {
            guard let stream = canvas.stream, let picture = canvas.picture else { return }
            draws += 1
            finish(stream, stripes: picture.count { texture($0) })
        }

        mutating func finish(_ stream: VideoStream, stripes: Int) {
            switch canvas.drew(stream: stream.id, stripes: stripes, completed: isGPUWorking) {
            case .nothing: break
            case .presented: readiness.presented(stream.id)
            case .retry(let delay): retries.append((now + delay, stream.id))
            }
        }

        /// Lets time pass on a still screen.
        mutating func wait(_ seconds: Double) {
            let end = now + seconds
            while let next = retries.first, next.at <= end {
                retries.removeFirst()
                now = next.at
                if canvas.retry(stream: next.stream) { draw() }
            }
            now = end
        }
    }

    private func twoStripes() throws -> VideoStream { try stream(640, 480, stripes: [[0, 240], [240, 240]]) }

    @Test(arguments: [0, 1]) func anIncompleteFirstDrawIsNotAPictureAndRecovers(stripes: Int) throws {
        var screen = Screen()
        let stream = try twoStripes()
        screen.texture = { $0 < stripes }
        screen.begin(stream)
        #expect(screen.retries.isEmpty, "nothing to draw yet")
        screen.frame(of: stream)
        #expect(!screen.readiness.takesInput && !screen.readiness.hasPicture)
        #expect(screen.retries.count == 1)

        // The screen is still: no other frame comes.
        screen.texture = { _ in true }
        screen.wait(0.05)
        #expect(!screen.readiness.takesInput && screen.draws == 1, "not before its time")
        screen.wait(0.1)
        #expect(screen.readiness.takesInput && screen.draws == 2)
        #expect(screen.retries.isEmpty)
    }

    @Test func aWholeFirstDrawNeedsNoRetry() throws {
        var screen = Screen()
        let stream = try twoStripes()
        screen.begin(stream)
        screen.frame(of: stream)
        #expect(screen.readiness.takesInput && screen.retries.isEmpty)
    }

    @Test func aFirstDrawTheGPUGaveUpOnIsTriedAgain() throws {
        var screen = Screen()
        let stream = try twoStripes()
        screen.isGPUWorking = false
        screen.begin(stream)
        screen.frame(of: stream)
        #expect(!screen.readiness.takesInput && screen.retries.count == 1)
        screen.isGPUWorking = true
        screen.wait(0.1)
        #expect(screen.readiness.takesInput)
    }

    @Test func failuresThatGoOnAreRetriedAtASteadyPace() throws {
        var screen = Screen()
        let stream = try twoStripes()
        screen.texture = { _ in false }
        screen.begin(stream)
        // Many draws fail at once, as when frames keep coming.
        for _ in 0..<20 { screen.frame(of: stream) }
        #expect(screen.retries.count == 1, "one is enough")
        screen.draws = 0
        screen.wait(2.05)
        #expect((19...20).contains(screen.draws) && screen.retries.count == 1)
    }

    @Test func retriesStopWhenThePictureIsThere() throws {
        var screen = Screen()
        let stream = try twoStripes()
        screen.texture = { $0 == 0 }
        screen.begin(stream)
        screen.frame(of: stream)
        // A new frame gets there before the retry.
        screen.texture = { _ in true }
        screen.frame(of: stream)
        #expect(screen.readiness.takesInput)
        screen.wait(1)
        #expect(screen.draws == 2 && screen.retries.isEmpty)
    }

    @Test func aNewStreamHasItsOwnRetries() throws {
        var screen = Screen()
        let old = try twoStripes(), new = try twoStripes()
        screen.texture = { _ in false }
        screen.begin(old)
        screen.frame(of: old)
        screen.begin(new)
        // The old one's last draw comes in late, whole or not.
        screen.finish(old, stripes: 2)
        screen.finish(old, stripes: 1)
        #expect(!screen.readiness.takesInput && screen.retries.map(\.stream) == [old.id])
        screen.wait(1)
        #expect(screen.draws == 1 && screen.retries.isEmpty, "the old one's retry does nothing")

        screen.frame(of: new)
        #expect(!screen.readiness.takesInput && screen.retries.map(\.stream) == [new.id])
        screen.texture = { _ in true }
        screen.wait(0.1)
        #expect(screen.readiness.takesInput)
    }

    @Test func retriesStopWhenTheStreamEnds() throws {
        var screen = Screen()
        let stream = try twoStripes()
        screen.texture = { _ in false }
        screen.begin(stream)
        screen.frame(of: stream)
        screen.canvas.end(stream: stream.id)
        screen.wait(1)
        #expect(screen.draws == 1 && screen.retries.isEmpty)
        // News of an older stream's end doesn't stop the current one.
        let next = try twoStripes()
        screen.begin(next)
        screen.canvas.end(stream: stream.id)
        screen.frame(of: next)
        #expect(screen.retries.count == 1)
    }

    @Test func drawsAfterTheFirstPictureChangeNothing() throws {
        var screen = Screen()
        let stream = try twoStripes()
        screen.begin(stream)
        screen.frame(of: stream)
        let ready = screen.readiness
        screen.texture = { _ in false }
        screen.frame(of: stream)
        screen.isGPUWorking = false
        screen.frame(of: stream)
        #expect(screen.readiness == ready && screen.retries.isEmpty)
        #expect(screen.canvas.picture == [0, 1])
    }
}

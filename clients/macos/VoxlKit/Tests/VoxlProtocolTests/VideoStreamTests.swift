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
        let news = [old, new, new].map { canvas.presented(stream: $0.id) }
        #expect(news == [false, true, false], "only the first picture is news")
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
}

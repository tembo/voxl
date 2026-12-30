#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation
import Testing
@testable import VoxlProtocol

@Suite struct PointerCaptureTests {
    private func hello(relativePointer: Bool = true, readOnly: Bool = false) -> Hello? {
        let text = #"{"t":"hello","w":640,"h":480,"readOnly":\#(readOnly),"relativePointer":\#(relativePointer)}"#
        guard case .hello(let h)? = ServerMessage.parse(text: text) else { return nil }
        return h
    }

    @Test func everyGuardIsNeeded() {
        func allowed(_ h: Hello?, input: Bool = true, key: Bool = true, focus: Bool = true) -> Bool {
            PointerCapture.isAllowed(hello: h, acceptsInput: input, isKeyWindow: key, isFocused: focus)
        }
        #expect(allowed(hello()))
        #expect(!allowed(nil))
        #expect(!allowed(hello(relativePointer: false)))
        #expect(!allowed(hello(readOnly: true)))
        #expect(!allowed(hello(), input: false))
        #expect(!allowed(hello(), key: false))
        #expect(!allowed(hello(), focus: false))
    }

    // A 1440×900 first screen, with a larger one to its left and higher up.
    private let first = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let left = CGRect(x: -1920, y: 200, width: 1920, height: 1080)

    private func start(_ pointer: CGPoint, _ picture: CGRect) -> PointerCapture.Start? {
        PointerCapture.start(pointer: pointer, picture: picture, screens: [first, left], firstScreenHeight: 900)
    }

    @Test func aPointerOverThePictureStays() {
        #expect(start(CGPoint(x: 101, y: 101), CGRect(x: 100, y: 100, width: 400, height: 300)) == .here)
    }

    @Test func aPointerOnTheMenuMovesToTheMiddle() {
        let menuItem = CGPoint(x: 200, y: 860)
        #expect(start(menuItem, CGRect(x: 100, y: 100, width: 400, height: 300)) == .moving(to: CGPoint(x: 300, y: 650)))
        // On the other screen, above the first one's top edge.
        #expect(start(menuItem, CGRect(x: -1000, y: 900, width: 400, height: 300)) == .moving(to: CGPoint(x: -800, y: -150)))
    }

    @Test func thePointerOnlyGoesWhereThePictureShows() {
        let menuItem = CGPoint(x: 200, y: 860)
        // Half of it below the screen.
        #expect(start(menuItem, CGRect(x: 100, y: -200, width: 400, height: 400)) == .moving(to: CGPoint(x: 300, y: 800)))
        // Across both screens, most of it on the left one.
        #expect(start(menuItem, CGRect(x: -300, y: 300, width: 400, height: 200)) == .moving(to: CGPoint(x: -150, y: 500)))
        #expect(start(menuItem, CGRect(x: 100, y: -500, width: 400, height: 400)) == nil)
    }

    @Test func aFailureLeavesThePointerFreeAndInPlace() {
        var calls: [String] = []
        func begin(_ start: PointerCapture.Start, associates: Bool = true, warps: Bool = true) -> Bool {
            calls = []
            return PointerCapture.begin(
                start, associate: { calls.append($0 ? "free" : "hold"); return associates },
                warp: { _ in calls.append("move"); return warps })
        }
        let elsewhere = PointerCapture.Start.moving(to: CGPoint(x: 1, y: 2))
        #expect(begin(.here) && calls == ["hold"])
        #expect(begin(elsewhere) && calls == ["hold", "move"])
        #expect(!begin(elsewhere, associates: false) && calls == ["hold"])
        #expect(!begin(elsewhere, warps: false) && calls == ["hold", "move", "free"])
    }

    @Test func movingThePointerIsNotMotion() {
        var free = PointerCapture.Motion()
        let forwardsFirst = free.forwards(eventAt: 1)
        #expect(forwardsFirst)
        var moved = PointerCapture.Motion(movedAt: 10)
        let forwarded = [9.9, 10.1, 10.2, 10.3].map { moved.forwards(eventAt: $0) }
        #expect(forwarded == [false, false, true, true])
    }
}

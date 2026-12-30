import Testing
@testable import VoxlProtocol

@Suite struct HeldInputTests {
    /// What's sent for a series of events.
    private func sent(_ events: (inout HeldInput) -> [Command?]) -> [Command?] {
        var held = HeldInput()
        return events(&held)
    }

    @Test func onlyAViewHoldingSomethingLetsGo() {
        // Release-all is for the whole machine: it would end another viewer's drag.
        #expect(sent { [$0.releaseAll()] } == [nil])
        #expect(sent { [$0.press(0, as: 0x61), $0.releaseAll(), $0.releaseAll()] }
            == [.key(0x61, down: true), .releaseAll, nil])
        // The button comes up after the view let go of it.
        #expect(sent { [$0.button(1, down: true), $0.releaseAll(), $0.button(1, down: false)] }
            == [.button(1, down: true), .releaseAll, nil])
    }

    @Test func nothingIsLeftToReleaseAfterKeysAndButtonsComeUp() {
        #expect(sent { [$0.press(0, as: 0x61), $0.press(0, as: 0x61), $0.release(0), $0.release(0), $0.releaseAll()] }
            == [.key(0x61, down: true), nil, .key(0x61, down: false), nil, nil])
        #expect(sent { [$0.button(3, down: true), $0.button(3, down: false), $0.releaseAll()] }
            == [.button(3, down: true), .button(3, down: false), nil])
        // One of two is still down.
        #expect(sent { [$0.press(0, as: 0x61), $0.button(3, down: true), $0.release(0), $0.releaseAll()] }.last
            == .releaseAll)
    }
}

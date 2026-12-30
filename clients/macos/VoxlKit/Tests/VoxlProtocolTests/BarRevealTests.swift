import Testing
@testable import VoxlProtocol

@Suite struct BarRevealTests {
    private static let bar = 64.0

    /// Moves the pointer through (time, depth) steps.
    private func reveal(_ steps: [(Double, Double?)], isHeld: Bool = false, from start: BarReveal = BarReveal()) -> BarReveal {
        steps.reduce(into: start) { $0.update(depth: $1.1, bar: Self.bar, isHeld: isHeld, at: $1.0) }
    }

    @Test func showsOnceThePointerRestsOnTheEdge() {
        #expect(!reveal([(0, 0), (0.3, 0)]).isShown)
        #expect(reveal([(0, 0), (0.3, 1), (0.5, 0)]).isShown)
        // A menu bar beside a camera housing is above the window.
        #expect(reveal([(0, -20), (0.5, -20)]).isShown)
    }

    @Test func theRemotesOwnTopBarDoesNotShowIt() {
        #expect(!reveal([(0, 5), (5, 5)]).isShown)
        #expect(!reveal([(0, 0), (0.3, 5), (0.5, 0), (0.8, 0)]).isShown, "each visit to the edge counts by itself")
    }

    @Test func clickingOrDraggingToTheEdgeIsForTheRemoteUntilThePointerLeaves() {
        let clicked = reveal([(0.1, 0)], isHeld: true)
        let after = reveal([(0.2, 0), (5, 0)], from: clicked)
        #expect(!after.isShown && after.isSettled)
        #expect(reveal([(6, 30), (7, 0), (7.5, 0)], from: after).isShown)
    }

    @Test func hidesOnceThePointerHasLeft() {
        var shown = BarReveal()
        shown.show()
        #expect(reveal([(0, 0), (1, 30), (9, 64)], from: shown).isShown)
        #expect(reveal([(0, 65), (0.1, 60), (0.3, 65), (0.4, 65)], from: shown).isShown, "it slipped off and came back")
        #expect(!reveal([(0, 65), (0.3, 65)], from: shown).isShown)
        #expect(!reveal([(0, nil), (0.3, nil)], from: shown).isShown, "to another display")
        #expect(reveal([(0, 300), (9, 300)], isHeld: true, from: shown).isShown, "in a menu, or dragging a tab")
    }

    @Test func theBarSitsBelowTheMenuBar() {
        #expect(BarReveal.menuBarOverlap(windowTop: 900, screenTop: 900, menuBar: 24) == 24)
        // Below a camera housing, or a menu bar that never hides.
        #expect(BarReveal.menuBarOverlap(windowTop: 944, screenTop: 982, menuBar: 38) == 0)
        #expect(BarReveal.menuBarOverlap(windowTop: 1876, screenTop: 1900, menuBar: 24) == 0, "a display above another")
    }
}

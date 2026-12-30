import Foundation
import Testing
@testable import VoxlKit

/// Which machines are tabs in the main window and which have a window of their own.
@Suite struct LibraryTests {
    private let ids = (0..<4).map { _ in UUID() }

    private func library(selected: Int = 0) -> Library {
        var library = Library()
        library.machines = ids.map { Machine(id: $0, name: "m", url: URL(string: "http://127.0.0.1")!) }
        library.tabs = ids
        library.selected = ids[selected]
        return library
    }

    @Test func expandingLeavesTheMainWindowWithTheTabBeside() {
        var l = library(selected: 1)
        l.expand(ids[1])
        #expect(l.shown == [ids[0], ids[2], ids[3]] && l.selected == ids[2])
        l.expand(ids[3])
        #expect(l.selected == ids[2], "it wasn't the selected one")
        l.expand(ids[2])
        #expect(l.shown == [ids[0]] && l.selected == ids[0], "the last tab's neighbour is to the left")
        l.expand(ids[2])
        #expect(l.expanded == [ids[1], ids[3], ids[2]], "only once")
    }

    @Test func puttingBackRestoresTheOldPlaceAndLeavesTheSelection() {
        var l = library()
        for i in [1, 2] { l.expand(ids[i]) }
        l.putBack(ids[2])
        #expect(l.shown == [ids[0], ids[2], ids[3]] && l.selected == ids[0])
        l.putBack(ids[1])
        #expect(l.shown == ids && l.expanded.isEmpty && l.selected == ids[0])
    }

    @Test func theOnlyTabLeavesNothingSelectedUntilItIsBack() {
        var l = library()
        for id in ids { l.expand(id) }
        #expect(l.shown.isEmpty && l.selected == nil && l.tabs == ids)
        l.putBack(ids[2])
        #expect(l.shown == [ids[2]] && l.selected == ids[2])
    }

    @Test func movingTabsKeepsTheExpandedOnesPlace() {
        var l = library()
        l.expand(ids[1])
        l.moveTab(ids[0], to: 2)
        #expect(l.shown == [ids[2], ids[3], ids[0]])
        l.putBack(ids[1])
        #expect(l.shown == [ids[2], ids[1], ids[3], ids[0]])
        l.moveTab(ids[0], to: 9)
        #expect(l.shown.last == ids[0])
    }

    @Test func closingOrRemovingAnExpandedMachineLeavesTheTabsAlone() throws {
        var l = library()
        l.expand(ids[1])
        l.close(ids[1])
        #expect(l.tabs == [ids[0], ids[2], ids[3]] && l.expanded.isEmpty && l.selected == ids[0])
        l.putBack(ids[1])
        #expect(!l.tabs.contains(ids[1]), "a window that closes after that brings nothing back")
        l.close(ids[0])
        #expect(l.selected == ids[2])
    }

    @Test func expandedMachinesAreTabsAfterQuitting() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "voxl-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        var l = library()
        l.expand(ids[0])
        try MachineStore(directory: dir).save(l)
        let restored = MachineStore(directory: dir).load()
        #expect(restored.shown == ids && restored.expanded.isEmpty && restored.selected == ids[1])
    }
}

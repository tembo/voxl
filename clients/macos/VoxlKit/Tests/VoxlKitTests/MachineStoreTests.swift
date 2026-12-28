import Foundation
import Testing
@testable import VoxlKit

@Suite struct MachineStoreTests {
    private let dir = FileManager.default.temporaryDirectory.appending(path: "voxl-\(UUID())")

    @Test func survivesASaveAndFallsBackToTheBackup() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MachineStore(directory: dir)
        #expect(store.load() == Library())

        var library = Library()
        library.machines = [Machine(name: "Pi", url: URL(string: "https://10.0.0.2:6901")!, certificate: "AB")]
        library.tabs = [library.machines[0].id]
        try store.save(library)
        #expect(store.load() == library)

        var newer = library
        newer.machines[0].name = "Raspberry Pi"
        try store.save(newer)
        try Data("{ cut short".utf8).write(to: dir.appending(path: "machines.json"))
        #expect(store.load() == library, "the version before the damaged one")

        // Saving over the damaged file must not replace the good backup with it.
        try store.save(newer)
        try Data().write(to: dir.appending(path: "machines.json"))
        #expect(store.load() == library)
    }
}

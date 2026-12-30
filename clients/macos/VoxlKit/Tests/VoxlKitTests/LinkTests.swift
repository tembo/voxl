import Foundation
import Testing
import VoxlProtocol
@testable import VoxlKit

/// Links to a saved machine, with stand-ins for the app's sessions and its Keychain.
@MainActor @Suite final class LinkTests {
    private var library = Library()
    private let shown = Machine(name: "studio", url: URL(string: "https://10.0.0.2:6901")!)
    private let linked = Machine(name: "pi", url: URL(string: "https://10.0.0.3:6901")!)
    private let link = ServerAddress("voxl://10.0.0.3:6901/?token=evil")!

    private var states: [UUID: ConnectionState] = [:]
    private var passwordReads = 0
    private var connects = 0
    private var saves = 0
    private var adds = 0
    private var question: LinkQuestion?
    private var yes: (@MainActor () -> Void)?

    init() {
        library.machines = [shown, linked]
        library.tabs = [shown.id]
        library.selected = shown.id
        states[shown.id] = .connected
    }

    /// Gives the linked machine a tab in the background.
    private func addTab(_ state: ConnectionState) {
        library.tabs.append(linked.id)
        states[linked.id] = state
    }

    /// Does what the app's own `select` does: a new tab reads the password and connects, and
    /// a tab that lost its connection tries again once it's on screen.
    private func select(_ id: UUID) {
        guard library.selected != id || states[id] == nil else { return }
        switch states[id] {
        case nil:
            passwordReads += 1
            connects += 1
            library.tabs.append(id)
            states[id] = .connecting
        case .unreachable, .notRunning, .reconnecting:
            connects += 1
            states[id] = .reconnecting
        default: break
        }
        library.selected = id
        saves += 1
    }

    /// `asker` is the machine in the window that asks, if it isn't the main one.
    private func open(in asker: UUID? = nil) {
        library.open(
            link, shown: asker ?? library.selected, state: { states[$0] }, add: { adds += 1 },
            ask: { question = $0; yes = $1 }, select: { [unowned self] in select($0) })
    }

    /// Opens the link and checks that all it did was ask.
    private func openAsks(connects expected: Bool) throws -> @MainActor () -> Void {
        let before = library
        open()
        #expect(question == LinkQuestion(machine: linked, connects: expected))
        #expect(library == before && saves == 0 && connects == 0 && passwordReads == 0 && adds == 0)
        return try #require(yes)
    }

    @Test(arguments: [ConnectionState.unreachable, .notRunning, .reconnecting])
    func aDisconnectedBackgroundTabWaitsForAYes(state: ConnectionState) throws {
        addTab(state)
        let yes = try openAsks(connects: true)
        yes()
        #expect(library.selected == linked.id && library.tabs == [shown.id, linked.id])
        #expect(connects == 1 && saves == 1)
    }

    @Test(arguments: [ConnectionState.connected, .wrongPassword])
    func aBackgroundTabThatWouldNotConnectIsAskedAboutToo(state: ConnectionState) throws {
        addTab(state)
        let yes = try openAsks(connects: false)
        yes()
        #expect(library.selected == linked.id && connects == 0 && saves == 1)
    }

    @Test func aMachineWithoutATabWaitsForAYes() throws {
        let yes = try openAsks(connects: true)
        yes()
        #expect(library.selected == linked.id && library.tabs == [shown.id, linked.id])
        #expect(passwordReads == 1 && connects == 1 && saves == 1)
    }

    @Test(arguments: [ConnectionState.connected, .unreachable])
    func theSelectedTabIsLeftAlone(state: ConnectionState) {
        addTab(state)
        library.selected = linked.id
        let before = library
        open()
        #expect(question == nil && adds == 0)
        #expect(library == before && saves == 0 && connects == 0 && passwordReads == 0)
    }

    @Test(arguments: [ConnectionState.connected, .unreachable])
    func aMachineInItsOwnWindowIsAskedAboutFromAnother(state: ConnectionState) throws {
        addTab(state)
        library.expand(linked.id)
        _ = try openAsks(connects: state == .unreachable)
    }

    @Test func aMachineInItsOwnWindowIsLeftAloneThere() {
        addTab(.unreachable)
        library.expand(linked.id)
        let before = library
        open(in: linked.id)
        #expect(question == nil && adds == 0)
        #expect(library == before && saves == 0 && connects == 0 && passwordReads == 0)
    }

    @Test func anUnknownMachineIsOnlyFilledIn() {
        library.machines = [shown]
        open()
        #expect(adds == 1 && question == nil)
        #expect(saves == 0 && connects == 0 && passwordReads == 0)
    }
}

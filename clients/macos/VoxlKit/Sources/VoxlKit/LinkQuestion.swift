import Foundation
import VoxlProtocol

/// What to ask before a link shows a saved machine.
public struct LinkQuestion: Equatable, Sendable {
    public let machine: Machine
    /// Showing it signs in with the saved password: it has no tab yet, or its tab isn't
    /// connected and tries again once it's on screen.
    public let connects: Bool
}

extension Library {
    /// Handles a `voxl://` link. Any web page can open one, so a saved machine is only
    /// selected after a yes, unless it's the one on screen already.
    /// - Parameters:
    ///   - shown: the machine in the window that asks.
    ///   - state: the connection of a machine's tab, nil if it has none.
    ///   - add: fills in the add sheet for a machine that isn't saved.
    ///   - ask: asks the user, and calls the closure it's given if the answer is yes.
    ///   - select: shows the machine, connecting it if needed.
    @MainActor public func open(
        _ link: ServerAddress, shown: UUID?, state: (UUID) -> ConnectionState?, add: () -> Void,
        ask: (LinkQuestion, _ yes: @escaping @MainActor () -> Void) -> Void,
        select: @escaping @MainActor (UUID) -> Void
    ) {
        guard let machine = machines.first(where: { link.matches($0.url) }) else { return add() }
        let state = state(machine.id)
        if shown == machine.id, state != nil { return }
        let connects = state.map { $0 != .connected && !$0.needsUser } ?? true
        ask(LinkQuestion(machine: machine, connects: connects)) { select(machine.id) }
    }
}

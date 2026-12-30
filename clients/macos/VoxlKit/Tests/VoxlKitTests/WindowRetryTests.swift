import Foundation
import Testing
import VoxlProtocol
@testable import VoxlKit

/// A link that brings up a hidden window whose selected tab has a real connection to a
/// stand-in server. The machines a link can add or show are counted, not contacted.
@MainActor @Suite final class WindowRetryTests {
    enum Target: CaseIterable { case saved, unsaved, selected }

    private let delay = Duration.milliseconds(500)
    private var library = Library()
    private var linked = Machine(name: "pi", url: URL(string: "https://10.0.0.3:6901")!)
    private var passwordReads = 0
    private var saves = 0
    private var adds = 0
    private var yes: (@MainActor () -> Void)?

    private let window: WindowRetry
    private let server: MachineConnectionTests.Server
    private var selected: MachineConnection!
    private var state = ConnectionState.disconnected

    init() async throws {
        window = WindowRetry(delay: delay, linkTime: .seconds(1))
        server = try MachineConnectionTests.Server(hello: nil)
    }

    /// Hidden window, with the selected machine's tab connected or given up on. A Mac in the
    /// background isn't tried again on its own, so any new attempt is the window's doing.
    private func start(connected: Bool = false) async throws {
        var machine = try await server.machine()
        machine.os = "macos"
        await select(machine, .password("synthetic"), timeout: .milliseconds(connected ? 30_000 : 200))
        if connected {
            try await wait { server.connections == 1 }
            server.send(#"{"t":"hello","w":640,"h":480}"#)
            try await wait { state == .connected }
        } else {
            try await wait { state == .unreachable || state == .notRunning }
        }
        #expect(server.connections == 1)
    }

    /// Makes it the selected machine, whose tab connects.
    private func select(_ machine: Machine, _ credential: Credential, timeout: Duration) async {
        library.machines = [machine, linked]
        library.tabs = [machine.id]
        library.selected = machine.id
        let connection = MachineConnection(
            machine: machine, credential: credential, timeout: timeout, onStream: { _ in }, onFrame: { _, _ in })
        selected = connection
        Task { [weak self] in
            for await case .state(let new) in connection.events { self?.state = new }
        }
        await connection.start()
    }

    private func wait(for condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("nothing happened")
    }

    /// What the window does when macOS shows or hides it.
    private func setVisible(_ on: Bool) async {
        let appeared = window.update(isVisible: on) { [selected] in Task { await selected!.retryIfLost() } }
        await selected.setVideo(on, retries: !appeared)
    }

    private func openLink(to target: Target = .saved) {
        let url = switch target {
        case .saved: linked.url
        case .unsaved: URL(string: "https://10.0.0.4:6901")!
        case .selected: library.machines[0].url
        }
        window.linkOpened()
        library.open(
            ServerAddress(url.absoluteString)!, shown: library.selected, state: { [state, library] in library.tabs.contains($0) ? state : nil },
            add: { adds += 1 }, ask: { yes = $1 },
            select: { [unowned self] in
                passwordReads += 1
                saves += 1
                library.selected = $0
            })
    }

    /// Long enough for a retry to reach the server.
    private func expectNoAttempt() async throws {
        try await Task.sleep(for: delay * 2)
        #expect(server.connections == 1 && passwordReads == 0 && saves == 0)
    }

    @Test(.timeLimit(.minutes(1)), arguments: Target.allCases, [true, false])
    func aLinkThatShowsTheWindowDoesNotRetry(target: Target, linkFirst: Bool) async throws {
        try await start()
        if linkFirst { openLink(to: target) }
        await setVisible(true)
        if !linkFirst {
            try await Task.sleep(for: .milliseconds(20))
            openLink(to: target)
        }
        try await expectNoAttempt()
        #expect(adds == (target == .unsaved ? 1 : 0))
        #expect((yes != nil) == (target == .saved))

        // Cancelled. Hiding the window and showing it again is the user's doing.
        yes = nil
        await setVisible(false)
        try await expectNoAttempt()
        await setVisible(true)
        try await wait { server.connections == 2 }
        await selected.stop()
    }

    /// The same with a paired machine that's back by the time the link comes, so a retry would
    /// send its key.
    @Test(.timeLimit(.minutes(1)), arguments: Target.allCases, [true, false])
    func aLinkThatShowsTheWindowDoesNotSendADeviceKey(target: Target, linkFirst: Bool) async throws {
        let identity = try TestIdentity()
        let secret = "voxl_" + String(repeating: "5a", count: 32)
        let key = try #require(DeviceKey(secret, certificate: identity.fingerprint))
        let before = try TLSServer(identity)
        let url = try await before.url()
        before.stop()
        try await Task.sleep(for: .milliseconds(100))
        await select(
            Machine(name: "paired", url: url, certificate: identity.fingerprint, os: "macos"), .deviceKey(key),
            timeout: .seconds(5))
        try await wait { state == .unreachable || state == .notRunning }
        let port = try #require(url.port)
        let paired = try TLSServer(identity, port: .init(integerLiteral: UInt16(port)))
        _ = try await paired.url()

        if linkFirst { openLink(to: target) }
        await setVisible(true)
        if !linkFirst {
            try await Task.sleep(for: .milliseconds(20))
            openLink(to: target)
        }
        try await Task.sleep(for: delay * 2)
        #expect(paired.connections == 0 && passwordReads == 0 && saves == 0)
        #expect((yes != nil) == (target == .saved))

        // Once the user shows the window, it does go out.
        await setVisible(false)
        await setVisible(true)
        try await wait { paired.received.contains { $0.contains("Bearer \(secret)") } }
        await selected.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aYesOnlyConnectsTheLinkedMachine() async throws {
        try await start()
        openLink()
        await setVisible(true)
        try await expectNoAttempt()
        let yes = try #require(yes)
        yes()
        #expect(library.selected == linked.id && passwordReads == 1 && saves == 1)
        await selected.setVideo(false)
        try await Task.sleep(for: delay * 2)
        #expect(server.connections == 1)

        // Selecting the first tab again does what it always did.
        await selected.setVideo(true)
        try await wait { server.connections == 2 }
        await selected.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aConnectedTabGetsItsVideo() async throws {
        try await start(connected: true)
        openLink(to: .selected)
        await setVisible(true)
        try await wait { server.texts.last == Command.video(true).text }
        #expect(server.connections == 1 && state == .connected)
        await selected.stop()
    }

    /// A machine's own window, when a link goes to another one.
    @Test(.timeLimit(.minutes(1))) func aLinkForAnotherWindowOnlyStopsTheRetryForAMoment() async throws {
        try await start()
        window.linkOpened(comesForward: false)
        await setVisible(true)
        try await expectNoAttempt()

        await setVisible(false)
        window.linkOpened(comesForward: false)
        try await Task.sleep(for: .milliseconds(1500))
        await setVisible(true)
        try await wait { server.connections == 2 }
        await selected.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aWindowTheUserShowsRetries() async throws {
        try await start()
        await setVisible(true)
        try await wait { server.connections == 2 }
        await selected.stop()
    }
}

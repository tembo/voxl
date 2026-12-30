import AppKit
import Network
import Synchronization
import Testing
import VoxlKit
@testable import Voxl

/// Launches the app's delegate with two saved tabs, stand-in servers and a fake Keychain, the
/// way macOS does: a link comes before `applicationDidFinishLaunching`.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) final class LaunchTests {
    /// Counts the connections to a free loopback port, and answers none.
    private final class Server: Sendable {
        private let listener: NWListener
        private let sockets = Mutex<[NWConnection]>([])
        var connections: Int { sockets.withLock { $0.count } }

        init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] socket in
                self?.sockets.withLock { $0.append(socket) }
                socket.start(queue: .global())
            }
            listener.start(queue: .global())
        }

        deinit { listener.cancel() }

        func machine(_ name: String) async throws -> Machine {
            while listener.port == nil || listener.port == .any { try await Task.sleep(for: .milliseconds(10)) }
            return Machine(name: name, url: URL(string: "http://127.0.0.1:\(listener.port!)")!)
        }
    }

    private final class Secrets: SecretStore {
        private let ids = Mutex<[UUID]>([])
        var reads: [UUID] { ids.withLock { $0 } }
        func password(for id: UUID) throws -> String? {
            ids.withLock { $0.append(id) }
            return "synthetic"
        }
        func setPassword(_ password: String, for id: UUID) throws {}
    }

    private let directory = FileManager.default.temporaryDirectory.appending(path: "voxl-\(UUID())")
    private let secrets = Secrets()
    private let servers: [Server]
    /// `a` and `b` have tabs and `a` is selected; `c` is only saved.
    private let a, b, c: Machine
    private let model: AppModel
    private let delegate: AppDelegate
    private var window: MainWindow!

    init() async throws {
        servers = [try Server(), try Server(), try Server()]
        (a, b, c) = (
            try await servers[0].machine("a"), try await servers[1].machine("b"), try await servers[2].machine("c"))
        var library = Library()
        library.machines = [a, b, c]
        library.tabs = [a.id, b.id]
        library.selected = a.id
        let store = MachineStore(directory: directory)
        try store.save(library)
        model = AppModel(store: store, secrets: secrets)
        // From here on, there's a file only if the app saves.
        try FileManager.default.removeItem(at: directory)
        delegate = AppDelegate(model: model)
    }

    private var isSaved: Bool { FileManager.default.fileExists(atPath: directory.path) }

    private func launch(_ links: [String]?) {
        let app = NSApplication.shared
        let before = Set(app.windows.map(ObjectIdentifier.init))
        if let links { delegate.application(app, open: links.map { URL(string: $0)! }) }
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        window = app.windows.lazy.compactMap { $0 as? MainWindow }.first { !before.contains(ObjectIdentifier($0)) }
    }

    private func link(to machine: Machine) -> String { "voxl://127.0.0.1:\(machine.url.port!)/?token=evil" }

    private func finish() {
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        for session in model.sessions.values { session.stop() }
        for window in NSApp.windows.compactMap({ $0 as? MainWindow }) { window.orderOut(nil) }
        try? FileManager.default.removeItem(at: directory)
    }

    /// Waits for exactly these machines to be contacted, each with its password read once.
    private func expectContact(with machines: [Machine]) async throws {
        let expected = [a, b, c].map(machines.contains)
        while zip(expected, servers).contains(where: { $0 && $1.connections == 0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Time for any other to follow. It takes a few milliseconds.
        try await Task.sleep(for: .milliseconds(700))
        #expect(servers.map { $0.connections > 0 } == expected)
        #expect(Set(secrets.reads) == Set(machines.map(\.id)) && secrets.reads.count == machines.count)
    }

    /// The tabs are as saved, and nothing was read, contacted or saved.
    private func expectNothing() async throws {
        try await expectContact(with: [])
        #expect(!isSaved && model.selected?.id == a.id && model.tabs.map(\.id) == [a.id, b.id])
        #expect(model.tabs.allSatisfy { $0.state == .disconnected })
    }

    private func answer(_ response: NSApplication.ModalResponse) throws {
        let sheet = try #require(window.attachedSheet)
        window.endSheet(sheet, returnCode: response)
    }

    @Test func aLinkToAnotherTabConnectsOnlyThatOneAfterAYes() async throws {
        launch([link(to: b)])
        defer { finish() }
        try await expectNothing()
        try answer(.alertFirstButtonReturn)
        try await expectContact(with: [b])
        #expect(model.selected?.id == b.id && model.tabs.map(\.id) == [a.id, b.id])
    }

    @Test func aLinkToAMachineWithoutATabOpensOneAfterAYes() async throws {
        launch([link(to: c)])
        defer { finish() }
        try await expectNothing()
        try answer(.alertFirstButtonReturn)
        try await expectContact(with: [c])
        #expect(model.selected?.id == c.id && model.tabs.map(\.id) == [a.id, b.id, c.id])
    }

    enum Action: CaseIterable { case selectAgain, selectOther, reconnect }

    @Test(arguments: Action.allCases) func afterCancelATabConnectsWhenItIsChosen(action: Action) async throws {
        launch([link(to: b)])
        defer { finish() }
        try answer(.alertSecondButtonReturn)
        try await expectNothing()
        switch action {
        case .selectAgain: model.select(a.id)
        case .selectOther: model.select(b.id)
        case .reconnect: model.selected?.retry()
        }
        try await expectContact(with: [action == .selectOther ? b : a])
    }

    @Test func aLinkToTheSelectedTabOnlyShowsIt() async throws {
        launch([link(to: a)])
        defer { finish() }
        try await expectNothing()
        #expect(window.attachedSheet == nil)
    }

    @Test func aLinkToAnUnknownMachineOnlyOpensTheAddSheet() async throws {
        launch(["voxl://127.0.0.1:9/?token=evil"])
        defer { finish() }
        try await expectNothing()
        #expect(window.attachedSheet != nil)
    }

    @Test(arguments: [["voxl://"], []]) func aMalformedLinkLeavesTheTabsWaiting(links: [String]) async throws {
        launch(links)
        defer { finish() }
        try await expectNothing()
        #expect(window.attachedSheet == nil)
        model.select(a.id)
        try await expectContact(with: [a])
    }

    /// Launched by a link, with `b` in a window of its own that never connected.
    private func launchExpanded() async throws -> MainWindow {
        launch(["voxl://"])
        model.expand(b.id)
        while true {
            if let own = NSApp.windows.lazy.compactMap({ $0 as? MainWindow }).first(where: { $0.session?.id == self.b.id }) {
                return own
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func aLinkToAMachineInItsOwnWindowConnectsItThereAfterAYes() async throws {
        let own = try await launchExpanded()
        defer { finish() }
        own.orderOut(nil)
        delegate.application(NSApp, open: [URL(string: link(to: b))!])
        try await expectContact(with: [])
        try answer(.alertFirstButtonReturn)
        try await expectContact(with: [b])
        #expect(own.isVisible && own.session?.id == b.id && model.selected?.id == a.id)
        #expect(model.expanded.map(\.id) == [b.id])
    }

    @Test func withTheMainWindowClosedTheMachinesOwnWindowAsks() async throws {
        let own = try await launchExpanded()
        defer { finish() }
        window.orderOut(nil)
        delegate.application(NSApp, open: [URL(string: link(to: b))!])
        #expect(own.attachedSheet == nil)
        delegate.application(NSApp, open: [URL(string: link(to: a))!])
        try await expectContact(with: [])
        let sheet = try #require(own.attachedSheet)
        #expect(!window.isVisible)
        own.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await expectContact(with: [a])
        #expect(window.isVisible && model.selected?.id == a.id)
    }

    @Test func aMachineInItsOwnWindowCanConnectForTheFirstTime() async throws {
        let own = try await launchExpanded()
        defer { finish() }
        try await expectContact(with: [])
        #expect(own.session?.state == .disconnected)
        own.session?.retry()
        try await expectContact(with: [b])
    }

    @Test func anOrdinaryLaunchConnectsEveryTab() async throws {
        launch(nil)
        defer { finish() }
        try await expectContact(with: [a, b])
        #expect(model.selected?.id == a.id && window.attachedSheet == nil)
    }
}

import AppKit
import Network
import Synchronization
import Testing
@testable import VoxlKit
import VoxlProtocol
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
            return Machine(name: name, url: URL(string: "https://127.0.0.1:\(listener.port!)")!)
        }
    }

    private final class Secrets: SecretStore {
        private let ids = Mutex<[UUID]>([])
        var reads: [UUID] { ids.withLock { $0 } }
        /// What every machine has.
        let credential = Mutex(Credential.password("synthetic"))
        func credential(for id: UUID) throws -> Credential? {
            ids.withLock { $0.append(id) }
            return credential.withLock { $0 }
        }
        func setCredential(_ credential: Credential, for id: UUID) throws {}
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

    private static let key = DeviceKey(
        "voxl_" + String(repeating: "5a", count: 32), certificate: Array(repeating: "07", count: 32).joined(separator: ":"))!

    /// Gives the machines a device key instead of a password.
    private func pairAll(_ paired: Bool) {
        if paired { secrets.credential.withLock { $0 = .deviceKey(Self.key) } }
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
        for tab in model.tabs { tab.stop() }
        window.orderOut(nil)
        try? FileManager.default.removeItem(at: directory)
    }

    /// Waits for exactly these machines to be contacted, each with its password or key read once,
    /// unless the app was just given it.
    private func expectContact(with machines: [Machine], reads: Bool = true) async throws {
        let expected = [a, b, c].map(machines.contains)
        while zip(expected, servers).contains(where: { $0 && $1.connections == 0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Time for any other to follow. It takes a few milliseconds.
        try await Task.sleep(for: .milliseconds(700))
        #expect(servers.map { $0.connections > 0 } == expected)
        let read = reads ? machines : []
        #expect(Set(secrets.reads) == Set(read.map(\.id)) && secrets.reads.count == read.count)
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

    @Test(arguments: [false, true]) func aLinkToAnotherTabConnectsOnlyThatOneAfterAYes(paired: Bool) async throws {
        pairAll(paired)
        launch([link(to: b)])
        defer { finish() }
        try await expectNothing()
        try answer(.alertFirstButtonReturn)
        try await expectContact(with: [b])
        #expect(model.selected?.id == b.id && model.tabs.map(\.id) == [a.id, b.id])
    }

    @Test(arguments: [false, true]) func aLinkToAMachineWithoutATabOpensOneAfterAYes(paired: Bool) async throws {
        pairAll(paired)
        launch([link(to: c)])
        defer { finish() }
        try await expectNothing()
        try answer(.alertFirstButtonReturn)
        try await expectContact(with: [c])
        #expect(model.selected?.id == c.id && model.tabs.map(\.id) == [a.id, b.id, c.id])
    }

    enum Action: CaseIterable { case selectAgain, selectOther, reconnect }

    @Test(arguments: Action.allCases, [false, true])
    func afterCancelATabConnectsWhenItIsChosen(action: Action, paired: Bool) async throws {
        pairAll(paired)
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

    /// Pairing with a waiting tab's machine, as "Pair Again…" does or from its address.
    @Test(arguments: [true, false], [true, false])
    func pairingConnectsAWaitingTabOnlyAfterDone(again: Bool, isDone: Bool) async throws {
        launch([link(to: a)])
        defer { finish() }
        let pairing = Pairing(
            .init(address: try #require(ServerAddress(b.url.absoluteString)), name: "b", existing: again ? b.id : nil),
            device: "Mac", locate: { [b] _ in b.url }, client: { PairingClient(machine: $0, name: $1, send: Self.pairs) },
            save: model.save, onClose: { [model] in if let id = $0 { model.select(id) } })
        pairing.start()
        while pairing.step != .askUser { try await Task.sleep(for: .milliseconds(10)) }
        try await expectNothing()

        guard isDone else {
            pairing.cancel()
            pairing.cancel()
            return try await expectNothing()
        }
        pairing.done()
        try await expectContact(with: [b], reads: false)
        #expect(model.selected?.id == b.id && model.tabs.map(\.id) == [a.id, b.id])
        #expect(model.sessions[b.id]?.credential == .deviceKey(Self.key) && model.sessions[a.id]?.state == .disconnected)
    }

    /// A machine whose user types the code at once.
    @Sendable private nonisolated static func pairs(_ request: PinnedRequest, _: Duration) -> PinnedRequest.Reply {
        let body = switch request.url.lastPathComponent {
        case "start": #"{"pairing":"p","nonce":"\#(String(repeating: "40", count: 32))"}"#
        case "reveal": #"{"status":"waiting"}"#
        case "result": #"{"status":"approved","key":"voxl_\#(String(repeating: "5a", count: 32))"}"#
        default: #"{"status":"paired"}"#
        }
        return .init(status: 200, body: Data(body.utf8), certificate: Data(repeating: 7, count: 32))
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

    @Test func anOrdinaryLaunchConnectsEveryTab() async throws {
        launch(nil)
        defer { finish() }
        try await expectContact(with: [a, b])
        #expect(model.selected?.id == a.id && window.attachedSheet == nil)
    }
}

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
        private let closed = Mutex(0)
        var connections: Int { sockets.withLock { $0.count } }
        /// Connections the app hasn't closed.
        var open: Int { connections - closed.withLock { $0 } }

        init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] socket in
                self?.sockets.withLock { $0.append(socket) }
                self?.waitForEnd(of: socket)
                socket.start(queue: .global())
            }
            listener.start(queue: .global())
        }

        deinit { listener.cancel() }

        private func waitForEnd(of socket: NWConnection) {
            socket.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { [weak self] _, _, isComplete, error in
                if isComplete || error != nil { self?.closed.withLock { $0 += 1 } } else { self?.waitForEnd(of: socket) }
            }
        }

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
        let writes = Mutex<[UUID]>([])
        func credential(for id: UUID) throws -> Credential? {
            ids.withLock { $0.append(id) }
            return credential.withLock { $0 }
        }
        func setCredential(_ credential: Credential, for id: UUID) throws { writes.withLock { $0.append(id) } }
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
        for session in model.sessions.values { session.stop() }
        for window in NSApp.windows.compactMap({ $0 as? MainWindow }) { window.orderOut(nil) }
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
        let pairing = try await pair(b, again: again, in: window)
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

    /// Pairs up to Done, and closes as the sheet of this window does.
    private func pair(_ machine: Machine, again: Bool, in window: MainWindow) async throws -> Pairing {
        let pairing = Pairing(
            .init(
                address: try #require(ServerAddress(machine.url.absoluteString)), name: machine.name,
                existing: again ? machine.id : nil),
            device: "Mac", locate: { _ in machine.url }, client: { PairingClient(machine: $0, name: $1, send: Self.pairs) },
            save: model.save, onClose: { if let id = $0 { window.show(id) } })
        pairing.start()
        while pairing.step != .askUser { try await Task.sleep(for: .milliseconds(10)) }
        return pairing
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

    /// Launched by a link, with `b` in a window of its own that never connected.
    private func launchExpanded() async throws -> MainWindow {
        launch(["voxl://"])
        model.expand(b.id)
        return try await window(of: b)
    }

    /// The machine's own window, once it's there.
    private func window(of machine: Machine) async throws -> MainWindow {
        while true {
            if let own = NSApp.windows.lazy.compactMap({ $0 as? MainWindow }).first(where: { $0.machine == machine.id && $0.session != nil }) {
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

    /// Again from its own window, or from the main one by its address.
    @Test(arguments: [true, false]) func pairingAMachineInItsOwnWindowConnectsItThere(fromItsOwn: Bool) async throws {
        let own = try await launchExpanded()
        defer { finish() }
        let session = own.session
        if !fromItsOwn { own.orderOut(nil) }
        let pairing = try await pair(b, again: fromItsOwn, in: fromItsOwn ? own : window)
        try await expectContact(with: [])
        #expect(own.session?.state == .disconnected)
        pairing.done()
        try await expectContact(with: [b], reads: false)
        #expect(own.isVisible && own.session === session && session?.credential == .deviceKey(Self.key))
        #expect(model.machines.count == 3 && model.expanded.map(\.id) == [b.id] && model.tabs.map(\.id) == [a.id])
        #expect(NSApp.windows.count { ($0 as? MainWindow)?.machine == b.id } == 1)
    }

    /// From the machine's window, and with no tab left in the main one.
    @Test func aNewMachinePairedWhileAnotherIsExpandedGetsATab() async throws {
        let own = try await launchExpanded()
        defer { finish() }
        try model.remove(c.id)
        model.close(a.id)
        window.orderOut(nil)
        try await pair(c, again: false, in: own).done()
        while servers[2].connections == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(servers[0].connections == 0 && servers[1].connections == 0)
        #expect(window.isVisible && model.tabs.map(\.machine.url) == [c.url] && model.selected?.machine.url == c.url)
        #expect(model.expanded.map(\.id) == [b.id] && own.session?.state == .disconnected)
    }

    /// VoiceOver can press the buttons behind the sheet: the close button, or Put Back as Tab.
    @Test(arguments: [true, false]) func aMachinesWindowStaysWhileItsPairingSheetIsOpen(closes: Bool) async throws {
        let own = try await launchExpanded()
        defer { finish() }
        func buttons(in view: NSView) -> [NSButton] { view.subviews.flatMap { [$0 as? NSButton].compactMap(\.self) + buttons(in: $0) } }
        let all = buttons(in: try #require(own.contentView))
        let button = try #require(all.first { closes ? $0.cell?.accessibilitySubrole() == .closeButton : $0 is BarButton })
        // What a press does. Highlighting the button as well would end the tests' run loop.
        func press() { _ = button.sendAction(button.action, to: button.target ?? own) }
        own.edit(b, pairs: true)
        let sheet = try #require(own.attachedSheet)
        press()
        try await Task.sleep(for: .milliseconds(300))
        #expect(own.attachedSheet === sheet && own.session?.id == b.id && model.expanded.map(\.id) == [b.id])

        own.endSheet(sheet, returnCode: .cancel)
        press()
        while !model.expanded.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.machines == [a, b, c] && model.tabs.map(\.id) == [a.id, b.id])
        #expect(secrets.writes.withLock { $0.isEmpty })
    }

    @Test func aPairedMachineStaysSignedInThroughItsOwnWindow() async throws {
        pairAll(true)
        launch(nil)
        defer { finish() }
        try await expectContact(with: [a, b])
        let (session, connections) = (model.sessions[b.id], servers[1].connections)
        model.expand(b.id)
        try await window(of: b).close()
        while !model.expanded.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try await expectContact(with: [a, b])
        #expect(model.sessions[b.id] === session && session?.credential == .deviceKey(Self.key))
        #expect(servers[1].connections == connections && servers[1].open == connections)
    }

    @Test func anOrdinaryLaunchConnectsEveryTab() async throws {
        launch(nil)
        defer { finish() }
        try await expectContact(with: [a, b])
        #expect(model.selected?.id == a.id && window.attachedSheet == nil)
    }
}

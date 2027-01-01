import AppKit
import Network
import Synchronization
import Testing
import VoxlKit
import VoxlProtocol
@testable import Voxl

/// The overview in the app's own windows, with stand-in servers and a fake Keychain.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) final class OverviewTests {
    /// Greets each WebSocket and keeps what it's sent.
    private final class Server: Sendable {
        private struct State {
            var sockets: [NWConnection] = []
            var texts: [String] = []
        }
        private let listener: NWListener
        private let state = Mutex(State())
        var connections: Int { state.withLock { $0.sockets.count } }
        var texts: [String] { state.withLock { $0.texts } }
        /// Keys, buttons, pointer and scrolling, but not letting go of everything.
        var input: [String] { texts.filter { ["k", "b", "m", "sp"].contains($0.split(separator: ",").first.map(String.init)) } }
        var hasVideo: Bool { texts.last { $0.hasPrefix("v,") } == "v,1" }
        var hasSound: Bool { texts.last { $0.hasPrefix("au,") } == "au,1" }

        init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] socket in
                socket.stateUpdateHandler = { [weak self, weak socket] new in
                    guard case .ready = new, let self, let socket else { return }
                    state.withLock { $0.sockets.append(socket) }
                    let text = NWConnection.ContentContext(
                        identifier: "hello", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
                    socket.send(
                        content: Data(#"{"t":"hello","w":640,"h":480,"os":"linux"}"#.utf8), contentContext: text,
                        completion: .idempotent)
                    receive(socket)
                }
                socket.start(queue: .global())
            }
            listener.start(queue: .global())
        }

        deinit { listener.cancel() }

        private func receive(_ socket: NWConnection) {
            socket.receiveMessage { [weak self, weak socket] data, _, _, error in
                guard error == nil, let self, let socket else { return }
                if let data { state.withLock { $0.texts.append(String(decoding: data, as: UTF8.self)) } }
                receive(socket)
            }
        }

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

    /// Tests have no running app to tell a window whether it's covered.
    private final class Window: MainWindow {
        var isCovered = false { didSet { showVideo() } }
        override var occlusionState: NSWindow.OcclusionState { isCovered ? [] : .visible }
    }

    private let directory = FileManager.default.temporaryDirectory.appending(path: "voxl-\(UUID())")
    private let secrets = Secrets()
    private let servers: [Server]
    /// `a` and `b` have tabs and `a` is selected; `c` is only saved.
    private let a, b, c: Machine
    private let model: AppModel
    private var window: Window!

    init() async throws {
        _ = NSApplication.shared
        servers = [try Server(), try Server(), try Server()]
        (a, b, c) = (
            try await servers[0].machine("a"), try await servers[1].machine("b"), try await servers[2].machine("c"))
        var library = Library()
        library.machines = [a, b, c]
        library.tabs = [a.id, b.id]
        library.selected = a.id
        let store = MachineStore(directory: directory)
        try store.save(library)
        let model = AppModel(store: store, secrets: secrets)
        self.model = model
        window = Window(model: model) { [weak self] in
            model.select($0)
            self?.window.overview.leave()
        }
        model.restore()
        window.orderFront(nil)
        // Connecting can be faster than SwiftUI, which puts the views in the window.
        try await until { self.model.tabs.allSatisfy { $0.state == .connected && $0.view.window === self.window } }
    }

    private func finish() {
        for session in model.sessions.values { session.stop() }
        window.orderOut(nil)
        try? FileManager.default.removeItem(at: directory)
    }

    private func until(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    private func open() -> OverviewGrid {
        window.overview.open(from: window)
        return window.chromeView!.overlay as! OverviewGrid
    }

    private func press(_ code: UInt16, _ characters: String = "", type: NSEvent.EventType = .keyDown, isRepeat: Bool = false) {
        let event = NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: isRepeat, keyCode: code)!
        window.sendEvent(event)
    }

    @Test func onlyOpenMachinesAreContactedUntilOneIsChosen() async throws {
        defer { finish() }
        let grid = open()
        #expect(grid.tiles.map(\.id) == [a.id, b.id, c.id])
        try await Task.sleep(for: .milliseconds(700))
        #expect(servers.map(\.connections) == [1, 1, 0] && !secrets.reads.contains(c.id))
        #expect(grid.tiles[2].accessibilityLabel() == "c, Not Connected")

        #expect(grid.tiles[2].accessibilityPerformPress())
        try await until { self.servers[2].connections == 1 }
        #expect(!window.overview.isOpen && model.selected?.id == c.id && secrets.reads.filter { $0 == c.id }.count == 1)
        #expect(servers.map(\.connections) == [1, 1, 1], "the others stay as they were")
    }

    @Test func heldKeysAreReleasedAndNothingReachesAMachine() async throws {
        defer { finish() }
        let view = try #require(model.selected).view
        view.acceptsInput = true
        window.makeFirstResponder(view)
        press(0, "a")
        try await until { self.servers[0].input == ["k,97,1"] }

        let grid = open()
        try await until { self.servers[0].texts.contains("r") }
        #expect(window.firstResponder === grid && !view.acceptsInput)
        // After the views have been told about it too, and the content is hidden.
        try await Task.sleep(for: .milliseconds(200))
        for code: UInt16 in [0, 123, 124, 125, 126] { press(code, "a") }
        press(0, "a", type: .keyUp)
        let point = NSPoint(x: window.frame.width / 2, y: window.frame.height / 2)
        for type in [NSEvent.EventType.mouseMoved, .rightMouseDown, .rightMouseUp] {
            window.sendEvent(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(!view.acceptsInput && window.firstResponder === grid)
        #expect(servers[0].input == ["k,97,1"] && servers[1].input.isEmpty)
    }

    @Test func aMachineShownJustBeforeDoesNotTakeTheKeyboardFromIt() async throws {
        defer { finish() }
        model.select(b.id)
        // SwiftUI gives the machine the keyboard a moment after this.
        window.contentView?.layoutSubtreeIfNeeded()
        let grid = open()
        try await Task.sleep(for: .milliseconds(200))
        #expect(window.firstResponder === grid)
    }

    @Test func arrowsAndReturnChooseAndEscapeGoesBack() async throws {
        defer { finish() }
        var grid = open()
        #expect(grid.selected == a.id, "it starts at the machine on screen")
        window.layoutIfNeeded()
        press(124)
        press(53)
        #expect(!window.overview.isOpen && model.selected?.id == a.id)

        grid = open()
        window.layoutIfNeeded()
        press(36, "\r", isRepeat: true)
        #expect(window.overview.isOpen, "Return held since before it opened")
        press(124)
        #expect(grid.selected == b.id)
        press(36, "\r")
        #expect(!window.overview.isOpen && model.selected?.id == b.id)
        try await until { self.window.chromeView?.overlay == nil }
        #expect(window.chromeView?.hidesContent == false)
    }

    @Test func machinesArePreviewedOnlyWhileItIsOpen() async throws {
        defer { finish() }
        try await until { self.servers[0].hasVideo && !self.servers[1].hasVideo }
        _ = open()
        try await until { self.servers[0].hasVideo && self.servers[1].hasVideo }
        window.overview.leave()
        try await until { self.servers[0].hasVideo && !self.servers[1].hasVideo }

        _ = open()
        try await until { self.servers[1].hasVideo }
        window.isCovered = true
        try await until { !self.servers[0].hasVideo && !self.servers[1].hasVideo }
    }

    @Test func theOverviewIsSilentAndTheMachineOnScreenIsHeardAfterIt() async throws {
        defer { finish() }
        try await until { self.servers[0].hasSound }
        _ = open()
        try await until { self.servers[0].hasVideo && self.servers[1].hasVideo && !self.servers[0].hasSound }
        window.overview.leave()
        try await until { self.servers[0].hasSound }
        #expect(!servers[1].texts.contains("au,1"))
    }

    @Test func everyMachineThatCanBeSeenIsHeard() async throws {
        defer { finish() }
        model.expand(b.id)
        let own = Window(model: model, machine: b.id) { _ in }
        defer { own.close() }
        own.orderFront(nil)
        try await until { self.servers[0].hasSound && self.servers[1].hasSound }
        own.isCovered = true
        try await until { self.servers[0].hasSound && !self.servers[1].hasSound }
    }

    @Test func closingTheWindowEndsItAndItsPreviews() async throws {
        defer { finish() }
        _ = open()
        try await until { self.servers[0].hasVideo && self.servers[1].hasVideo }
        window.close()
        // What the system tells a closed window.
        window.isCovered = true
        #expect(!window.overview.isOpen && window.chromeView?.overlay == nil)
        try await until { !self.servers[0].hasVideo && !self.servers[1].hasVideo }
        let sent = servers.map(\.texts)
        try await Task.sleep(for: PreviewPacer.rest + .milliseconds(300))
        #expect(servers.map(\.texts) == sent && servers.map(\.connections) == [1, 1, 0])
    }

    @Test func aRemovedOrClosedMachineChangesTheTilesAndNotTheSelection() async throws {
        defer { finish() }
        let grid = open()
        model.close(b.id)
        try await until { grid.tiles.last?.accessibilityLabel() == "b, Not Connected" || grid.tiles[1].accessibilityLabel() == "b, Not Connected" }
        try model.remove(c.id)
        try await until { grid.tiles.map(\.id) == [self.a.id, self.b.id] }
        #expect(window.overview.isOpen && model.selected?.id == a.id)
    }

    @Test func theAppKeepsTheShortcut() {
        defer { finish() }
        let view = model.selected!.view
        view.acceptsInput = true
        window.makeFirstResponder(view)
        for (characters, isKept) in [("|", true), ("\\", true), ("]", false)] {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 42)!
            #expect(view.performKeyEquivalent(with: event) != isKept)
        }
    }
}

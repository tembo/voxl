import AppKit
import Network
import Synchronization
import Testing
import VoxlKit
@testable import Voxl

/// Turning the microphone on and off, with a stand-in for the input device and for voxl. Every
/// wait is for something to happen, never for a time to pass.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) final class MicrophoneTests {
    private struct Secrets: SecretStore {
        func password(for id: UUID) throws -> String? { "synthetic" }
        func setPassword(_ password: String, for id: UUID) throws {}
    }

    private final class Input: MicrophoneInput {
        private struct State {
            var onPacket: (@Sendable (Data) -> Void)?
            var onEnd: (@Sendable (MicrophoneProblem) -> Void)?
            var starts = 0, stops = 0
        }
        private let state = Mutex(State())
        private let answers: AsyncStream<Bool>
        let answer: AsyncStream<Bool>.Continuation
        private let problem: MicrophoneProblem?
        var starts: Int { state.withLock { $0.starts } }
        var isRunning: Bool { state.withLock { $0.starts > 0 && $0.stops == 0 } }

        /// Without `allowed` it waits for an `answer`, as for the user.
        init(allowed: Bool?, problem: MicrophoneProblem?) {
            (answers, answer) = AsyncStream.makeStream()
            self.problem = problem
            if let allowed { answer.yield(allowed) }
        }

        func isAllowed() async -> Bool {
            for await allowed in answers { return allowed }
            return false
        }
        func start(
            onPacket: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable (MicrophoneProblem) -> Void
        ) async throws(MicrophoneProblem) {
            if let problem { throw problem }
            state.withLock { ($0.onPacket, $0.onEnd, $0.starts) = (onPacket, onEnd, $0.starts + 1) }
        }
        func stop() { state.withLock { $0.stops += 1 } }

        func say(_ packet: String) { state.withLock { $0.onPacket }?(Data(packet.utf8)) }
        func end(_ problem: MicrophoneProblem) { state.withLock { $0.onEnd }?(problem) }
    }

    /// Greets every WebSocket as a machine with a microphone, and keeps what it's sent.
    private final class Server: Sendable {
        private let listener: NWListener
        private let state = Mutex<(sockets: [NWConnection], messages: [Data])>(([], []))
        private let queue = DispatchQueue(label: "test.microphone")
        private let hello: String
        var connections: Int { state.withLock { $0.sockets.count } }
        /// Microphone commands, and the packets after their type byte.
        var heard: [String] {
            state.withLock { $0.messages }.compactMap { message in
                if message.first == 0x12 { return String(decoding: message.dropFirst(), as: UTF8.self) }
                let text = String(decoding: message, as: UTF8.self)
                return text.hasPrefix("mi,") ? text : nil
            }
        }

        init(fields: String) throws {
            hello = #"{"t":"hello","w":640,"h":480,\#(fields)}"#
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] socket in
                guard let self else { return }
                socket.stateUpdateHandler = { [weak self, weak socket] new in
                    guard case .ready = new, let self, let socket else { return }
                    state.withLock { $0.sockets.append(socket) }
                    receive(socket)
                    send(hello)
                }
                socket.start(queue: queue)
            }
            listener.start(queue: queue)
        }

        deinit { listener.cancel() }

        func url() async throws -> URL {
            while true {
                if let port = listener.port, port != .any { return URL(string: "http://127.0.0.1:\(port)")! }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func send(_ text: String) {
            let context = NWConnection.ContentContext(
                identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
            state.withLock { $0.sockets.last }?.send(
                content: Data(text.utf8), contentContext: context, completion: .idempotent)
        }

        private func receive(_ socket: NWConnection) {
            socket.receiveMessage { [weak self, weak socket] data, _, _, error in
                guard error == nil, let self, let socket else { return }
                if let data { state.withLock { $0.messages.append(data) } }
                receive(socket)
            }
        }
    }

    private let directory = FileManager.default.temporaryDirectory.appending(path: "voxl-\(UUID())")
    private let app = NSApplication.shared
    private var inputs: [Input] = []
    private var problems: [MicrophoneProblem] = []
    /// What the next inputs do.
    private var allowed: Bool? = true
    private var problem: MicrophoneProblem?

    private func wait(for condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// The app's model with a connected tab for each server.
    private func connect(_ servers: [Server]) async throws -> AppModel {
        var library = Library()
        for server in servers { library.machines.append(Machine(name: "test", url: try await server.url())) }
        library.tabs = library.machines.map(\.id)
        library.selected = library.tabs.first
        let store = MachineStore(directory: directory)
        try store.save(library)
        let microphone = Microphone { [unowned self] in
            inputs.append(Input(allowed: allowed, problem: problem))
            return inputs.last!
        }
        microphone.onProblem = { [unowned self] in problems.append($0) }
        let model = AppModel(store: store, secrets: Secrets(), microphone: microphone)
        model.restore()
        try await wait { model.tabs.count == servers.count && model.tabs.allSatisfy { $0.state == .connected } }
        return model
    }

    private func finish(_ model: AppModel) {
        for tab in model.tabs { model.close(tab.id) }
        try? FileManager.default.removeItem(at: directory)
    }

    /// Turns it on for a tab and waits until the machine has it.
    private func turnOn(_ model: AppModel, tab: Int = 0, _ server: Server) async throws -> Input {
        let before = server.heard.filter { $0 == "mi,1" }.count
        model.microphone.toggle(for: model.tabs[tab])
        try await wait { server.heard.filter { $0 == "mi,1" }.count > before }
        return try #require(inputs.last)
    }

    @Test func itIsOffUntilTurnedOnAndThenSendsPackets() async throws {
        let server = try Server(fields: #""mic":true"#), model = try await connect([server])
        defer { finish(model) }
        #expect(inputs.isEmpty && server.heard.isEmpty && model.microphone.user == nil)

        let input = try await turnOn(model, server)
        #expect(model.microphone.user == model.tabs[0].id && input.isRunning)
        try await wait { model.microphone.notice?.isOn == true }
        input.say("one")
        input.say("two")
        model.microphone.toggle(for: model.tabs[0])
        #expect(model.microphone.user == nil && !input.isRunning)
        #expect(model.microphone.notice?.isOn == false && model.microphone.notice?.reason == nil)
        try await wait { server.heard.last == "mi,0" }
        #expect(server.heard == ["mi,1", "one", "two", "mi,0"])
    }

    @Test func anotherClientTakingItTurnsItOff() async throws {
        let server = try Server(fields: #""mic":true"#), model = try await connect([server])
        defer { finish(model) }
        let input = try await turnOn(model, server)
        server.send(#"{"t":"mic","on":true}"#)
        server.send(#"{"t":"mic","on":false}"#)
        try await wait { model.microphone.user == nil }
        #expect(!input.isRunning && model.tabs[0].takesMicrophone && problems.isEmpty)
        #expect(model.microphone.notice?.isOn == false && model.microphone.notice?.reason != nil, "nobody here turned it off")
    }

    @Test func itStaysOffAfterAReconnect() async throws {
        let server = try Server(fields: #""mic":true"#), model = try await connect([server])
        defer { finish(model) }
        let input = try await turnOn(model, server), session = model.tabs[0]
        server.send(#"{"t":"close"}"#)
        try await wait { session.state != .connected }
        #expect(model.microphone.user == nil && !input.isRunning && !session.takesMicrophone)
        #expect(model.microphone.notice?.isOn == false && model.microphone.notice?.reason != nil)
        session.retry()
        try await wait { session.state == .connected && session.takesMicrophone }
        #expect(server.connections == 2 && model.microphone.user == nil && inputs.count == 1)
        // It works again when asked, and an earlier "mi,1" would have arrived before this one.
        _ = try await turnOn(model, server)
        #expect(server.heard.filter { $0 == "mi,1" }.count == 2 && inputs.count == 2)
    }

    @Test func onlyOneMachineHasItAtATime() async throws {
        let servers = try [Server(fields: #""mic":true"#), Server(fields: #""mic":true"#)]
        let model = try await connect(servers)
        defer { finish(model) }
        let first = try await turnOn(model, tab: 0, servers[0])
        let second = try await turnOn(model, tab: 1, servers[1])
        #expect(!first.isRunning && second.isRunning && model.microphone.user == model.tabs[1].id)
        try await wait { servers[0].heard.last == "mi,0" }

        // Another tab in front changes nothing, and neither does closing it.
        model.select(model.tabs[0].id)
        model.close(model.tabs[0].id)
        #expect(second.isRunning)
        model.close(model.tabs[0].id)
        #expect(!second.isRunning && model.microphone.user == nil)
    }

    @Test func aMachineWithoutAMicrophoneOrForViewersOnlyDoesNotGetIt() async throws {
        let servers = try [Server(fields: #""mic":false"#), Server(fields: #""mic":true,"readOnly":true"#)]
        let model = try await connect(servers)
        defer { finish(model) }
        for tab in model.tabs { model.microphone.toggle(for: tab) }
        #expect(inputs.isEmpty && model.microphone.user == nil)
    }

    @Test func deniedOrWithoutADeviceItSaysSoAndIsOff() async throws {
        let server = try Server(fields: #""mic":true"#), model = try await connect([server])
        defer { finish(model) }
        allowed = false
        model.microphone.toggle(for: model.tabs[0])
        try await wait { self.problems == [.denied] }
        #expect(model.microphone.user == nil && inputs[0].starts == 0)
        #expect(model.microphone.notice == nil, "it was never on")

        (allowed, problem) = (true, .noInput)
        model.microphone.toggle(for: model.tabs[0])
        try await wait { self.problems == [.denied, .noInput] }
        #expect(model.microphone.user == nil)

        // The last input device is unplugged while it's on.
        problem = nil
        let input = try await turnOn(model, server)
        input.end(.noInput)
        try await wait { self.problems.count == 3 }
        #expect(model.microphone.user == nil && !input.isRunning)
        #expect(server.heard.filter { $0 == "mi,1" }.count == 1)
    }

    @Test func permissionThatComesTooLateDoesNotTurnItOn() async throws {
        let server = try Server(fields: #""mic":true"#), model = try await connect([server])
        defer { finish(model) }
        allowed = nil
        model.microphone.toggle(for: model.tabs[0])
        model.microphone.toggle(for: model.tabs[0])
        inputs[0].answer.yield(true)
        allowed = true
        _ = try await turnOn(model, server)
        #expect(inputs[0].starts == 0 && inputs.count == 2)
        #expect(server.heard.filter { $0 == "mi,1" }.count == 1)
    }

    @Test func theMenuItemAndWhatTheOverviewAndSleepDo() async throws {
        let server = try Server(fields: #""mic":true"#), model = try await connect([server])
        let delegate = AppDelegate(model: model)
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        NSApp.delegate = delegate
        let window = try #require(NSApp.windows.lazy.compactMap { $0 as? MainWindow }.first { $0.model === model })
        defer {
            NSApp.delegate = nil
            window.orderOut(nil)
            finish(model)
        }
        try await wait { model.tabs[0].takesMicrophone && model.tabs[0].state == .connected }
        let menu = try #require(NSApp.mainMenu?.items.lazy.compactMap(\.submenu).first { $0.title == "Machine" })
        let index = try #require(menu.items.firstIndex { $0.title == "Use Microphone" }), item = menu.items[index]
        menu.update()
        #expect(item.isEnabled && item.state == .off)

        window.overview.toggle(from: window)
        menu.update()
        #expect(!item.isEnabled && inputs.isEmpty, "the overview never turns it on")
        window.overview.leave()

        menu.update()
        menu.performActionForItem(at: index)
        try await wait { server.heard.last == "mi,1" }
        menu.update()
        #expect(item.state == .on)
        window.overview.toggle(from: window)
        menu.update()
        #expect(inputs[0].isRunning && item.isEnabled && item.state == .on, "it can be turned off there")
        menu.performActionForItem(at: index)
        #expect(!inputs[0].isRunning)
        window.overview.leave()

        menu.update()
        menu.performActionForItem(at: index)
        try await wait { self.inputs.count == 2 && self.inputs[1].isRunning }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(!inputs[1].isRunning && model.microphone.user == nil)
    }
}

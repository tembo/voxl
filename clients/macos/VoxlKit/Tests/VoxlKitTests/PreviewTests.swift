import Foundation
import Network
import Synchronization
import Testing
import VoxlProtocol
@testable import VoxlKit

/// The video of machines in the overview, from a stand-in server on this Mac.
@Suite struct PreviewTests {
    /// Greets each WebSocket, and notes when it's asked to turn video on or off.
    private final class Server: Sendable {
        private struct State {
            var sockets: [NWConnection] = []
            var video: [Bool] = []
        }
        private let listener: NWListener
        private let state = Mutex(State())
        private let queue = DispatchQueue(label: "test.server")
        var connections: Int { state.withLock { $0.sockets.count } }
        /// Every `v,` so far.
        var video: [Bool] { state.withLock { $0.video } }

        init() throws {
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
                    send(Data(#"{"t":"hello","w":640,"h":480}"#.utf8), .text)
                }
                socket.start(queue: queue)
            }
            listener.start(queue: queue)
        }

        deinit { listener.cancel() }

        func machine(os: String? = nil) async throws -> Machine {
            while listener.port == nil || listener.port == .any { try await Task.sleep(for: .milliseconds(10)) }
            return Machine(name: "test", url: URL(string: "http://127.0.0.1:\(listener.port!)")!, os: os)
        }

        private func send(_ data: Data, _ opcode: NWProtocolWebSocket.Opcode) {
            let context = NWConnection.ContentContext(identifier: "m", metadata: [NWProtocolWebSocket.Metadata(opcode: opcode)])
            state.withLock { $0.sockets.last }?.send(content: data, contentContext: context, completion: .idempotent)
        }

        /// A frame of one part. It doesn't decode, which is all the same here.
        func sendFrame(_ id: UInt8) {
            send(Data([1, 1, 0, 0, 0, id, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 9]), .binary)
        }

        /// Goes away, and answers nothing any more.
        func vanish() {
            listener.cancel()
            state.withLock { $0.sockets }.forEach { $0.forceCancel() }
        }

        private func receive(_ socket: NWConnection) {
            socket.receiveMessage { [weak self, weak socket] data, _, _, error in
                guard error == nil, let self, let socket else { return }
                switch data.map({ String(decoding: $0, as: UTF8.self) }) {
                case "v,1": state.withLock { $0.video.append(true) }
                case "v,0": state.withLock { $0.video.append(false) }
                default: break
                }
                receive(socket)
            }
        }
    }

    private func connect(_ machine: Machine, timeout: Duration = .seconds(10)) async -> MachineConnection {
        let connection = MachineConnection(
            machine: machine, password: "synthetic", timeout: timeout, onStream: { _ in }, onFrame: { _, _ in })
        await connection.start()
        return connection
    }

    /// Something moves until the video goes off, however slowly the pictures come.
    private func moveUntilRest(_ server: Server) async throws {
        var id: UInt8 = 0
        while server.video.last != false {
            id &+= 1
            server.sendFrame(id)
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    /// A quarter of a second of something moving.
    private func move(_ server: Server) async throws {
        for i in 1...10 {
            server.sendFrame(UInt8(i))
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func wait(_ what: Comment, for condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record(what)
    }

    @Test(.timeLimit(.minutes(1))) func aStillMachineKeepsItsVideoUntilTheOverviewCloses() async throws {
        let server = try Server()
        let connection = await connect(try await server.machine())
        try await wait("no connection") { server.video == [false] }
        await connection.setPreview(true)
        try await wait("no video") { server.video == [false, true] }
        server.sendFrame(1)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(server.video == [false, true])
        await connection.setPreview(false)
        try await wait("not stopped") { server.video == [false, true, false] }
        await connection.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aMovingMachineRestsThenShowsAgainAndNotAfterClosing() async throws {
        let server = try Server()
        let connection = await connect(try await server.machine())
        await connection.setPreview(true)
        try await wait("no video") { server.video.last == true }
        try await moveUntilRest(server)
        let count = server.video.count
        try await wait("no second picture") { server.video.count == count + 1 && server.video.last == true }
        try await moveUntilRest(server)
        // Closed during a rest: that doesn't end with video.
        await connection.setPreview(false)
        let closed = server.video
        try await Task.sleep(for: PreviewPacer.rest + .milliseconds(500))
        #expect(server.video == closed)
        await connection.stop()
    }

    /// A Mac whose display sleeps sends no picture, and connecting again would turn it on.
    @Test(.timeLimit(.minutes(1))) func noPictureIsNoReasonToConnectAgain() async throws {
        // The hello has to beat the timeout. If a busy Mac is too slow for that, it gets more time.
        var timeout = Duration.milliseconds(200)
        while true {
            let server = try Server(), machine = try await server.machine(os: "macos")
            let start = ContinuousClock.now
            let connection = await connect(machine, timeout: timeout)
            await connection.setPreview(true)
            // Too late, it's lost, and video never comes.
            while server.video.last != true, start.duration(to: .now) < timeout { try await Task.sleep(for: .milliseconds(10)) }
            guard start.duration(to: .now) < timeout else {
                await connection.stop()
                timeout *= 2
                continue
            }
            try await Task.sleep(for: timeout * 3)
            #expect(server.connections == 1)
            await connection.stop()
            // Connecting again would only show seconds later, but losing it shows at once.
            for await case .state(.reconnecting) in connection.events { Issue.record("lost") }
            return
        }
    }

    @Test(.timeLimit(.minutes(1))) func theMachineOnScreenIsNotSlowedDown() async throws {
        let server = try Server()
        let connection = await connect(try await server.machine())
        await connection.setPreview(true)
        // Both turn video on, so each has to arrive before what follows is counted.
        try await wait("no preview") { server.video == [false, true] }
        await connection.setVideo(true)
        try await wait("no video") { server.video == [false, true, true] }
        for _ in 1...3 { try await move(server) }
        await connection.setPreview(false)
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.video == [false, true, true])
        await connection.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aLostMacIsLeftAloneInTheOverview() async throws {
        let server = try Server()
        let connection = await connect(try await server.machine(os: "macos"))
        await connection.setPreview(true)
        try await wait("no video") { server.video.last == true }
        let states = Mutex<[ConnectionState]>([])
        let events = Task {
            for await case .state(let state) in connection.events { states.withLock { $0.append(state) } }
        }
        server.vanish()
        try await wait("not noticed") { states.withLock { $0.last } == .notRunning }
        let count = states.withLock { $0.count }
        // Another try would come after a quarter of a second, and say it's connecting.
        try await Task.sleep(for: .milliseconds(1200))
        #expect(states.withLock { $0.count } == count)
        events.cancel()
        await connection.stop()
    }
}

import Foundation
import Network
import Synchronization
import Testing
import VoxlProtocol
@testable import VoxlKit

/// Connections to a stand-in server on this Mac.
@Suite struct MachineConnectionTests {
    /// Accepts WebSockets on a free loopback port and sends each a hello, or nothing.
    private final class Server: Sendable {
        private struct State {
            var sockets: [NWConnection] = []
            var texts: [String] = []
        }
        private let listener: NWListener
        private let state = Mutex(State())
        private let queue = DispatchQueue(label: "test.server")
        var connections: Int { state.withLock { $0.sockets.count } }
        var texts: [String] { state.withLock { $0.texts } }

        init(hello: String?) throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] socket in
                guard let self else { return }
                socket.stateUpdateHandler = { [weak self, weak socket] new in
                    guard case .ready = new, let self, let socket else { return }
                    // The app's own HTTP requests don't get this far.
                    state.withLock { $0.sockets.append(socket) }
                    receive(socket)
                    if let hello { send(hello, over: socket) }
                }
                socket.start(queue: queue)
            }
            listener.start(queue: queue)
        }

        deinit { listener.cancel() }

        func machine() async throws -> Machine {
            for _ in 0..<500 {
                if let port = listener.port, port != .any {
                    return Machine(name: "test", url: URL(string: "http://127.0.0.1:\(port)")!)
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw CancellationError()
        }

        func send(_ text: String) {
            if let last = state.withLock({ $0.sockets.last }) { send(text, over: last) }
        }

        private func send(_ text: String, over socket: NWConnection) {
            let context = NWConnection.ContentContext(
                identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
            socket.send(content: Data(text.utf8), contentContext: context, completion: .idempotent)
        }

        private func receive(_ socket: NWConnection) {
            socket.receiveMessage { [weak self, weak socket] data, _, _, error in
                guard error == nil, let self, let socket else { return }
                if let data { state.withLock { $0.texts.append(String(decoding: data, as: UTF8.self)) } }
                receive(socket)
            }
        }
    }

    private static let hello = #"{"t":"hello","w":640,"h":480}"#

    /// A connection, with the streams it started.
    private struct Client {
        let connection: MachineConnection
        private let started: AsyncStream<VideoStream>

        init(_ machine: Machine, video: Bool, timeout: Duration) async {
            let (started, add) = AsyncStream<VideoStream>.makeStream()
            connection = MachineConnection(
                machine: machine, password: "synthetic", timeout: timeout, onStream: { add.yield($0) }, onFrame: { _, _ in })
            self.started = started
            await connection.setVideo(video)
            await connection.start()
        }

        func nextStream() async throws -> VideoStream {
            for await stream in started { return stream }
            throw CancellationError()
        }
    }

    private func wait(_ what: Comment, for condition: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record(what)
    }

    @Test(.timeLimit(.minutes(1))) func aServerThatSaysNothingIsTriedAgain() async throws {
        let server = try Server(hello: nil)
        let client = await Client(try await server.machine(), video: true, timeout: .milliseconds(300))
        try await wait("no second try") { server.connections >= 2 }
        await client.connection.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aVisibleStreamWithoutAPictureIsTriedAgain() async throws {
        let server = try Server(hello: Self.hello)
        let client = await Client(try await server.machine(), video: true, timeout: .milliseconds(300))
        let first = try await client.nextStream()
        let second = try await client.nextStream()
        #expect(second.id > first.id && server.connections >= 2)
        await client.connection.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aHiddenTabDoesNotWaitForAPictureUntilItIsShown() async throws {
        let server = try Server(hello: Self.hello)
        let client = await Client(try await server.machine(), video: false, timeout: .milliseconds(300))
        let first = try await client.nextStream()
        try await Task.sleep(for: .milliseconds(1200))
        #expect(server.connections == 1)

        await client.connection.setVideo(true)
        let shown = try await client.nextStream()
        #expect(shown.id > first.id, "showing it again starts a stream")
        try await wait("no second try") { server.connections >= 2 }
        await client.connection.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aPictureEndsTheWaitUntilTheNextStream() async throws {
        let server = try Server(hello: Self.hello)
        let client = await Client(try await server.machine(), video: true, timeout: .milliseconds(400))
        let first = try await client.nextStream()
        await client.connection.presented(stream: first.id)
        try await Task.sleep(for: .milliseconds(1200))
        #expect(server.connections == 1)

        // The desktop is resized, and a picture from before that doesn't count.
        server.send(Self.hello)
        let second = try await client.nextStream()
        #expect(server.connections == 1 && second.id > first.id)
        await client.connection.presented(stream: first.id)
        try await wait("no second try") { server.connections >= 2 }
        await client.connection.stop()
    }

    @Test(.timeLimit(.minutes(1))) func retryingWorksOnAStalledStreamAndLeavesAWorkingOneAlone() async throws {
        let server = try Server(hello: Self.hello)
        let client = await Client(try await server.machine(), video: true, timeout: .seconds(30))
        _ = try await client.nextStream()
        await client.connection.retryNow()
        let second = try await client.nextStream()
        #expect(server.connections == 2)
        await client.connection.presented(stream: second.id)
        await client.connection.retryNow()
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.connections == 2)
        await client.connection.stop()
    }
}

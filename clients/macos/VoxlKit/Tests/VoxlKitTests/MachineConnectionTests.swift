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

        func sendBinary(_ data: Data) {
            guard let last = state.withLock({ $0.sockets.last }) else { return }
            let context = NWConnection.ContentContext(
                identifier: "binary", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
            last.send(content: data, contentContext: context, completion: .idempotent)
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
        /// The streams nobody took yet.
        private final class Started: Sendable { let streams = Mutex<[VideoStream]>([]) }

        let connection: MachineConnection
        private let started = Started()

        init(_ machine: Machine, video: Bool, timeout: Duration) async {
            connection = MachineConnection(
                machine: machine, password: "synthetic", timeout: timeout,
                onStream: { [started] new in started.streams.withLock { $0.append(new) } }, onFrame: { _, _ in })
            await connection.setVideo(video)
            await connection.start()
        }

        func nextStream(by deadline: ContinuousClock.Instant? = nil) async throws -> VideoStream {
            while true {
                if let next = started.streams.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return next }
                try deadline?.check()
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// Notes when a connection is lost. The server only sees the next one after a probe of five
    /// seconds, so counting those doesn't show it in time.
    private final class Losses: Sendable {
        private let count = Mutex(0)
        var isEmpty: Bool { count.withLock { $0 == 0 } }
        init(of client: Client) {
            Task { [events = client.connection.events] in
                for await case .state(.reconnecting) in events { count.withLock { $0 += 1 } }
            }
        }
    }

    /// Tries `attempt` with a timeout that some of its steps have to beat. Only a busy Mac is too
    /// slow for that: then nothing was checked, and it's tried again with twice the time.
    private func inTime(_ attempt: (_ timeout: Duration) async throws -> Void) async throws {
        var timeout = Duration.milliseconds(400)
        while true {
            do { return try await attempt(timeout) } catch is TooSlow { timeout *= 2 }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aServerThatSaysNothingIsTriedAgain() async throws {
        let server = try Server(hello: nil)
        let client = await Client(try await server.machine(), video: true, timeout: .milliseconds(300))
        while server.connections < 2 { try await Task.sleep(for: .milliseconds(10)) }
        await client.connection.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aVisibleStreamWithoutAPictureIsTriedAgain() async throws {
        try await inTime { timeout in
            let server = try Server(hello: Self.hello), machine = try await server.machine()
            let deadline = ContinuousClock.now + timeout
            let client = await Client(machine, video: true, timeout: timeout)
            let first = try await client.nextStream(by: deadline)
            let second = try await client.nextStream()
            #expect(second.id > first.id && server.connections >= 2)
            await client.connection.stop()
        }
    }

    @Test(.timeLimit(.minutes(1))) func aHiddenTabDoesNotWaitForAPictureUntilItIsShown() async throws {
        try await inTime { timeout in
            let server = try Server(hello: Self.hello), machine = try await server.machine()
            var deadline = ContinuousClock.now + timeout
            let client = await Client(machine, video: false, timeout: timeout), losses = Losses(of: client)
            let first = try await client.nextStream(by: deadline)
            try deadline.check()
            try await Task.sleep(for: timeout * 3)
            #expect(losses.isEmpty)

            deadline = .now + timeout
            await client.connection.setVideo(true)
            let shown = try await client.nextStream(by: deadline), connections = server.connections
            try deadline.check()
            #expect(connections == 1 && shown.id > first.id, "showing it starts a stream, on the same connection")
            _ = try await client.nextStream()
            #expect(server.connections >= 2, "no picture came, so it's tried again")
            await client.connection.stop()
        }
    }

    @Test(.timeLimit(.minutes(1))) func aPictureEndsTheWaitUntilTheNextStream() async throws {
        try await inTime { timeout in
            let server = try Server(hello: Self.hello), machine = try await server.machine()
            var deadline = ContinuousClock.now + timeout
            let client = await Client(machine, video: true, timeout: timeout), losses = Losses(of: client)
            let first = try await client.nextStream(by: deadline)
            await client.connection.presented(stream: first.id)
            try deadline.check()
            try await Task.sleep(for: timeout * 3)
            #expect(losses.isEmpty)

            // The desktop is resized, and a picture from before that doesn't count.
            deadline = .now + timeout
            server.send(Self.hello)
            let second = try await client.nextStream(by: deadline), connections = server.connections
            try deadline.check()
            #expect(connections == 1 && second.id > first.id)
            await client.connection.presented(stream: first.id)
            _ = try await client.nextStream()
            #expect(server.connections >= 2, "no picture came, so it's tried again")
            await client.connection.stop()
        }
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

    @Test(.timeLimit(.minutes(1)), arguments: [0, 1])
    func anIncompleteFirstDrawKeepsTheTimeoutArmed(stripes: Int) async throws {
        let hello = #"{"t":"hello","w":640,"h":480,"stripes":[[0,240],[240,240]]}"#
        /// What the renderer does when draws are over, each with so many of the two stripes.
        func draw(_ stream: VideoStream, _ draws: [Int], for client: Client) async {
            var canvas = StreamCanvas<Int>()
            canvas.begin(stream)
            for i in 0..<2 { canvas.add(i, stripe: i, stream: stream.id) }
            for stripes in draws where canvas.drew(stream: stream.id, stripes: stripes, completed: true) == .presented {
                await client.connection.presented(stream: stream.id)
            }
        }
        // Never whole, so the connection is tried again.
        try await inTime { timeout in
            let server = try Server(hello: hello), machine = try await server.machine()
            let deadline = ContinuousClock.now + timeout
            let client = await Client(machine, video: true, timeout: timeout)
            await draw(try await client.nextStream(by: deadline), [stripes], for: client)
            _ = try await client.nextStream()
            #expect(server.connections >= 2)
            await client.connection.stop()
        }
        // Whole in time, after the same incomplete draw.
        try await inTime { timeout in
            let server = try Server(hello: hello), machine = try await server.machine()
            let deadline = ContinuousClock.now + timeout
            let client = await Client(machine, video: true, timeout: timeout), losses = Losses(of: client)
            await draw(try await client.nextStream(by: deadline), [stripes, 2], for: client)
            try deadline.check()
            try await Task.sleep(for: timeout * 3)
            #expect(losses.isEmpty)
            await client.connection.stop()
        }
    }

    @Test(.timeLimit(.minutes(1))) func audioFollowsTabVisibility() async throws {
        let server = try Server(hello: Self.hello)
        let client = await Client(try await server.machine(), video: false, timeout: .seconds(10))
        _ = try await client.nextStream()
        await client.connection.setVideo(true)
        await client.connection.setVideo(false)
        while server.texts.filter({ $0.hasPrefix("au,") }) != ["au,0", "au,1", "au,0"] {
            try await Task.sleep(for: .milliseconds(10))
        }
        await client.connection.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aPreviewHasNoSound() async throws {
        let server = try Server(hello: Self.hello)
        let client = await Client(try await server.machine(), video: false, timeout: .seconds(10))
        _ = try await client.nextStream()
        await client.connection.setPreview(true)
        await client.connection.setPreview(false)
        while server.texts.filter({ $0.hasPrefix("v,") }) != ["v,0", "v,1", "v,0"] {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(server.texts.filter { $0.hasPrefix("au,") } == ["au,0"])
        await client.connection.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aStreamEndsWhenItIsHiddenOrTheConnectionStops() async throws {
        let server = try Server(hello: Self.hello)
        let (streams, begin) = AsyncStream<UInt64>.makeStream()
        let ended = Mutex<[UInt64]>([])
        let connection = MachineConnection(
            machine: try await server.machine(), password: "synthetic", onStream: { begin.yield($0.id) },
            onStreamEnd: { id in ended.withLock { $0.append(id) } }, onFrame: { _, _ in })
        await connection.setVideo(true)
        await connection.start()
        var next = streams.makeAsyncIterator()
        let first = try #require(await next.next())
        await connection.setVideo(false)
        #expect(ended.withLock { $0 } == [first])
        await connection.setVideo(true)
        let second = try #require(await next.next())
        await connection.stop()
        #expect(ended.withLock { $0 } == [first, second])
    }

    @Test(.timeLimit(.minutes(1))) func remoteClipboardTextAndImageArriveAsEventsInOrder() async throws {
        let server = try Server(hello: Self.hello)
        let client = await Client(try await server.machine(), video: true, timeout: .seconds(30))
        _ = try await client.nextStream()

        let png = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
            0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
            0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
            0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
            0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
            0x42, 0x60, 0x82,
        ])
        server.send(#"{"t":"clip","d":"copied on remote"}"#)
        server.sendBinary(Data([0x04]) + png)

        var received: [ClipboardItem] = []
        for await event in client.connection.events {
            if case .clipboard(let item) = event {
                received.append(item)
                if received.count == 2 { break }
            }
        }
        #expect(received == [.text("copied on remote"), .png(png)])
        await client.connection.stop()
    }
}

private struct TooSlow: Error {}

private extension ContinuousClock.Instant {
    /// Throws `TooSlow` if this deadline has passed.
    func check() throws { if self <= .now { throw TooSlow() } }
}

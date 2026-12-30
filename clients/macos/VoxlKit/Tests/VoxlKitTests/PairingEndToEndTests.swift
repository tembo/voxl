import Darwin
import Foundation
import Network
import Synchronization
import Testing
import VoxlProtocol
@testable import VoxlKit

private let binary = ProcessInfo.processInfo.environment["VOXL_BINARY"]

/// Pairs with a real voxl on this Mac, typing into a real `voxl pair`. Only runs with
/// `VOXL_BINARY=/path/to/voxl swift test --filter PairingEndToEnd`.
/// One at a time: macOS doesn't list its displays for two voxls that start together.
@MainActor @Suite(.enabled(if: binary != nil), .serialized, .timeLimit(.minutes(1)))
struct PairingEndToEndTests {
    /// voxl's commands, with a configuration of their own.
    private struct Voxl {
        // Short, or the path of its control socket gets too long.
        let home = URL(fileURLWithPath: "/tmp/voxl-\(UUID().uuidString.prefix(8))")

        func process(_ arguments: [String]) -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: binary ?? "")
            p.arguments = arguments
            p.environment = ProcessInfo.processInfo.environment.merging(
                ["HOME": home.path, "VOXL_TLS_DIR": home.appending(path: "config").path, "VOXL_PASSWORD": "synthetic"]) { $1 }
            return p
        }

        func serve(port: Int) throws -> Process {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let p = process(["--port", "\(port)", "--addr=0.0.0.0", "--tls", "--audio-enabled=false"])
            let log = home.appending(path: "log")
            if !FileManager.default.fileExists(atPath: log.path) { try Data().write(to: log) }
            let out = try FileHandle(forWritingTo: log)
            try out.seekToEnd()
            (p.standardOutput, p.standardError) = (out, out)
            try p.run()
            return p
        }

        func devices(_ arguments: String...) throws -> String {
            let p = process(["devices"] + arguments)
            let out = Pipe()
            p.standardOutput = out
            try p.run()
            p.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
    }

    /// `voxl pair` in a terminal of its own.
    private final class Terminal: Sendable {
        private let text = Mutex("")
        private let fd: Int32
        private let process: Process

        init(_ voxl: Voxl) throws {
            var (main, side): (Int32, Int32) = (0, 0)
            guard openpty(&main, &side, nil, nil, nil) == 0 else { throw POSIXError(.ENOTTY) }
            fd = main
            process = voxl.process(["pair"])
            let end = FileHandle(fileDescriptor: side, closeOnDealloc: true)
            (process.standardInput, process.standardOutput, process.standardError) = (end, end, end)
            try process.run()
            Thread.detachNewThread { [weak self, fd] in
                var bytes = [UInt8](repeating: 0, count: 4096)
                while case let n = read(fd, &bytes, bytes.count), n > 0, let self {
                    self.text.withLock { $0 += String(decoding: bytes.prefix(n), as: UTF8.self) }
                }
            }
        }

        deinit { if process.isRunning { process.terminate() } }

        /// Waits for a text, and returns all up to its end. Later calls look at what comes next.
        func expect(_ what: String) async throws -> String {
            for _ in 0..<1500 {
                let seen: String? = text.withLock { t in
                    guard let r = t.range(of: what) else { return nil }
                    defer { t = String(t[r.upperBound...]) }
                    return String(t[..<r.upperBound])
                }
                if let seen { return seen }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("no “\(what)” in: \(text.withLock { $0 })")
            throw CancellationError()
        }

        func type(_ line: String) { _ = (line + "\n").withCString { write(fd, $0, strlen($0)) } }
    }

    /// Someone in the middle: a certificate of their own, and everything else passed on untouched.
    private final class Middle: Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "test.middle")

        init(_ identity: TestIdentity, to port: Int) throws {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sec_identity_create(identity.identity)!)
            listener = try NWListener(using: NWParameters(tls: tls))
            listener.newConnectionHandler = { [queue] client in
                let server = NWConnection(
                    host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!,
                    using: NWParameters(tls: PinnedRequest.tls(.any, on: queue) { _ in }))
                for (from, to) in [(client, server), (server, client)] {
                    from.start(queue: queue)
                    Self.pass(from, to)
                }
            }
            listener.start(queue: queue)
        }

        deinit { listener.cancel() }

        private static func pass(_ from: NWConnection, _ to: NWConnection) {
            from.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isOver, error in
                let isOver = isOver || error != nil
                to.send(content: data, contentContext: isOver ? .finalMessage : .defaultMessage, isComplete: isOver, completion: .idempotent)
                if !isOver { pass(from, to) }
            }
        }

        func port() async throws -> Int {
            while (listener.port ?? .any) == .any { try await Task.sleep(for: .milliseconds(10)) }
            return Int(listener.port!.rawValue)
        }
    }

    @MainActor private final class Mac {
        var library = Library()
        let secrets = FakeSecrets()
        var closed: [UUID?] = []

        func pairing(_ address: String, client: @escaping @Sendable (URL, String) -> PairingClient = { PairingClient(machine: $0, name: $1) }) throws -> Pairing {
            return Pairing(
                .init(address: try #require(ServerAddress(address)), name: "e2e"), device: Pairing.deviceName, locate: Pairing.locate, client: client,
                save: { [self] in try library.pair($0, in: secrets).id }, onClose: { [self] in closed.append($0) })
        }

        /// A connection as the app makes one, and its states.
        func connect(_ machine: Machine) async throws -> (MachineConnection, States) {
            let credential = try #require(try secrets.credential(for: machine.id))
            let connection = MachineConnection(machine: machine, credential: credential, onStream: { _ in }, onFrame: { _, _ in })
            let states = States()
            Task { for await case .state(let s) in connection.events { states.add(s) } }
            await connection.start()
            return (connection, states)
        }
    }

    private func wait(_ what: Comment, _ condition: () -> Bool) async throws {
        for _ in 0..<2000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record(what)
        throw CancellationError()
    }

    private func code(_ p: Pairing) async throws -> String {
        try await wait("no code") { if case .contacting = p.step { false } else { true } }
        guard case .code(let code) = p.step else {
            Issue.record("\(p.step)")
            throw CancellationError()
        }
        return code
    }

    /// Starts voxl and waits until it answers.
    private func serve(_ voxl: Voxl, _ port: Int) async throws -> Process {
        let server = try voxl.serve(port: port)
        for _ in 0..<750 {
            // What `voxl pair` finds it by.
            let sockets = try? FileManager.default.contentsOfDirectory(atPath: voxl.home.appending(path: "config/control").path)
            if sockets?.contains(where: { $0.hasPrefix("\(server.processIdentifier)-") }) == true { return server }
            try await Task.sleep(for: .milliseconds(20))
        }
        server.terminate()
        Issue.record("voxl didn't start: \((try? String(contentsOf: voxl.home.appending(path: "log"), encoding: .utf8)) ?? "")")
        throw CancellationError()
    }

    @Test func pairingSigningInRestartingAndRemoving() async throws {
        let (voxl, port, mac) = (Voxl(), Int.random(in: 20000..<40000), Mac())
        defer { try? FileManager.default.removeItem(at: voxl.home) }
        var server = try await serve(voxl, port)
        defer { server.terminate() }

        // Nobody ran `voxl pair` yet.
        let early = try mac.pairing("127.0.0.1:\(port)")
        early.start()
        try await wait("no answer") { early.step != .contacting }
        #expect(early.step == .failed(.notOpen))

        let terminal = try Terminal(voxl)
        _ = try await terminal.expect("use its address: ")
        let address = try await terminal.expect(":\(port)")
        let p = try mac.pairing(address)
        p.start()
        let first = try await code(p)
        _ = try await terminal.expect("\"\(p.device)\" wants to pair.")
        terminal.type(first == "000000" ? "000001" : "000000")
        _ = try await terminal.expect("That's not the code")
        try await wait("the wrong code went unnoticed") { p.step == .failed(.wrongCode) }

        p.start()
        let second = try await code(p)
        #expect(second != first)
        _ = try await terminal.expect("Enter the code shown on it: ")
        terminal.type("\(second.prefix(3)) \(second.suffix(3))")
        _ = try await terminal.expect("Paired.")
        try await wait("no answer") { p.step == .askUser }
        #expect(mac.library.machines.isEmpty && mac.secrets.state.withLock { $0.writes } == 0)
        p.done()
        let machine = try #require(mac.library.machines.first)
        #expect(mac.closed == [machine.id] && "https://\(address)" == machine.url.absoluteString)

        let (connection, states) = try await mac.connect(machine)
        try await wait("didn't sign in with the key") { states.all.last == .connected }

        // voxl restarts, and so does the app: only what it saved is left.
        server.terminate()
        server.waitUntilExit()
        try await wait("didn't notice") { states.all.last != .connected }
        await connection.stop()
        let store = MachineStore(directory: voxl.home.appending(path: "app"))
        try store.save(mac.library)
        server = try await serve(voxl, port)
        let (again, later) = try await mac.connect(try #require(store.load().machines.first))
        try await wait("didn't sign in after restarting") { later.all.last == .connected }

        #expect(try voxl.devices("remove", p.device).contains("Removed"))
        try await wait("didn't notice it was removed") { later.all.last == .keyRefused }
        await again.stop()

        // Pairing again updates it. This time the answer to `confirm` gets lost.
        let terminal2 = try Terminal(voxl)
        _ = try await terminal2.expect("Ready to pair")
        let wasLost = Mutex(false)
        let q = try mac.pairing(address) { url, name in
            PairingClient(machine: url, name: name, send: { request, timeout in
                let reply = try await request.send(timeout: timeout)
                if request.url.path().hasSuffix("confirm"), !wasLost.withLock({ let was = $0; $0 = true; return was }) {
                    throw PinnedRequest.Failure.noAnswer
                }
                return reply
            })
        }
        q.start()
        let third = try await code(q)
        _ = try await terminal2.expect("Enter the code shown on it: ")
        terminal2.type(third)
        _ = try await terminal2.expect("Paired.")
        try await wait("the key wasn't tried") { q.step == .askUser }
        q.done()
        #expect(mac.library.machines.map(\.id) == [machine.id])
        let (last, states3) = try await mac.connect(mac.library.machines[0])
        try await wait("didn't sign in after pairing again") { states3.all.last == .connected }
        await last.stop()
    }

    @Test func someoneInTheMiddleGetsNothing() async throws {
        let (voxl, port, mac) = (Voxl(), Int.random(in: 20000..<40000), Mac())
        defer { try? FileManager.default.removeItem(at: voxl.home) }
        let server = try await serve(voxl, port)
        defer { server.terminate() }
        let middle = try Middle(try TestIdentity(), to: port)
        let address = "127.0.0.1:\(try await middle.port())"

        let terminal = try Terminal(voxl)
        _ = try await terminal.expect("Ready to pair")
        let p = try mac.pairing(address)
        p.start()
        let shown = try await code(p)
        _ = try await terminal.expect("Enter the code shown on it: ")
        terminal.type(shown)
        _ = try await terminal.expect("That's not the code")
        try await wait("the wrong code went unnoticed") { p.step == .failed(.wrongCode) }
        #expect(mac.library.machines.isEmpty && mac.secrets.state.withLock { $0.writes } == 0)

        // Paired with the machine itself, the key doesn't go through the middle either.
        let direct = try mac.pairing("127.0.0.1:\(port)")
        direct.start()
        let right = try await code(direct)
        _ = try await terminal.expect("Enter the code shown on it: ")
        terminal.type(right)
        _ = try await terminal.expect("Paired.")
        try await wait("no answer") { direct.step == .askUser }
        direct.done()
        var machine = try #require(mac.library.machines.first)
        machine.url = URL(string: "https://\(address)")!
        let (connection, states) = try await mac.connect(machine)
        try await wait("the key wasn't withheld") { states.all.last == .keyWithheld(.certificateChanged) }
        await connection.stop()
    }
}

private final class States: Sendable {
    private let states = Mutex<[ConnectionState]>([])
    var all: [ConnectionState] { states.withLock { $0 } }
    func add(_ s: ConnectionState) { states.withLock { $0.append(s) } }
}

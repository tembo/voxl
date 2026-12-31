import Foundation
import Network
import Synchronization
import VoxlProtocol

/// How much of a transfer is done, noted by the transfer and read by whoever shows it.
public final class TransferMeter: Sendable {
    private let state: Mutex<(done: Int64, total: Int64?)>

    public init(total: Int64? = nil) { state = Mutex((0, total)) }

    public var done: Int64 { state.withLock { $0.done } }
    /// Nil if it isn't known, as for a folder that's zipped on the way.
    public var total: Int64? { state.withLock { $0.total } }
    /// From 0 to 1.
    public var fraction: Double? {
        state.withLock { s in s.total.map { $0 > 0 ? min(Double(s.done) / Double($0), 1) : 1 } }
    }

    func add(_ bytes: Int64) { state.withLock { $0.done += bytes } }
    func expect(_ total: Int64?) { state.withLock { $0.total = total } }
}

/// One request on a connection of its own. Bodies pass through a piece at a time: the next one
/// is only read once the last one is on its way, so a file of any size takes little memory.
/// A redirect is an answer like any other. It isn't followed.
struct HTTPExchange {
    private static let piece = 256 << 10

    let request: FileRequest
    let access: MachineAccess
    /// How long nothing may move before the connection counts as lost.
    var patience: Duration = .seconds(30)

    /// Sends the request, and `file` as its body, while `take` gets the answer's body as it
    /// comes. Returns the whole answer's head, or throws if it was cut short.
    func run(
        sending file: UploadFile? = nil, meter: TransferMeter? = nil,
        take: @escaping @Sendable (HTTPReply, Data) throws -> Void
    ) async throws -> HTTPReply {
        let head = try access.head(of: request)
        let queue = DispatchQueue(label: "voxl.files", qos: .utility), refused = Flag()
        guard let connection = access.connection(on: queue, refused: refused) else { throw TransferProblem.lostConnection }
        let wire = Wire(connection)
        do {
            return try await withTaskCancellationHandler {
                try await wire.open(on: queue)
                return try await withThrowingTaskGroup(of: HTTPReply?.self) { group in
                    defer {
                        // Also ends what the tasks still wait for.
                        connection.forceCancel()
                        group.cancelAll()
                    }
                    group.addTask {
                        try await wire.watch(patience)
                        return nil
                    }
                    group.addTask {
                        do {
                            try await wire.send(head + request.body)
                            if let file { try await Self.send(file, over: wire, meter) }
                        } catch is NWError {
                            // A server that doesn't want the rest says why and hangs up.
                            try await Task.sleep(for: .seconds(2))
                            throw TransferProblem.lostConnection
                        }
                        return nil
                    }
                    group.addTask { try await Self.receive(from: wire, take) }
                    while let next = try await group.next() {
                        if let next { return next }
                    }
                    throw TransferProblem.lostConnection
                }
            } onCancel: {
                connection.forceCancel()
            }
        } catch {
            connection.forceCancel()
            if Task.isCancelled { throw CancellationError() }
            if refused.isSet { throw TransferProblem.certificateChanged }
            switch error {
            case is NWError: throw TransferProblem.lostConnection
            case is HTTPReply.Problem: throw TransferProblem.refused("The machine’s answer couldn’t be read.")
            default: throw error
            }
        }
    }

    /// For answers that are small. One that isn't is refused.
    func reply(limit: Int = 8 << 20) async throws -> (reply: HTTPReply, body: Data) {
        let body = Mutex(Data())
        let reply = try await run { _, data in
            try body.withLock {
                guard $0.count + data.count <= limit else { throw HTTPReply.Problem.malformed }
                $0.append(data)
            }
        }
        return (reply, body.withLock { $0 })
    }

    private static func send(_ file: UploadFile, over wire: Wire, _ meter: TransferMeter?) async throws {
        var offset: Int64 = 0
        while offset < file.size {
            let data = try file.read(at: offset, most: piece)
            try await wire.send(data)
            offset += Int64(data.count)
            meter?.add(Int64(data.count))
        }
    }

    private static func receive(from wire: Wire, _ take: @Sendable (HTTPReply, Data) throws -> Void) async throws -> HTTPReply {
        var reply = HTTPReply()
        while true {
            let (data, isClosed) = try await wire.receive(most: piece)
            for part in try reply.receive(data) { try take(reply, part) }
            if reply.isComplete { return reply }
            if isClosed {
                guard reply.close() else { throw TransferProblem.lostConnection }
                return reply
            }
        }
    }

    /// A connection's callbacks as async calls. Each ends when the connection is cancelled.
    private final class Wire: Sendable {
        private let connection: NWConnection
        private let lastMove = Mutex(ContinuousClock.now)

        init(_ connection: NWConnection) { self.connection = connection }

        func open(on queue: DispatchQueue) async throws {
            try await withCheckedThrowingContinuation { (opened: CheckedContinuation<Void, any Error>) in
                let waiting = Mutex<CheckedContinuation<Void, any Error>?>(opened)
                connection.stateUpdateHandler = { state in
                    let result: Result<Void, any Error>
                    switch state {
                    case .ready: result = .success(())
                    // Waiting for the network to change isn't for a transfer.
                    case .waiting(let error), .failed(let error): result = .failure(error)
                    case .cancelled: result = .failure(NWError.posix(.ECANCELED))
                    default: return
                    }
                    waiting.withLock { w in
                        defer { w = nil }
                        return w
                    }?.resume(with: result)
                }
                connection.start(queue: queue)
            }
            moved()
        }

        private func moved() { lastMove.withLock { $0 = .now } }

        /// Throws once nothing has moved for this long.
        func watch(_ patience: Duration) async throws {
            while true {
                let quiet = lastMove.withLock { $0.duration(to: .now) }
                if quiet >= patience { throw TransferProblem.lostConnection }
                try await Task.sleep(for: patience - quiet)
            }
        }

        func send(_ data: Data) async throws {
            try await withCheckedThrowingContinuation { (sent: CheckedContinuation<Void, any Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { sent.resume(throwing: error) } else { sent.resume() }
                })
            }
            moved()
        }

        func receive(most: Int) async throws -> (Data, isClosed: Bool) {
            let result = try await withCheckedThrowingContinuation { (received: CheckedContinuation<(Data, isClosed: Bool), any Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: most) { data, _, isComplete, error in
                    if let error, data?.isEmpty != false { return received.resume(throwing: error) }
                    received.resume(returning: (data ?? Data(), isComplete))
                }
            }
            moved()
            return result
        }
    }
}

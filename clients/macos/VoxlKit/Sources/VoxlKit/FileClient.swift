import Foundation
import Synchronization
import VoxlProtocol

/// Files to and from one machine, over connections of their own next to the stream's. Make it
/// only for a machine that's connected, so for a certificate and password in use already.
public struct FileClient: Sendable {
    /// An uploaded file.
    public struct Saved: Equatable, Sendable {
        /// Below the shared folder.
        public let path: String
        /// Hands the file to the app it was dropped on.
        let receipt: String?
    }

    /// Files to hand over at once; voxl takes no more.
    public static let dropLimit = 256

    private let access: MachineAccess
    private let patience: Duration

    public init(access: MachineAccess, patience: Duration = .seconds(30)) {
        self.access = access
        self.patience = patience
    }

    private func exchange(_ request: FileRequest) -> HTTPExchange {
        HTTPExchange(request: request, access: access, patience: patience)
    }

    private func answer<T: Decodable>(_ type: T.Type, to request: FileRequest) async throws -> T {
        let (reply, body) = try await exchange(request).reply()
        guard reply.status == 200 else { throw TransferProblem(status: reply.status ?? 0, body: body) }
        guard let answer = try? JSONDecoder().decode(type, from: body) else {
            throw TransferProblem.refused("The machine’s answer couldn’t be read.")
        }
        return answer
    }

    public func list(_ path: String) async throws -> RemoteFolder { try await answer(RemoteFolder.self, to: .list(path)) }

    // MARK: Uploads

    /// Notes the app under a point of the desktop. Nil if there's none that could take files;
    /// they're saved all the same.
    public func startDrop(x: Int, y: Int) async -> String? {
        struct Answer: Decodable { let batch: String? }
        var quick = exchange(.startDrop(x: x, y: y))
        quick.patience = .seconds(3)
        guard let (reply, body) = try? await quick.reply(), reply.status == 200 else { return nil }
        return (try? JSONDecoder().decode(Answer.self, from: body))?.batch
    }

    /// Hands uploaded files to the app noted before. True if it took them.
    public func finishDrop(_ batch: String, _ files: [Saved]) async -> Bool {
        struct Answer: Decodable { let dropped: Bool }
        let receipts = files.compactMap(\.receipt)
        guard !receipts.isEmpty, receipts.count == files.count else { return false }
        return (try? await answer(Answer.self, to: .finishDrop(batch, receipts: receipts)))?.dropped ?? false
    }

    /// The machine only shows the file once all of it is there, under another name if this one
    /// is taken.
    public func upload(_ item: UploadPlan.Item, batch: String? = nil, meter: TransferMeter? = nil) async throws -> Saved {
        struct Answer: Decodable { let path: String, dropReceipt: String? }
        let file = try UploadFile(item.url)
        let request = FileRequest.upload(item.name, sub: item.folder, length: file.size, batch: batch)
        let body = Mutex(Data())
        let reply = try await exchange(request).run(sending: file, meter: meter) { _, data in
            body.withLock { if $0.count < 64 << 10 { $0.append(data) } }
        }
        let received = body.withLock { $0 }
        guard reply.status == 200 else { throw TransferProblem(status: reply.status ?? 0, body: received) }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: received) else {
            throw TransferProblem.refused("The machine’s answer couldn’t be read.")
        }
        return Saved(path: answer.path, receipt: answer.dropReceipt)
    }

    // MARK: Downloads

    /// Saves a file, or a folder as a zip, and returns where. Until it's whole, it's nowhere
    /// anyone would look, and nothing is left of it if this throws.
    public func download(_ remote: RemoteFile, in folder: String, to destination: Destination, meter: TransferMeter = .init()) async throws -> URL {
        let partial = try PartialFile(for: destination)
        let refusal = Mutex(Data()), started = Flag()
        do {
            let reply = try await exchange(.download(RemotePath.join(folder, remote.name))).run { reply, data in
                guard reply.status == 200 else {
                    refusal.withLock { if $0.count < 64 << 10 { $0.append(data) } }
                    return
                }
                // Otherwise a lost connection would look like the end of the file.
                guard reply.hasKnownEnd else { throw HTTPReply.Problem.malformed }
                if !started.isSet {
                    started.set()
                    meter.expect(reply.length)
                    if let length = reply.length { try partial.reserve(length) }
                }
                try partial.write(data)
                meter.add(Int64(data.count))
            }
            guard reply.status == 200 else { throw TransferProblem(status: reply.status ?? 0, body: refusal.withLock { $0 }) }
            guard reply.hasKnownEnd else { throw TransferProblem.lostConnection }
        } catch TransferProblem.lostConnection where started.isSet && !Task.isCancelled {
            throw await why(remote, in: folder)
        }
        try Task.checkCancellation()
        return try partial.finish()
    }

    /// voxl hangs up when a file gets shorter or can't be read to its end, which looks the same
    /// as a lost connection. The folder tells which it was.
    private func why(_ remote: RemoteFile, in folder: String) async -> TransferProblem {
        var quick = self.exchange(.list(folder))
        quick.patience = .seconds(5)
        guard let (reply, body) = try? await quick.reply(), reply.status == 200,
              let now = try? JSONDecoder().decode(RemoteFolder.self, from: body)
        else { return .lostConnection }
        guard let file = now.files.first(where: { $0.name == remote.name }) else { return now.isCutShort ? .lostConnection : .vanished }
        if remote.isFolder { return .refused("The machine stopped before all of the folder was sent.") }
        return file == remote ? .lostConnection : .changed
    }
}

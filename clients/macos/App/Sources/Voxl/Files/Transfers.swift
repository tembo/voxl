import AppKit
import Observation
import VoxlKit
import VoxlProtocol

/// The files on their way to and from one machine, and what became of the last ones. Those in
/// one direction go one after the other.
@MainActor @Observable
final class Transfers {
    enum Direction { case upload, download }

    enum Phase: Equatable {
        /// Queued, or waiting for another app to write the files it promised.
        case waiting
        case running
        /// `file` is on this Mac.
        case done(String, file: URL?)
        case failed(String)
    }

    @MainActor @Observable
    final class Job: Identifiable {
        let direction: Direction
        fileprivate(set) var title: String
        fileprivate(set) var meter: TransferMeter
        fileprivate(set) var phase = Phase.waiting
        @ObservationIgnored fileprivate var task: Task<Void, Never>?

        fileprivate init(_ direction: Direction, _ title: String, _ meter: TransferMeter) {
            (self.direction, self.title, self.meter) = (direction, title, meter)
        }

        var isActive: Bool { phase == .waiting || phase == .running }
    }

    private(set) var jobs: [Job] = []
    /// What letting go of the files being dragged over the machine would do.
    var dropHint: String?

    @ObservationIgnored private var client: FileClient?
    @ObservationIgnored private var os: String?
    /// The machine's upload folder, to show.
    @ObservationIgnored private var place = ""
    /// How long a message stays after a transfer.
    @ObservationIgnored var lingers = Duration.seconds(6)

    // MARK: The machine

    func connect(_ client: FileClient) { self.client = client }

    func connected(_ hello: Hello) {
        os = hello.os
        place = RemotePath.title(hello.files?.folder ?? "")
        // Turned off since.
        if hello.files?.upload != true { dropHint = nil }
    }

    /// Ends every transfer. What's only partly there is thrown away, on both sides.
    func stop(because reason: String? = nil) {
        client = nil
        dropHint = nil
        for job in jobs where job.isActive { end(job, with: reason) }
    }

    func cancel(_ job: Job) { end(job, with: nil) }

    private func end(_ job: Job, with reason: String?) {
        guard job.isActive else { return dismiss(job) }
        job.task?.cancel()
        if let reason { finish(job, .failed(reason)) } else { dismiss(job) }
    }

    func dismiss(_ job: Job) { jobs.removeAll { $0 === job } }

    /// The one to show: what's running, or else the last message.
    func current(_ directions: Set<Direction>) -> Job? {
        let jobs = jobs.filter { directions.contains($0.direction) }
        return jobs.first { $0.phase == .running } ?? jobs.first { $0.phase == .waiting } ?? jobs.last
    }

    func waiting(behind job: Job) -> Int { jobs.count { $0.isActive && $0 !== job && $0.direction == job.direction } }

    /// Starts once the others in its direction are over.
    private func start(_ job: Job, _ work: @escaping @MainActor (Job) async throws -> Phase) {
        // The new one's message takes the place of older ones.
        jobs.removeAll { !$0.isActive && $0.direction == job.direction }
        let before = jobs.filter { $0.direction == job.direction }.compactMap(\.task)
        jobs.append(job)
        job.task = Task {
            for task in before { await task.value }
            guard !Task.isCancelled else { return }
            do {
                let result = try await work(job)
                if job.isActive { finish(job, result) }
            } catch {
                if !Task.isCancelled { finish(job, .failed(TransferProblem(error).localizedDescription)) }
            }
        }
    }

    private func finish(_ job: Job, _ phase: Phase) {
        job.phase = phase
        // A failure stays until it's been seen.
        guard case .done = phase else { return }
        Task { [weak self, lingers] in
            try? await Task.sleep(for: lingers)
            self?.dismiss(job)
        }
    }

    // MARK: To the machine

    /// Sends what was dropped, for the app under `point` if that's set. `files` may still be on
    /// their way from another app, in a folder that lasts as long as they're needed.
    func upload(_ title: String, at point: (x: Int, y: Int)?, files: @escaping @Sendable () async throws -> (urls: [URL], keep: ScratchFolder?)) {
        guard let client else { return }
        let os = os, place = place
        // Right away: the app that's under the pointer now is meant, not one that's there later.
        let batch = Task { () -> String? in
            guard let point else { return nil }
            return await client.startDrop(x: point.x, y: point.y)
        }
        start(Job(.upload, title, TransferMeter())) { job in
            let (urls, keep) = try await files()
            defer { withExtendedLifetime(keep) {} }
            let plan = try await Self.offMain { try UploadPlan(urls, os: os) }
            job.meter = TransferMeter(total: plan.total)
            job.phase = .running
            let handsOver = !plan.hasFolders && plan.items.count <= FileClient.dropLimit
            let id = handsOver ? await batch.value : nil
            let result = try await UploadRun(client: client, plan: plan, batch: id, meter: job.meter).run()
            try Task.checkCancellation()
            var tookThem = false
            if let id, !result.saved.isEmpty { tookThem = await client.finishDrop(id, result.saved) }
            return Self.summary(plan, result, in: place, tookThem: tookThem, offered: point != nil && handsOver)
        }
    }

    private nonisolated static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .utility) { try work() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    nonisolated static func summary(_ plan: UploadPlan, _ result: UploadRun.Result, in place: String, tookThem: Bool, offered: Bool) -> Phase {
        func files(_ n: Int) -> String { n == 1 ? "1 file" : "\(n) files" }
        var notes: [String] = []
        if plan.skipped > 0 { notes.append(plan.skipped == 1 ? "A link was left out." : "\(plan.skipped) links were left out.") }
        if plan.emptyFolders > 0 { notes.append("Empty folders were left out.") }
        let extra = notes.map { " " + $0 }.joined()

        let saved = result.saved
        if let problem = result.problem {
            if saved.isEmpty, plan.items.count == 1 { return .failed("“\(plan.items[0].name)” wasn’t sent. \(problem.localizedDescription)") }
            let some = saved.isEmpty ? "" : " The others are in “\(place)”."
            return .failed("\(files(plan.items.count - saved.count)) of \(plan.items.count) not sent. \(problem.localizedDescription)\(some)")
        }
        guard !saved.isEmpty else { return .failed("There was nothing to send.\(extra)") }
        let what = saved.count == 1 ? "“\(RemotePath.title(saved[0].path))”" : files(saved.count)
        if tookThem { return .done("Dropped \(what) into the app. Also saved in “\(place)”.\(extra)", file: nil) }
        return .done("Saved \(what) in “\(place)”.\(offered ? " The app there didn’t take \(saved.count == 1 ? "it" : "them")." : "")\(extra)", file: nil)
    }

    // MARK: From the machine

    func list(_ folder: String) async throws -> RemoteFolder {
        guard let client else { throw TransferProblem.lostConnection }
        return try await client.list(folder)
    }

    /// Saves a file, or a folder as a zip. Returns why not, if it didn't work.
    @discardableResult
    func download(_ file: RemoteFile, in folder: String, to destination: Destination) async -> (any Error)? {
        guard let client else { return TransferProblem.lostConnection }
        let job = Job(.download, destination.name, TransferMeter(total: file.isFolder ? nil : file.size))
        var problem: (any Error)? = CancellationError()
        start(job) { job in
            job.phase = .running
            do {
                let saved = try await client.download(file, in: folder, to: destination, meter: job.meter)
                problem = nil
                return .done("Saved “\(saved.lastPathComponent)” in “\(FileManager.default.displayName(atPath: saved.deletingLastPathComponent().path))”.", file: saved)
            } catch {
                problem = error
                if error is CancellationError { throw error }
                return .failed("“\(destination.name)” wasn’t saved. \(TransferProblem(error).localizedDescription)")
            }
        }
        await job.task?.value
        return problem
    }
}

/// Sends the files of one drop. A file that can't be sent doesn't hold up the others.
struct UploadRun: Sendable {
    struct Result: Sendable {
        /// In the order they were dropped.
        var saved: [FileClient.Saved] = []
        /// What went wrong first.
        var problem: TransferProblem?
    }

    /// Small files spend more time on their connections than on their contents.
    private static let small: Int64 = 1 << 20
    private static let sideBySide = 4

    let client: FileClient
    let plan: UploadPlan
    let batch: String?
    let meter: TransferMeter

    func run() async throws -> Result {
        var saved: [Int: FileClient.Saved] = [:]
        var problem: TransferProblem?
        let order = plan.items.indices.sorted { (plan.items[$0].size >= Self.small ? 1 : 0, $0) < (plan.items[$1].size >= Self.small ? 1 : 0, $1) }
        let smallOnes = order.prefix { plan.items[$0].size < Self.small }.count
        func note(_ i: Int, _ result: Swift.Result<FileClient.Saved, TransferProblem>) {
            switch result {
            case .success(let file): saved[i] = file
            // The reason that ended it all says more than one file's.
            case .failure(let p): if problem == nil || p.endsBatch && problem?.endsBatch == false { problem = p }
            }
        }
        await withTaskGroup(of: (Int, Swift.Result<FileClient.Saved, TransferProblem>).self) { group in
            var next = order.startIndex, running = 0
            func canStart() -> Bool {
                guard next < order.endIndex, problem?.endsBatch != true, !Task.isCancelled else { return false }
                return running < (next < smallOnes ? Self.sideBySide : 1)
            }
            while true {
                while canStart() {
                    let i = order[next]
                    next += 1
                    running += 1
                    group.addTask { (i, await send(i)) }
                }
                guard let (i, result) = await group.next() else { break }
                running -= 1
                note(i, result)
            }
        }
        try Task.checkCancellation()
        return Result(saved: saved.sorted { $0.key < $1.key }.map(\.value), problem: problem)
    }

    private func send(_ i: Int) async -> Swift.Result<FileClient.Saved, TransferProblem> {
        do { return .success(try await client.upload(plan.items[i], batch: batch, meter: meter)) } catch { return .failure(TransferProblem(error)) }
    }
}

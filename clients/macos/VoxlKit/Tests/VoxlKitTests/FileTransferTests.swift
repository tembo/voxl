import CryptoKit
import Foundation
import Synchronization
import Testing
import VoxlProtocol
@testable import VoxlKit

/// Uploads and downloads against a stand-in server, in folders of their own.
@Suite(.timeLimit(.minutes(1))) final class FileTransferTests {
    private let home: URL
    private let downloads: URL

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(path: "voxl-\(UUID())", directoryHint: .isDirectory)
        downloads = home.appending(path: "Downloads", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    private func client(_ server: FileServer, pinned: String? = nil, password: String = "synthetic", patience: Duration = .seconds(10)) async throws -> FileClient {
        FileClient(access: MachineAccess(machine: try await server.machine(pinned: pinned), password: password), patience: patience)
    }

    private func remote(_ name: String, folder: Bool = false, size: Int = 5) throws -> RemoteFile {
        struct Raw: Encodable { let name: String, dir: Bool, size: Int, mtime: Int }
        return try JSONDecoder().decode(RemoteFile.self, from: JSONEncoder().encode(Raw(name: name, dir: folder, size: size, mtime: 1)))
    }

    private func file(_ name: String, _ data: Data) throws -> UploadPlan.Item {
        let url = home.appending(path: name)
        try data.write(to: url)
        return try #require(try UploadPlan([url], os: "linux").items.first)
    }

    /// Everything below the test's folder, by path.
    private var here: Set<String> {
        Set((FileManager.default.enumerator(atPath: home.path)?.allObjects as? [String] ?? []).filter { $0 != "Downloads" })
    }

    private func problem(_ work: () async throws -> Void) async -> TransferProblem? {
        do { try await work() } catch { return error as? TransferProblem }
        return nil
    }

    private func until(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: The password

    @Test func thePasswordIsOnlyEverInOneHeader() async throws {
        let server = try FileServer { _ in (FileServer.reply(200, #"{"path":"a","entries":[],"batch":"b","dropped":true}"#), .close) }
        let client = try await client(server)
        _ = try await client.list("Downloads")
        _ = await client.startDrop(x: 1, y: 2)
        _ = try await client.upload(try file("a", Data("hello".utf8)), batch: "b")
        _ = try await client.download(try remote("a"), in: "", to: Destination(folder: downloads, name: "a", conflict: .stop))
        #expect(server.requests.count == 4)
        for request in server.requests {
            #expect(!request.target.contains("synthetic"))
            #expect(request.head.components(separatedBy: "synthetic").count == 2)
            #expect(request.head.components(separatedBy: "\r\n").contains("Authorization: Bearer synthetic"))
        }
    }

    @Test func anotherCertificateGetsNothing() async throws {
        let accepted = try FileServer.Identity()
        let server = try FileServer(FileServer.Identity()) { _ in (FileServer.reply(), .close) }
        let item = try file("secret", Data("private".utf8))
        for pinned in [accepted.fingerprint, nil] {
            let client = try await client(server, pinned: pinned)
            #expect(await problem { _ = try await client.list("") } == .certificateChanged)
            #expect(await problem { _ = try await client.upload(item) } == .certificateChanged)
            #expect(await problem {
                _ = try await client.download(try remote("a"), in: "", to: Destination(folder: downloads, name: "a", conflict: .stop))
            } == .certificateChanged)
            #expect(await client.startDrop(x: 0, y: 0) == nil)
        }
        #expect(server.requests.isEmpty)
        #expect(here == ["secret"])
    }

    @Test func theAcceptedCertificateWorks() async throws {
        let identity = try FileServer.Identity()
        let server = try FileServer(identity) { _ in (FileServer.reply(200, #"{"entries":[]}"#), .close) }
        #expect(try await client(server, pinned: identity.fingerprint).list("").files.isEmpty)
    }

    @Test(arguments: [301, 302, 307, 308]) func aRedirectIsNotFollowed(status: Int) async throws {
        let other = try FileServer { _ in (FileServer.reply(), .close) }
        let url = try await other.machine().url
        let server = try FileServer { _ in (FileServer.reply(status, "", headers: "Location: \(url)/files/list\r\n"), .close) }
        let client = try await client(server), item = try file("a", Data("x".utf8))
        #expect(await problem { _ = try await client.list("") } != nil)
        #expect(await problem { _ = try await client.upload(item) } != nil)
        #expect(await problem {
            _ = try await client.download(try remote("a"), in: "", to: Destination(folder: downloads, name: "a", conflict: .stop))
        } != nil)
        #expect(other.requests.isEmpty && server.requests.count == 3 && here == ["a"])
    }

    @Test func aPasswordThatWouldAddAHeaderIsNotSent() async throws {
        let server = try FileServer { _ in (FileServer.reply(), .close) }
        let client = try await client(server, password: "a\r\nX: y")
        #expect(await problem { _ = try await client.list("") } == .signInRefused)
        #expect(server.requests.isEmpty)
        #expect("\(MachineAccess(machine: try await server.machine(), password: "synthetic"))" == "MachineAccess")
    }

    // MARK: Downloads

    @Test func aDownloadIsWholeMarkedAndWhereItShouldBe() async throws {
        let server = try FileServer { _ in (FileServer.reply(200, "hello"), .close) }
        let client = try await client(server), meter = TransferMeter()
        let raw = "../../.\u{202E}evil\n.sh"
        let saved = try await client.download(
            try remote(raw), in: "Downloads", to: Destination(folder: downloads, name: raw, conflict: .stop), meter: meter)
        #expect(saved.deletingLastPathComponent().path == downloads.path && here == ["Downloads/_._.._.evil_.sh"])
        #expect(try String(contentsOf: saved, encoding: .utf8) == "hello" && meter.done == 5 && meter.fraction == 1)
        let properties = try saved.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        #expect(properties?[kLSQuarantineAgentNameKey as String] as? String == "voxl")
        #expect(!FileManager.default.isExecutableFile(atPath: saved.path))
    }

    @Test func anotherFileIsOnlyReplacedIfTheUserSaysSo() async throws {
        let server = try FileServer { _ in (FileServer.reply(200, "new"), .close) }
        let client = try await client(server), old = downloads.appending(path: "a.txt")
        try Data("old".utf8).write(to: old)
        // Even a link that leads nowhere has the name.
        try FileManager.default.createSymbolicLink(at: downloads.appending(path: "a 2.txt"), withDestinationURL: home.appending(path: "elsewhere"))
        func save(_ conflict: Destination.Conflict) async throws -> String {
            try await client.download(try remote("a.txt"), in: "", to: Destination(folder: downloads, name: "a.txt", conflict: conflict)).lastPathComponent
        }
        #expect(await problem { _ = try await save(.stop) } != nil)
        #expect(try await save(.keepBoth) == "a 3.txt")
        #expect(try String(contentsOf: old, encoding: .utf8) == "old")
        #expect(try await save(.replace) == "a.txt")
        #expect(try String(contentsOf: old, encoding: .utf8) == "new")
        #expect(here == ["Downloads/a.txt", "Downloads/a 2.txt", "Downloads/a 3.txt"], "nothing went through the link")
    }

    @Test(arguments: [
        "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nhello",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n",
        "HTTP/1.1 200 OK\r\n\r\nhello",
        "HTTP/1.1 404 Not Found\r\nContent-Length: 5\r\n\r\nhello",
        "HTTP/1.1 200 OK\r\nContent-Length: 99999999999999999\r\n\r\nhello",
    ])
    func aPartialDownloadLeavesNothing(answer: String) async throws {
        let server = try FileServer { _ in (Data(answer.utf8), .close) }
        let client = try await client(server)
        #expect(await problem {
            _ = try await client.download(try remote("a"), in: "", to: Destination(folder: downloads, name: "a", conflict: .replace))
        } != nil)
        #expect(here.isEmpty)
    }

    @Test(arguments: [(#"{"entries":[]}"#, TransferProblem.vanished), (#"{"entries":[{"name":"a","dir":false,"size":2,"mtime":2}]}"#, .changed),
                      (#"{"entries":[{"name":"a","dir":false,"size":9,"mtime":1}]}"#, .lostConnection)])
    func aCutOffDownloadSaysWhy(listing: String, expected: TransferProblem) async throws {
        let server = try FileServer {
            $0.target.hasPrefix("/files/list")
                ? (FileServer.reply(200, listing), .close) : (Data("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nhello".utf8), .close)
        }
        let client = try await client(server)
        #expect(await problem {
            _ = try await client.download(try remote("a", size: 9), in: "", to: Destination(folder: downloads, name: "a", conflict: .stop))
        } == expected)
    }

    @Test func cancellingADownloadLeavesNothing() async throws {
        let server = try FileServer { _ in (Data("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhello".utf8), .hold) }
        let client = try await client(server), meter = TransferMeter(), file = try remote("a")
        let destination = Destination(folder: downloads, name: "a", conflict: .stop)
        let task = Task { try await client.download(file, in: "", to: destination, meter: meter) }
        try await until { meter.done == 5 }
        #expect(meter.fraction == 0.5 && here.isEmpty, "not to be seen while it's a part")
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(here.isEmpty)
    }

    @Test func aMachineThatStopsAnsweringIsALostConnection() async throws {
        let server = try FileServer { _ in (Data("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhello".utf8), .hold) }
        let client = try await client(server, patience: .milliseconds(300))
        #expect(await problem { _ = try await client.list("") } == .lostConnection)
    }

    // MARK: Uploads

    private static let uploaded = FileServer.reply(200, #"{"path":"Downloads/a","dropReceipt":"r"}"#)

    @Test(arguments: [0, 1, 20_000_000]) func anUploadArrivesAsItIs(size: Int) async throws {
        let server = try FileServer { _ in (Self.uploaded, .close) }
        var data = Data(count: size)
        for i in stride(from: 0, to: size, by: 4099) { data[i] = UInt8(truncatingIfNeeded: i) }
        let item = try file("a", data), meter = TransferMeter(total: Int64(size))
        #expect(try await client(server).upload(item, meter: meter).path == "Downloads/a")
        let request = try #require(server.requests.first)
        #expect(request.isWhole && request.bodyLength == size && request.bodyDigest == SHA256.hash(data: data).description)
        #expect(meter.done == Int64(size) && meter.fraction == 1)
    }

    @Test func aRefusalInTheMiddleOfAnUploadIsHeard() async throws {
        let server = try FileServer(bodyLimit: 1 << 20) { _ in (FileServer.reply(413, #"{"error":"file is too large"}"#), .close) }
        let item = try file("a", Data(count: 40_000_000)), client = try await client(server)
        #expect(await problem { _ = try await client.upload(item) } == .tooLarge)
        #expect(server.requests.first?.isWhole == false)
    }

    @Test func aFileThatChangesIsNeverSentWhole() async throws {
        let server = try FileServer { _ in (Self.uploaded, .close) }
        let item = try file("a", Data(count: 1000)), open = try UploadFile(item.url)
        // Another file takes the name: the open one is still whole.
        try Data(count: 1000).write(to: item.url, options: .atomic)
        #expect(try open.read(at: 0, most: 4096).count == 1000)

        let edited = try UploadFile(item.url), handle = try FileHandle(forWritingTo: item.url)
        #expect(try edited.read(at: 0, most: 500).count == 500)
        try handle.write(contentsOf: Data([1]))
        #expect(throws: TransferProblem.changed) { try edited.read(at: 500, most: 500) }
        try handle.truncate(atOffset: 100)
        #expect(throws: TransferProblem.changed) { try edited.read(at: 500, most: 500) }

        try FileManager.default.removeItem(at: item.url)
        let client = try await client(server)
        #expect(await problem { _ = try await client.upload(item) } == .vanished)
        #expect(server.requests.isEmpty)
    }

    @Test func onlyWhatWasDroppedIsSent() throws {
        let fm = FileManager.default, folder = home.appending(path: "Photos", directoryHint: .isDirectory)
        try fm.createDirectory(at: folder.appending(path: "a\\b/empty"), withIntermediateDirectories: true)
        try Data("private".utf8).write(to: home.appending(path: "private"))
        try Data("1".utf8).write(to: folder.appending(path: "one"))
        try Data("22".utf8).write(to: folder.appending(path: "a\\b/two"))
        try fm.createSymbolicLink(at: folder.appending(path: "link"), withDestinationURL: home.appending(path: "private"))
        try fm.createSymbolicLink(at: folder.appending(path: "up"), withDestinationURL: home)
        let plan = try UploadPlan([folder], os: "linux")
        #expect(plan.items.map { "\($0.folder)/\($0.name)" } == ["Photos/a_b/two", "Photos/one"])
        #expect(plan.total == 3 && plan.skipped == 2 && plan.emptyFolders == 1 && plan.hasFolders)
        let link = try UploadPlan([folder.appending(path: "link"), folder.appending(path: "up")], os: nil)
        #expect(link.items.isEmpty && link.skipped == 2)
    }

    @Test(arguments: [
        (403, #"{"error":"uploads are disabled"}"#, TransferProblem.turnedOff), (401, "", .signInRefused), (413, "<html>", .tooLarge),
        (507, #"{"error":"cannot write: No space left on device (os error 28)"}"#, .machineIsFull), (404, "", .vanished),
        (500, #"{"error":"a\nb\u202e"}"#, .refused("The machine said: a b ")),
    ])
    func answersBecomeWords(status: Int, body: String, expected: TransferProblem) {
        #expect(TransferProblem(status: status, body: Data(body.utf8)) == expected)
    }
}

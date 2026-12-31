import AppKit
import Network
import Synchronization
import Testing
@testable import VoxlKit
import VoxlProtocol
@testable import Voxl

/// Drops and transfers in the app, with a stand-in server and a fake Keychain.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) final class TransfersTests {
    /// Answers `/ws` with a hello, and file requests as told. Holds on to every connection.
    private final class Server: Sendable {
        private let listener: NWListener
        private let state = Mutex((heads: [String](), sockets: [NWConnection]()))
        /// The heads of the file requests.
        var requests: [String] { state.withLock { $0.heads.filter { !$0.hasPrefix("GET /ws") } } }

        /// `answer` gets a request's first line. Nil leaves it waiting.
        init(answer: @escaping @Sendable (String) -> String?) throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] socket in
                socket.start(queue: .global())
                socket.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { data, _, _, _ in
                    let head = String(decoding: data ?? Data(), as: UTF8.self).components(separatedBy: "\r\n")[0]
                    self?.state.withLock {
                        $0.heads.append(head)
                        $0.sockets.append(socket)
                    }
                    guard let body = answer(head) else { return }
                    socket.send(
                        content: Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8), completion: .idempotent)
                }
            }
            listener.start(queue: .global())
        }

        deinit { listener.cancel() }

        func client() async throws -> FileClient {
            while listener.port == nil || listener.port == .any { try await Task.sleep(for: .milliseconds(5)) }
            let machine = Machine(name: "a", url: URL(string: "http://127.0.0.1:\(listener.port!)")!)
            return FileClient(access: MachineAccess(machine: machine, password: "synthetic"))
        }
    }

    private let folder = FileManager.default.temporaryDirectory.appending(path: "voxl-\(UUID())", directoryHint: .isDirectory)

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    private func until(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    private func file(_ name: String) throws -> URL {
        let url = folder.appending(path: name)
        try Data("hello".utf8).write(to: url)
        return url
    }

    private func remote(_ name: String) throws -> RemoteFile {
        try JSONDecoder().decode(RemoteFile.self, from: Data(#"{"name":"\#(name)","dir":false,"size":5,"mtime":1}"#.utf8))
    }

    private func hello(_ extra: String) throws -> Hello {
        try JSONDecoder().decode(Hello.self, from: Data(#"{"w":100,"h":50,"os":"linux"\#(extra)}"#.utf8))
    }

    @Test func aDropGoesToTheAppUnderThePointerAndSaysSo() async throws {
        let server = try Server { head in
            if head.hasPrefix("POST /files/drop/start ") { return #"{"batch":"b1"}"# }
            if head.hasPrefix("POST /files/drop ") { return #"{"dropped":true}"# }
            return #"{"path":"Downloads/a.txt","dropReceipt":"r1"}"#
        }
        let transfers = Transfers()
        transfers.connect(try await server.client())
        transfers.connected(try hello(#","files":{"upload":true,"dir":"Downloads","drop":true}"#))
        let url = try file("a.txt")
        transfers.upload("a", at: (3, 4)) { ([url], nil) }
        let job = try #require(transfers.jobs.first)
        try await until { !job.isActive }
        if case .done = job.phase {} else { Issue.record("\(job.phase)") }
        #expect(server.requests.map { $0.split(separator: "?")[0].split(separator: " ")[1] } == ["/files/drop/start", "/files/upload", "/files/drop"])

        // A folder's files are only saved.
        transfers.upload("folder", at: (3, 4)) { [folder] in ([folder], nil) }
        try await until { transfers.jobs.allSatisfy { !$0.isActive } }
        #expect(server.requests.filter { $0.hasPrefix("POST /files/drop ") }.count == 1)
    }

    @Test func cancellingOrClosingTheTabEndsEverythingAndLeavesNothing() async throws {
        let server = try Server { _ in nil }
        let transfers = Transfers(), url = try file("a")
        for ends in [{ transfers.stop() }, { transfers.jobs.forEach(transfers.cancel) }] {
            transfers.connect(try await server.client())
            let before = server.requests.count
            transfers.upload("a", at: nil) { ([url], nil) }
            transfers.upload("b", at: nil) { ([url], nil) }
            let destination = Destination(folder: folder, name: "saved", conflict: .stop), file = try remote("x")
            let download = Task { await transfers.download(file, in: "", to: destination) }
            try await until { server.requests.count == before + 2 }
            ends()
            #expect(transfers.jobs.isEmpty)
            #expect(await download.value is CancellationError)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["a"])
            try await Task.sleep(for: .milliseconds(100))
            #expect(server.requests.count == before + 2, "the one that waited never starts")
        }
    }

    @Test func aFileThatCannotBeSentDoesNotHoldUpTheOthers() async throws {
        let server = try Server { _ in #"{"path":"Downloads/a"}"# }
        let good = try file("a"), gone = try file("b"), plan = try UploadPlan([gone, good], os: nil)
        try FileManager.default.removeItem(at: gone)
        let result = try await UploadRun(client: try await server.client(), plan: plan, batch: nil, meter: TransferMeter()).run()
        #expect(result.saved.count == 1 && result.problem == .vanished)
    }

    /// Another app that keeps its promise as AppKit has it: on the queue it's given.
    private final class Promise: NSFilePromiseReceiver {
        let place: URL?
        init(at place: URL? = nil) {
            self.place = place
            super.init()
        }
        required init?(pasteboardPropertyList: Any, ofType type: NSPasteboard.PasteboardType) { nil }
        override var fileNames: [String] { ["a.txt"] }
        override func receivePromisedFiles(
            atDestination folder: URL, options: [AnyHashable: Any], operationQueue: OperationQueue,
            reader: @escaping (URL, (any Error)?) -> Void
        ) {
            let url = place ?? folder.appending(path: "a.txt")
            nonisolated(unsafe) let reader = reader
            operationQueue.addOperation {
                try? Data("hello".utf8).write(to: url)
                reader(url, nil)
            }
        }
    }

    @Test func promisedFilesAreTakenFromTheirOwnFolderOnlyAndDeletedAfter() async throws {
        var promised: PromisedFiles? = try PromisedFiles([Promise()])
        var result: (urls: [URL], keep: ScratchFolder?)? = try await promised!.files()
        let url = try #require(result?.urls.first)
        #expect(try String(contentsOf: url, encoding: .utf8) == "hello" && result?.urls.count == 1)
        (promised, result) = (nil, nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        let elsewhere = try PromisedFiles([Promise(at: folder.appending(path: "private"))])
        await #expect(throws: TransferProblem.vanished) { _ = try await elsewhere.files() }
    }

    @Test func aPointInTheBlackBesideTheDesktopIsNotOnIt() throws {
        let desktop = CGSize(width: 1000, height: 500), view = CGSize(width: 500, height: 500)
        #expect(DropHost.point(NSPoint(x: 250, y: 60), on: desktop, in: view) == nil)
        let point = try #require(DropHost.point(NSPoint(x: 250, y: 250), on: desktop, in: view))
        #expect(point == (500, 250))
        #expect(DropHost.point(.zero, on: .zero, in: view) == nil)
    }
}

extension TransfersTests {
    /// A drag from the Finder, as far as a drop looks at it.
    private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard = NSPasteboard(name: .init("voxl-test-\(UUID())"))
        var draggingSource: Any?
        var draggingLocation = NSPoint(x: 50, y: 25)
        var draggingSourceOperationMask: NSDragOperation = .copy
        var draggingDestinationWindow: NSWindow? { nil }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingSequenceNumber: Int { 1 }
        var draggingFormation = NSDraggingFormation.default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to point: NSPoint) {}
        override func namesOfPromisedFilesDropped(atDestination url: URL) -> [String]? { nil }
        func enumerateDraggingItems(
            options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        func resetSpringLoading() {}
    }

    @Test(arguments: [
        (#","files":{"upload":true,"drop":true}"#, true), (#","files":{"upload":false,"download":true}"#, false), ("", false),
        (#","readOnly":true,"files":{"upload":true}"#, false),
    ])
    func dropsAreRefusedUnlessTheMachineTakesThem(files: String, isTaken: Bool) throws {
        let access = try hello(files).files, drag = Drag()
        #expect(DropHost.accepts(drag, access, takesInput: true) == isTaken)
        #expect(!DropHost.accepts(drag, access, takesInput: false), "not connected, or not on screen")
        drag.draggingSource = FilesTable()
        #expect(!DropHost.accepts(drag, access, takesInput: true), "it's on the machine already")
        drag.draggingSource = nil
        drag.draggingSourceOperationMask = .move
        #expect(!DropHost.accepts(drag, access, takesInput: true))
    }
}

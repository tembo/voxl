import AppKit
import VoxlKit
import VoxlProtocol

/// Around a machine's picture: takes the files dropped on it. AppKit asks this view because
/// the picture itself takes no drops.
@MainActor
final class DropHost: NSView {
    weak var session: MachineSession? {
        didSet { if session !== oldValue { oldValue?.transfers.dropHint = nil } }
    }
    /// The machine is on screen and takes input. Hidden tabs are in the same place, and AppKit
    /// would ask those too.
    var isShown = false {
        didSet {
            guard isShown != oldValue else { return }
            if isShown {
                registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
            } else {
                unregisterDraggedTypes()
                session?.transfers.dropHint = nil
            }
        }
    }

    override var isFlipped: Bool { true }

    /// Nil if the drop is refused.
    private func access(for info: any NSDraggingInfo) -> FileAccess? {
        guard let session, Self.accepts(info, session.fileAccess, takesInput: isShown && session.takesInput) else { return nil }
        return session.fileAccess
    }

    static func accepts(_ info: any NSDraggingInfo, _ access: FileAccess?, takesInput: Bool) -> Bool {
        takesInput && access?.upload == true && info.draggingSourceOperationMask.contains(.copy)
            // Files from the Files panel are on the machine already.
            && !(info.draggingSource is FilesTable)
    }

    private func point(_ info: any NSDraggingInfo) -> (x: Int, y: Int)? {
        guard let session else { return nil }
        let p = convert(info.draggingLocation, from: nil)
        return Self.point(p, on: session.desktop, in: bounds.size)
    }

    /// The desktop's pixel under a point of this view. Nil in the black beside the desktop.
    static func point(_ p: NSPoint, on desktop: CGSize, in size: CGSize) -> (x: Int, y: Int)? {
        guard let fit = DesktopFit(
            desktopWidth: Int(desktop.width), desktopHeight: Int(desktop.height), viewWidth: size.width, viewHeight: size.height),
            (fit.x..<fit.x + fit.width).contains(p.x), (fit.y..<fit.y + fit.height).contains(p.y)
        else { return nil }
        return fit.desktopPoint(x: p.x, y: p.y)
    }

    private func update(_ info: any NSDraggingInfo) -> NSDragOperation {
        guard let access = access(for: info) else {
            session?.transfers.dropHint = nil
            return []
        }
        let hint = access.dropsIntoApps && point(info) != nil
            ? "Drop into the app under the pointer" : "Drop to save in “\(RemotePath.title(access.folder))”"
        if session?.transfers.dropHint != hint { session?.transfers.dropHint = hint }
        return .copy
    }

    override func draggingEntered(_ info: any NSDraggingInfo) -> NSDragOperation { update(info) }
    override func draggingUpdated(_ info: any NSDraggingInfo) -> NSDragOperation { update(info) }
    override func draggingExited(_ info: (any NSDraggingInfo)?) { session?.transfers.dropHint = nil }
    override func draggingEnded(_ info: any NSDraggingInfo) { session?.transfers.dropHint = nil }
    override func prepareForDragOperation(_ info: any NSDraggingInfo) -> Bool { access(for: info) != nil }

    override func performDragOperation(_ info: any NSDraggingInfo) -> Bool {
        guard let access = access(for: info), let session else { return false }
        let point = access.dropsIntoApps ? point(info) : nil
        let pasteboard = info.draggingPasteboard
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty {
            session.transfers.upload(Self.title(urls), at: point) { (urls, nil) }
            return true
        }
        let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        guard !receivers.isEmpty, let promised = try? PromisedFiles(receivers) else { return false }
        session.transfers.upload(receivers.count == 1 ? "file" : "\(receivers.count) files", at: point) { try await promised.files() }
        return true
    }

    static func title(_ urls: [URL]) -> String {
        urls.count == 1 ? "“\(LocalName.clean(urls[0].lastPathComponent))”" : "\(urls.count) items"
    }
}

/// Files another app writes after they were dropped, such as attachments from Mail.
final class PromisedFiles: Sendable {
    private let folder: ScratchFolder
    private let results: AsyncThrowingStream<URL, any Error>
    private let expected: Int

    /// Has to be called during the drop.
    @MainActor init(_ receivers: [NSFilePromiseReceiver]) throws {
        let folder = try ScratchFolder()
        let (results, next) = AsyncThrowingStream<URL, any Error>.makeStream()
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        for receiver in receivers {
            receiver.receivePromisedFiles(atDestination: folder.url, options: [:], operationQueue: queue) { @Sendable url, error in
                // Not on the main thread.
                if let error { next.finish(throwing: error) } else { next.yield(url) }
            }
        }
        self.folder = folder
        self.results = results
        // Known once they've been asked for.
        expected = receivers.reduce(0) { $0 + max($1.fileNames.count, 1) }
    }

    func files() async throws -> (urls: [URL], keep: ScratchFolder?) {
        var urls: [URL] = []
        let inside = folder.url.resolvingSymlinksInPath().path + "/"
        for try await url in results {
            // Only what was written here for this drop, wherever the other app points.
            guard url.resolvingSymlinksInPath().path.hasPrefix(inside) else { throw TransferProblem.vanished }
            urls.append(url)
            if urls.count == expected { break }
        }
        try Task.checkCancellation()
        return (urls, folder)
    }
}

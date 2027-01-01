import Foundation
import VoxlProtocol

/// A file on this Mac while it's sent: read a piece at a time, and exactly as it was when it
/// was opened or not at all.
final class UploadFile: Sendable {
    let size: Int64
    private let file: Int32
    private let version: Version

    private struct Version: Equatable {
        let size: Int64, seconds: Int, nanoseconds: Int
        init(_ s: stat) {
            size = s.st_size
            seconds = s.st_mtimespec.tv_sec
            nanoseconds = s.st_mtimespec.tv_nsec
        }
    }

    init(_ url: URL) throws {
        // Not through a link, which could lead to a file nobody dropped. Without O_NONBLOCK a
        // pipe would stop this until something writes to it.
        file = open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw errno == ENOENT ? TransferProblem.vanished : TransferProblem(errno: errno) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(file)
            throw TransferProblem.local("It isn’t a file.")
        }
        version = Version(info)
        size = info.st_size
    }

    deinit { close(file) }

    /// Throws if the file changed. That's found out before the last piece is sent, so the
    /// machine never gets a whole file that's a mix of two.
    func read(at offset: Int64, most: Int) throws -> Data {
        let count = Int(min(Int64(most), size - offset))
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { pread(file, $0.baseAddress, count, offset) }
        guard read >= 0 else { throw TransferProblem(errno: errno) }
        guard read > 0 else { throw TransferProblem.changed }
        if offset + Int64(read) == size {
            var now = stat()
            guard fstat(file, &now) == 0, Version(now) == version else { throw TransferProblem.changed }
        }
        return read == count ? data : data.prefix(read)
    }
}

/// The files in what the user dropped, and nothing else: links aren't followed.
public struct UploadPlan: Sendable {
    public struct Item: Equatable, Sendable {
        public let url: URL
        /// Its name on the machine, and the folder it goes in there, "" for the upload folder.
        public let name: String
        public let folder: String
        public let size: Int64
    }

    public private(set) var items: [Item] = []
    /// Links, and things like sockets.
    public private(set) var skipped = 0
    /// Folders with nothing in them, which voxl can't make.
    public private(set) var emptyFolders = 0
    /// Some of it was in a folder, so it can't be handed to an app.
    public private(set) var hasFolders = false
    public var total: Int64 { items.reduce(0) { $0 + $1.size } }

    /// Looks through folders, so not for the main thread. Throws when its task is cancelled.
    public init(_ dropped: [URL], os: String?) throws {
        for url in dropped { try add(url, to: "", os) }
    }

    private mutating func add(_ url: URL, to folder: String, _ os: String?) throws {
        try Task.checkCancellation()
        let path = url.path(percentEncoded: false)
        var info = stat()
        // A trailing slash would follow a link.
        guard lstat(path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path, &info) == 0 else {
            throw errno == ENOENT ? TransferProblem.vanished : TransferProblem(errno: errno)
        }
        let name = RemoteName.clean(url.lastPathComponent, os: os)
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            items.append(Item(url: url, name: name, folder: folder, size: info.st_size))
        case S_IFDIR:
            hasFolders = true
            let inside = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            if inside.isEmpty { emptyFolders += 1 }
            for child in inside.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                try add(child, to: RemotePath.join(folder, name), os)
            }
        default:
            skipped += 1
        }
    }
}

import CoreServices
import Foundation
import Synchronization
import VoxlProtocol

/// A private folder for files that aren't whole yet. It goes away with its owner, or at the
/// latest when the app quits.
public final class ScratchFolder: Sendable {
    private static let all = Mutex<Set<URL>>([])
    public let url: URL

    /// On the same disk as `folder`, so that a finished file can move there in one step.
    public init(for folder: URL = .homeDirectory) throws {
        url = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        _ = Self.all.withLock { [url] in $0.insert(url) }
    }

    deinit { remove() }

    public func remove() {
        guard Self.all.withLock({ [url] in $0.remove(url) }) != nil else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// For when the app quits, which runs no `deinit`.
    public static func removeAll() {
        let left = all.withLock { all in
            defer { all = [] }
            return all
        }
        for url in left { try? FileManager.default.removeItem(at: url) }
    }
}

/// Where a download goes: one plain name in one folder.
public struct Destination: Equatable, Sendable {
    public enum Conflict: Sendable {
        /// Fails, and leaves the other file alone.
        case stop
        /// Takes the next free name: "name 2.ext".
        case keepBoth
        /// The user agreed to lose the other file.
        case replace
    }

    public let folder: URL
    public let name: String
    public var conflict: Conflict

    /// `name` may come from the machine: it's cleaned here, whoever calls.
    public init(folder: URL, name: String, conflict: Conflict) {
        self.folder = folder
        self.name = LocalName.clean(name)
        self.conflict = conflict
    }

    public var url: URL { folder.appending(path: name, directoryHint: .notDirectory) }
    /// Something has the name, be it a link that leads nowhere.
    public var isTaken: Bool {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) == 0
    }
}

/// A download on its way to disk. Until `finish` it's out of sight in a scratch folder, so
/// nobody takes a part for the whole.
final class PartialFile: Sendable {
    private let destination: Destination
    private let scratch: ScratchFolder
    private let url: URL
    private let file: Int32
    private let isOpen = Mutex(true)

    init(for destination: Destination) throws {
        self.destination = destination
        do { scratch = try ScratchFolder(for: destination.folder) } catch { throw TransferProblem(error) }
        url = scratch.url.appending(path: "download", directoryHint: .notDirectory)
        file = open(url.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw TransferProblem(errno: errno) }
        // From the start, so that there's no moment without it. macOS checks a file with this
        // mark before it's opened for the first time.
        var marked = url
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
            kLSQuarantineAgentNameKey as String: "voxl",
        ]
        do { try marked.setResourceValues(values) } catch {
            close(file)
            throw TransferProblem.local("The download couldn’t be marked as coming from another computer.")
        }
    }

    deinit { closeFile() }

    private func closeFile() {
        let wasOpen = isOpen.withLock { open in
            defer { open = false }
            return open
        }
        if wasOpen { close(file) }
    }

    /// Whether this much more fits on the disk, so that one that doesn't isn't even started.
    func reserve(_ bytes: Int64) throws {
        var disk = statfs()
        guard fstatfs(file, &disk) == 0 else { return }
        if UInt64(disk.f_bavail) * UInt64(disk.f_bsize) < UInt64(bytes) { throw TransferProblem.macIsFull }
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let n = Darwin.write(file, bytes.baseAddress! + done, bytes.count - done)
                if n < 0, errno == EINTR { continue }
                guard n >= 0 else { throw TransferProblem(errno: errno) }
                done += n
            }
        }
    }

    /// Moves the whole file to its place in one step, and returns where that is.
    func finish() throws -> URL {
        guard fsync(file) == 0, fchmod(file, 0o644) == 0 else { throw TransferProblem(errno: errno) }
        closeFile()
        var target = destination
        if destination.conflict == .replace {
            guard rename(path(url), path(target.url)) == 0 else { throw TransferProblem(errno: errno) }
            return target.url
        }
        for n in 2...1000 {
            if try move(to: target.url) { return target.url }
            guard destination.conflict == .keepBoth else { break }
            target = Destination(folder: destination.folder, name: LocalName.numbered(destination.name, n), conflict: .keepBoth)
        }
        throw TransferProblem.local("There’s already a file with that name.")
    }

    /// False if something has the name already. That's left alone, even if it came just now.
    private func move(to target: URL) throws -> Bool {
        if renamex_np(path(url), path(target), UInt32(RENAME_EXCL)) == 0 { return true }
        if errno == EEXIST { return false }
        guard errno == ENOTSUP || errno == EINVAL else { throw TransferProblem(errno: errno) }
        // Some disks, such as FAT ones, can't do that. Take the name with an empty file first.
        let taken = open(path(target), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard taken >= 0 else {
            if errno == EEXIST { return false }
            throw TransferProblem(errno: errno)
        }
        close(taken)
        guard rename(path(url), path(target)) == 0 else {
            let problem = TransferProblem(errno: errno)
            unlink(path(target))
            throw problem
        }
        return true
    }

    private func path(_ url: URL) -> String { url.path(percentEncoded: false) }
}

import Foundation

/// What a machine lets viewers do with files, from its hello.
public struct FileAccess: Decodable, Equatable, Sendable {
    public let upload: Bool
    public let download: Bool
    /// The upload folder, below the shared one.
    public let folder: String
    /// It can hand uploaded files to the app under the pointer (Linux with X11).
    public let dropsIntoApps: Bool

    private enum CodingKeys: String, CodingKey { case upload, download, dir, drop }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        upload = try c.decodeIfPresent(Bool.self, forKey: .upload) ?? false
        download = try c.decodeIfPresent(Bool.self, forKey: .download) ?? false
        folder = try c.decodeIfPresent(String.self, forKey: .dir) ?? ""
        dropsIntoApps = try c.decodeIfPresent(Bool.self, forKey: .drop) ?? false
    }

    private init(download: Bool, folder: String) {
        (upload, self.download, self.folder, dropsIntoApps) = (false, download, folder, false)
    }

    /// For a machine that's only for watching, whatever else it says.
    var withoutUploads: FileAccess { FileAccess(download: download, folder: folder) }
}

/// A file or folder on a machine.
public struct RemoteFile: Decodable, Equatable, Sendable {
    /// As the machine has it, for asking for it. Show and save it as `LocalName.clean`.
    public let name: String
    public let isFolder: Bool
    public let size: Int64
    /// Milliseconds since 1970.
    public let modified: Double

    private enum CodingKeys: String, CodingKey { case name, isFolder = "dir", size, modified = "mtime" }
}

/// `/files/list`: a folder's contents.
public struct RemoteFolder: Decodable, Equatable, Sendable {
    /// voxl lists no more than this.
    public static let limit = 5000
    /// Folders by name, then files with the newest first.
    public let files: [RemoteFile]
    public let isCutShort: Bool

    private enum CodingKeys: String, CodingKey { case entries }

    public init(from decoder: Decoder) throws {
        let all = try decoder.container(keyedBy: CodingKeys.self).decode([RemoteFile].self, forKey: .entries)
        isCutShort = all.count >= Self.limit
        files = all
            .filter { !$0.name.isEmpty && !$0.name.contains("/") && $0.name != "." && $0.name != ".." }
            .sorted {
                if $0.isFolder != $1.isFolder { return $0.isFolder }
                if !$0.isFolder, $0.modified != $1.modified { return $0.modified > $1.modified }
                return $0.name.compare($1.name, options: [.caseInsensitive, .numeric]) == .orderedAscending
            }
    }
}

/// A path on a machine, below its shared folder. "" is that folder.
public enum RemotePath {
    public static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }
    public static func parent(_ path: String) -> String { path.split(separator: "/").dropLast().joined(separator: "/") }
    /// The folder's name, to show.
    public static func title(_ path: String) -> String { path.split(separator: "/").last.map { LocalName.clean(String($0)) } ?? "Home" }
}

/// One request to voxl's file API (src/files.rs, src/file_drop.rs). It has no place for a
/// password: that's added to the head when it's sent, and only there.
public struct FileRequest: Equatable, Sendable {
    public let method: String
    /// Path and query.
    public let target: String
    public let headers: [String]
    /// A small body. An upload's comes from its file instead.
    public let body: Data
    public let length: Int64

    private init(_ method: String, _ path: String, _ query: [(String, String)] = [], headers: [String] = [], body: Data = Data(), length: Int64? = nil) {
        self.method = method
        let pairs = query.map { "\($0.0)=\(Self.encode($0.1))" }.joined(separator: "&")
        target = pairs.isEmpty ? path : "\(path)?\(pairs)"
        self.headers = headers
        self.body = body
        self.length = length ?? Int64(body.count)
    }

    /// voxl refuses uploads and drops without it, so that web pages can't make any.
    private static let isUpload = "X-Voxl-Upload: 1"

    public static func list(_ path: String) -> FileRequest { FileRequest("GET", "/files/list", [("path", path)]) }
    public static func download(_ path: String) -> FileRequest { FileRequest("GET", "/files/download", [("path", path)]) }

    /// Into the machine's upload folder, in a folder inside that if `sub` isn't empty.
    public static func upload(_ name: String, sub: String, length: Int64, batch: String?) -> FileRequest {
        // The batch is the machine's own, but nothing it sends may add a header.
        let batch = batch.flatMap { isToken($0) ? "X-Voxl-Drop-Batch: \($0)" : nil }
        return FileRequest(
            "PUT", "/files/upload", [("name", name)] + (sub.isEmpty ? [] : [("sub", sub)]),
            headers: [isUpload, "Content-Type: application/octet-stream"] + [batch].compactMap { $0 }, length: length)
    }

    /// Notes the app under a point of the desktop, for the files that follow.
    public static func startDrop(x: Int, y: Int) -> FileRequest { json("/files/drop/start", ["x": x, "y": y]) }

    public static func finishDrop(_ batch: String, receipts: [String]) -> FileRequest {
        struct Handoff: Encodable { let batch: String, receipts: [String] }
        return json("/files/drop", Handoff(batch: batch, receipts: receipts))
    }

    private static func json(_ path: String, _ body: some Encodable) -> FileRequest {
        FileRequest("POST", path, headers: [isUpload, "Content-Type: application/json"], body: (try? JSONEncoder().encode(body)) ?? Data())
    }

    private static func isToken(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 128 && s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    private static func encode(_ value: String) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: plain) ?? ""
    }

    /// The request's first bytes. `authorization` is a whole header line, or nil.
    public func head(host: String, authorization: String?) -> Data {
        var lines = ["\(method) \(target) HTTP/1.1", "Host: \(host)", "Connection: close", "Accept-Encoding: identity"]
        if let authorization { lines.append(authorization) }
        lines += headers
        if method != "GET" { lines.append("Content-Length: \(length)") }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }
}

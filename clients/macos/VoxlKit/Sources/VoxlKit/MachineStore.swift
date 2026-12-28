import Foundation

/// A machine the user added. Its password is in the Keychain, never here.
public struct Machine: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    /// The server's base URL.
    public var url: URL
    /// SHA-256 of the self-signed certificate the user chose to trust.
    public var certificate: String?
    /// The server's platform from its last hello, known before it answers again.
    public var os: String?

    public init(id: UUID = UUID(), name: String, url: URL, certificate: String? = nil, os: String? = nil) {
        self.id = id
        self.name = name
        self.url = url
        self.certificate = certificate
        self.os = os
    }
}

/// Everything the app remembers between launches, except secrets.
public struct Library: Codable, Equatable, Sendable {
    /// For telling apart file formats later.
    public var version = 1
    public var machines: [Machine] = []
    /// Machines with a tab, in tab order.
    public var tabs: [UUID] = []
    public var selected: UUID?

    public init() {}
}

/// Keeps the library in a JSON file, with the previous version beside it as a backup.
public struct MachineStore: Sendable {
    private let file: URL
    private var backup: URL { file.appendingPathExtension("backup") }

    public init(directory: URL) {
        file = directory.appendingPathComponent("machines.json")
    }

    public static var standard: MachineStore {
        MachineStore(directory: URL.applicationSupportDirectory.appending(path: "Voxl", directoryHint: .isDirectory))
    }

    /// The saved library, the backup if that can't be read, or an empty one.
    public func load() -> Library {
        for url in [file, backup] {
            if let data = try? Data(contentsOf: url), let library = try? JSONDecoder().decode(Library.self, from: data) {
                return library
            }
        }
        return Library()
    }

    public func save(_ library: Library) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Only a readable file replaces the backup.
        if let old = try? Data(contentsOf: file), (try? JSONDecoder().decode(Library.self, from: old)) != nil {
            try? old.write(to: backup, options: .atomic)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(library).write(to: file, options: .atomic)
    }
}

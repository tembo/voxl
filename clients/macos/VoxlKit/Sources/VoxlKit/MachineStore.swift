import Foundation
import VoxlProtocol

/// A machine the user added. Its password or device key is in the Keychain, never here.
public struct Machine: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    /// The server's base URL.
    public var url: URL
    /// SHA-256 of the self-signed certificate the user chose to trust. A device key goes by the
    /// one it's stored with instead.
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

    /// Adds or changes a machine. A nil credential leaves the saved one alone. Changes nothing
    /// if the credential can't be saved.
    public mutating func save(_ machine: Machine, credential: Credential?, in secrets: any SecretStore) throws {
        if let credential { try secrets.setCredential(credential, for: machine.id) }
        if let i = machines.firstIndex(where: { $0.id == machine.id }) {
            machines[i] = machine
        } else {
            machines.append(machine)
        }
    }

    /// Saves a machine this Mac was paired with, after Done. Its key replaces the password or
    /// key it had. That's the machine the user asked to pair, if it was a saved one. Otherwise
    /// it's the one at this address, or one with the same certificate and port, whose address
    /// has changed. Changes nothing if the key can't be saved.
    public mutating func pair(_ paired: Pairing.Result, in secrets: any SecretStore) throws -> Machine {
        let (target, url, key) = (paired.target, paired.url, paired.key)
        let saved = machines.first { $0.id == target.existing }
            ?? machines.first { target.address.matches($0.url) || ServerAddress(url.absoluteString)?.matches($0.url) == true }
            ?? machines.first { $0.certificate == key.certificate && $0.url.port == url.port }
        var machine = saved ?? Machine(name: target.name, url: url)
        machine.url = url
        machine.certificate = key.certificate
        try save(machine, credential: .deviceKey(key), in: secrets)
        return machine
    }

    /// Accepts a machine's new certificate. The password has no part in it.
    public mutating func trust(_ fingerprint: String, for id: UUID) -> Machine? {
        guard let i = machines.firstIndex(where: { $0.id == id }) else { return nil }
        machines[i].certificate = fingerprint
        return machines[i]
    }

    /// Forgets a machine and its password or key. Keeps both if that can't be deleted.
    public mutating func remove(_ id: UUID, in secrets: any SecretStore) throws {
        try secrets.setCredential(.password(""), for: id)
        machines.removeAll { $0.id == id }
    }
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

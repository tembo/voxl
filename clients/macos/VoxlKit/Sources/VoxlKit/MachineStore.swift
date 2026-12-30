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
    /// Open machines, in tab order. Those with a window of their own keep their place.
    public var tabs: [UUID] = []
    /// The main window's tab. Never one with a window of its own.
    public var selected: UUID?
    /// Machines with a window of their own. Not saved, so they're tabs at the next launch.
    public private(set) var expanded: [UUID] = []

    private enum CodingKeys: CodingKey { case version, machines, tabs, selected }

    public init() {}

    /// The tabs in the main window.
    public var shown: [UUID] { tabs.filter { !expanded.contains($0) } }

    /// Gives a tab a window of its own. The main window goes on with the one beside it.
    public mutating func expand(_ id: UUID) {
        guard let i = shown.firstIndex(of: id) else { return }
        expanded.append(id)
        if selected == id { selectNeighbour(of: i) }
    }

    /// Makes it a tab again, where it was. The main window stays with the tab it shows.
    public mutating func putBack(_ id: UUID) {
        guard let i = expanded.firstIndex(of: id) else { return }
        expanded.remove(at: i)
        if selected == nil { selected = id }
    }

    /// Closes a tab, or a machine with a window of its own.
    public mutating func close(_ id: UUID) {
        let i = shown.firstIndex(of: id)
        tabs.removeAll { $0 == id }
        expanded.removeAll { $0 == id }
        if let i, selected == id { selectNeighbour(of: i) }
    }

    /// Moves a tab among those in the main window. The others' places stay theirs.
    public mutating func moveTab(_ id: UUID, to index: Int) {
        var order = shown
        guard let i = order.firstIndex(of: id), i != index, order.indices.contains(index) else { return }
        order.insert(order.remove(at: i), at: index)
        var next = order.makeIterator()
        tabs = tabs.map { expanded.contains($0) ? $0 : next.next()! }
    }

    /// The tab that was at `index` is gone.
    private mutating func selectNeighbour(of index: Int) {
        let shown = shown
        selected = shown.isEmpty ? nil : shown[min(index, shown.count - 1)]
    }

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
    /// it's the one saved at the address and port that paired. One with the same certificate
    /// elsewhere may be another machine, made from the same disk image, so it's left alone.
    /// Changes nothing if the key can't be saved.
    public mutating func pair(_ paired: Pairing.Result, in secrets: any SecretStore) throws -> Machine {
        let (target, url, key) = (paired.target, paired.url, paired.key)
        let saved = machines.first { $0.id == target.existing }
            ?? machines.first { target.address.names($0.url, at: url) || ServerAddress(url.absoluteString)?.matches($0.url) == true }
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

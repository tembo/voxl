import Observation
import SwiftUI
import VoxlKit
import VoxlProtocol

/// The saved machines, the open tabs, and a session for each of those.
@MainActor @Observable
final class AppModel {
    private(set) var library: Library
    private(set) var sessions: [UUID: MachineSession] = [:]

    private let network = NearbyMachines()
    @ObservationIgnored private let store: MachineStore

    init(store: MachineStore = .standard) {
        self.store = store
        library = store.load()
        let known = Set(library.machines.map(\.id))
        library.tabs.removeAll { !known.contains($0) }
    }

    var machines: [Machine] { library.machines }

    /// Machines announcing themselves on this network that aren't saved yet.
    var nearby: [NearbyMachine] { network.machines.filter { machine(at: $0.address) == nil } }

    func machine(at address: ServerAddress) -> Machine? { library.machines.first { address.matches($0.url) } }

    func lookForMachines() { network.start() }

    // MARK: Tabs

    var tabs: [MachineSession] { library.tabs.compactMap { sessions[$0] } }
    var selected: MachineSession? { library.selected.flatMap { sessions[$0] } }

    /// Reopens the tabs of the last launch.
    func restore() {
        for machine in library.tabs.compactMap({ id in library.machines.first { $0.id == id } }) { startSession(machine) }
        if selected == nil { library.selected = library.tabs.first }
    }

    /// Shows a machine, in a new tab if it isn't open.
    func select(_ id: UUID) {
        guard library.selected != id || sessions[id] == nil,
              let machine = library.machines.first(where: { $0.id == id })
        else { return }
        if sessions[id] == nil {
            startSession(machine)
            library.tabs.append(id)
        }
        library.selected = id
        save()
    }

    /// Selects the tab this many places further on, going around at the ends.
    func selectTab(offset: Int) {
        let tabs = library.tabs
        guard let i = tabs.firstIndex(where: { $0 == library.selected }) else { return }
        select(tabs[(i + offset + tabs.count) % tabs.count])
    }

    /// Closes the tab and disconnects. The machine stays in the switcher.
    func close(_ id: UUID) {
        guard let i = library.tabs.firstIndex(of: id) else { return }
        library.tabs.remove(at: i)
        if library.selected == id {
            library.selected = library.tabs.isEmpty ? nil : library.tabs[min(i, library.tabs.count - 1)]
        }
        sessions.removeValue(forKey: id)?.stop()
        save()
    }

    func moveTab(_ id: UUID, to index: Int) {
        guard let i = library.tabs.firstIndex(of: id), i != index, library.tabs.indices.contains(index) else { return }
        library.tabs.insert(library.tabs.remove(at: i), at: index)
        save()
    }

    // MARK: Machines

    /// Saves a new or changed machine, reconnecting if it's open. False if the Keychain
    /// refused the password, in which case nothing changed.
    func save(_ machine: Machine, password: String) -> Bool {
        guard Secrets.setPassword(password, for: machine.id) else { return false }
        if let i = library.machines.firstIndex(where: { $0.id == machine.id }) {
            library.machines[i] = machine
            sessions[machine.id]?.connect(to: machine, password: password)
        } else {
            library.machines.append(machine)
        }
        save()
        return true
    }

    func remove(_ id: UUID) {
        close(id)
        library.machines.removeAll { $0.id == id }
        Secrets.setPassword("", for: id)
        save()
    }

    func setPassword(_ password: String, for id: UUID) {
        guard let machine = library.machines.first(where: { $0.id == id }) else { return }
        _ = save(machine, password: password)
    }

    /// The user accepted the certificate the machine shows now.
    func trust(_ fingerprint: String, for id: UUID) {
        guard var machine = library.machines.first(where: { $0.id == id }) else { return }
        machine.certificate = fingerprint
        _ = save(machine, password: Secrets.password(for: id) ?? "")
    }

    private func startSession(_ machine: Machine) {
        let id = machine.id
        let session = MachineSession(machine: machine)
        session.onPlatform = { [weak self] os in
            guard let self, let i = library.machines.firstIndex(where: { $0.id == id }), library.machines[i].os != os
            else { return }
            library.machines[i].os = os
            save()
        }
        sessions[id] = session
        Task {
            // Off the main thread: the Keychain may stop to ask the user first.
            let password = await Task.detached { Secrets.password(for: id) }.value ?? ""
            // Unless the tab was closed, or a new password was saved, in the meantime.
            if sessions[id] === session, !session.isStarted { session.connect(to: machine, password: password) }
        }
    }

    private func save() {
        do { try store.save(library) } catch { NSLog("voxl Desktop: couldn't save the machine list: %@", "\(error)") }
    }
}

/// A machine with a tab: its connection and its picture.
@MainActor @Observable
final class MachineSession: Identifiable {
    private(set) var machine: Machine
    private(set) var state = ConnectionState.connecting
    /// A picture has been shown.
    private(set) var hasPicture = false
    /// The desktop's size in pixels, once known.
    private(set) var desktop = CGSize(width: 16, height: 10)

    @ObservationIgnored let view = StreamView()
    @ObservationIgnored var onPlatform: ((String) -> Void)?
    @ObservationIgnored private var connection: MachineConnection?
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored private var isVisible = false

    nonisolated let id: UUID

    init(machine: Machine) {
        self.machine = machine
        id = machine.id
        view.onFirstFrame = { [weak self] in self?.hasPicture = true }
    }

    var isStarted: Bool { connection != nil }
    var isLive: Bool { state == .connected && hasPicture }

    func connect(to machine: Machine, password: String) {
        stop()
        self.machine = machine
        state = .connecting
        let connection = MachineConnection(machine: machine, password: password, onFrame: view.renderer.show)
        self.connection = connection
        view.send = { [weak connection] in connection?.send($0) }
        events = Task { [weak self] in
            for await event in connection.events { self?.handle(event) }
        }
        let visible = isVisible
        Task {
            await connection.setVideo(visible)
            await connection.start()
        }
    }

    func stop() {
        view.releaseKeys()
        view.send = nil
        events?.cancel()
        if let connection { Task { await connection.stop() } }
        connection = nil
    }

    func setVisible(_ on: Bool) {
        guard isVisible != on else { return }
        isVisible = on
        if !on { view.releaseKeys() }
        if let connection { Task { await connection.setVideo(on) } }
    }

    func retry() {
        if let connection { Task { await connection.retryNow() } }
    }

    private func handle(_ event: MachineConnection.Event) {
        switch event {
        case .state(let new):
            state = new
        case .hello(let hello):
            view.show(hello)
            desktop = CGSize(width: hello.width, height: hello.height)
            if let os = hello.os { onPlatform?(os) }
        case .cursor(let image):
            view.setCursor(image)
        }
    }
}

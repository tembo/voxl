import Observation
import SwiftUI
import VoxlKit
import VoxlProtocol

/// What the window shows: the machines, their tabs, and which one is on screen.
@MainActor @Observable
final class AppModel {
    private(set) var library: Library
    private(set) var sessions: [UUID: MachineSession] = [:]
    /// The card for adding a machine, or changing one.
    var editor: Editor?
    var isSwitcherShown = false

    enum Editor: Equatable {
        case add
        case edit(UUID)
    }

    @ObservationIgnored private let store: MachineStore

    init(store: MachineStore = .standard) {
        self.store = store
        library = store.load()
        let known = Set(library.machines.map(\.id))
        library.tabs.removeAll { !known.contains($0) }
        for id in library.tabs { openSession(id) }
        let selected = library.selected.flatMap { library.tabs.contains($0) ? $0 : nil } ?? library.tabs.first
        library.selected = nil
        select(selected)
    }

    var machines: [Machine] { library.machines }
    var tabs: [MachineSession] { library.tabs.compactMap { sessions[$0] } }
    var selectedID: UUID? { library.selected }
    var selected: MachineSession? { library.selected.flatMap { sessions[$0] } }

    // MARK: Tabs

    /// Shows a machine, opening a tab for it if it has none.
    func show(_ id: UUID) {
        if sessions[id] == nil {
            guard library.machines.contains(where: { $0.id == id }) else { return }
            library.tabs.append(id)
            openSession(id)
        }
        select(id)
    }

    func select(_ id: UUID?) {
        guard id != library.selected else { return }
        // The one being left goes quiet first: no held keys, no video.
        selected?.setVisible(false)
        withAnimation(.snappy(duration: 0.22)) { library.selected = id }
        selected?.setVisible(true)
        save()
    }

    func select(tab index: Int) {
        if library.tabs.indices.contains(index) { select(library.tabs[index]) }
    }

    /// The next or previous tab, wrapping around.
    func step(_ by: Int) {
        guard let id = library.selected, let i = library.tabs.firstIndex(of: id) else { return }
        select(library.tabs[(i + by + library.tabs.count) % library.tabs.count])
    }

    /// Disconnects and removes the tab. The machine stays in the switcher.
    func close(_ id: UUID) {
        guard let i = library.tabs.firstIndex(of: id) else { return }
        if library.selected == id {
            let rest = library.tabs.filter { $0 != id }
            select(rest.isEmpty ? nil : rest[min(i, rest.count - 1)])
        }
        withAnimation(.snappy(duration: 0.22)) { library.tabs.removeAll { $0 == id } }
        sessions.removeValue(forKey: id)?.stop()
        save()
    }

    func moveTab(_ id: UUID, to index: Int) {
        guard let from = library.tabs.firstIndex(of: id), from != index, library.tabs.indices.contains(index) else { return }
        withAnimation(.snappy(duration: 0.22)) { library.tabs.insert(library.tabs.remove(at: from), at: index) }
    }

    // MARK: Machines

    /// Saves a new or changed machine and connects to it. False if the Keychain refused the
    /// password, in which case nothing changed.
    func save(_ machine: Machine, password: String) -> Bool {
        guard Secrets.setPassword(password, for: machine.id) else { return false }
        if let i = library.machines.firstIndex(where: { $0.id == machine.id }) {
            library.machines[i] = machine
            sessions[machine.id]?.connect(to: machine, password: password)
        } else {
            library.machines.append(machine)
        }
        show(machine.id)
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

    private func openSession(_ id: UUID) {
        guard let machine = library.machines.first(where: { $0.id == id }) else { return }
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

    func save() {
        do { try store.save(library) } catch { NSLog("voxl Desktop: couldn't save the machine list: %@", "\(error)") }
    }
}

/// A machine with a tab: its connection and its picture.
@MainActor @Observable
final class MachineSession: Identifiable {
    private(set) var machine: Machine
    private(set) var state = ConnectionState.connecting
    /// A picture has been shown, so there's something to keep behind a message.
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
            withAnimation(.smooth(duration: 0.25)) { state = new }
            view.acceptsInput = new == .connected
        case .hello(let hello):
            view.show(hello)
            desktop = CGSize(width: hello.width, height: hello.height)
            if let os = hello.os { onPlatform?(os) }
        case .cursor(let image):
            view.setCursor(image)
        }
    }
}

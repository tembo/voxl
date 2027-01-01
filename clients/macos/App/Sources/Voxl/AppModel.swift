import Observation
import SwiftUI
import VoxlKit
import VoxlProtocol

/// The saved machines, the open tabs, and a session for each of those.
@MainActor @Observable
final class AppModel {
    private(set) var library: Library
    private(set) var sessions: [UUID: MachineSession] = [:]
    /// The overview is open: no machine in any window gets the mouse or keyboard.
    var isShowingAll = false
    /// The Files panel is open.
    var isShowingFiles = false

    @ObservationIgnored private let store: MachineStore
    @ObservationIgnored let secrets: any SecretStore
    @ObservationIgnored let microphone: Microphone

    init(store: MachineStore = .standard, secrets: any SecretStore = Keychain(), microphone: Microphone = Microphone()) {
        self.store = store
        self.secrets = secrets
        self.microphone = microphone
        library = store.load()
        let known = Set(library.machines.map(\.id))
        library.tabs.removeAll { !known.contains($0) }
    }

    var machines: [Machine] { library.machines }

    // MARK: Tabs

    var tabs: [MachineSession] { library.shown.compactMap { sessions[$0] } }
    /// The machines with a window of their own.
    var expanded: [MachineSession] { library.expanded.compactMap { sessions[$0] } }
    var selected: MachineSession? { library.selected.flatMap { sessions[$0] } }

    /// Reopens the tabs of the last launch.
    func restore() {
        for machine in library.tabs.compactMap({ id in library.machines.first { $0.id == id } }) { startSession(machine) }
        if selected == nil { library.selected = library.tabs.first }
    }

    /// Shows a machine, in a new tab if it isn't open.
    func select(_ id: UUID) {
        guard library.selected != id || sessions[id] == nil, !library.expanded.contains(id),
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
        let tabs = library.shown
        guard let i = tabs.firstIndex(where: { $0 == library.selected }) else { return }
        select(tabs[(i + offset + tabs.count) % tabs.count])
    }

    /// Closes the tab and disconnects. The machine stays in the switcher.
    func close(_ id: UUID) {
        guard library.tabs.contains(id) else { return }
        library.close(id)
        sessions.removeValue(forKey: id)?.stop()
        save()
    }

    func moveTab(_ id: UUID, to index: Int) {
        library.moveTab(id, to: index)
        save()
    }

    /// Moves a machine to a window of its own, or back. Its session goes on as it is.
    func expand(_ id: UUID) {
        library.expand(id)
        save()
    }

    func putBack(_ id: UUID) {
        library.putBack(id)
        save()
    }

    // MARK: Machines

    /// Saves a new or changed machine, reconnecting if it's open. A nil password leaves the
    /// saved one alone. Changes nothing if the Keychain refuses.
    func save(_ machine: Machine, password: String?) throws {
        try library.save(machine, password: password, in: secrets)
        reconnect(machine, password: password)
        save()
    }

    /// Deletes a machine and its password. Changes nothing if the Keychain refuses.
    func remove(_ id: UUID) throws {
        try library.remove(id, in: secrets)
        UserDefaults.standard.removeObject(forKey: MachineSession.sharpeningKey(id))
        close(id)
        save()
    }

    func setPassword(_ password: String, for id: UUID) throws {
        guard let machine = library.machines.first(where: { $0.id == id }) else { return }
        try save(machine, password: password)
    }

    /// The user accepted the certificate the machine shows now.
    func trust(_ fingerprint: String, for id: UUID) {
        guard let machine = library.trust(fingerprint, for: id) else { return }
        reconnect(machine, password: nil)
        save()
    }

    private func reconnect(_ machine: Machine, password: String?) {
        guard let session = sessions[machine.id] else { return }
        if let password = password ?? session.password {
            session.connect(to: machine, password: password)
        } else {
            loadPassword(for: session)
        }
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
        session.loadPassword = { [weak self, weak session] in
            if let self, let session { loadPassword(for: session) }
        }
        session.onMicrophoneLost = { [weak self, weak session] loss in
            if let self, let session { microphone.lost(by: session, loss) }
        }
        sessions[id] = session
        loadPassword(for: session)
    }

    /// Gets the password from the Keychain, then connects. Not without one if it can't be read.
    private func loadPassword(for session: MachineSession) {
        let id = session.id
        library.machines.first { $0.id == id }.map(session.waitForPassword)
        Task { [secrets] in
            // Off the main thread: the Keychain may stop to ask the user first.
            let password = await Task.detached { Result { try secrets.password(for: id) } }.value
            // Unless the tab was closed, or a new password was saved, in the meantime.
            guard sessions[id] === session, !session.isStarted,
                  let machine = library.machines.first(where: { $0.id == id })
            else { return }
            switch password {
            case .success(let password): session.connect(to: machine, password: password ?? "")
            case .failure(let error): session.passwordFailed(error)
            }
        }
    }

    private func save() {
        do { try store.save(library) } catch { NSLog("voxl: couldn't save the machine list: %@", "\(error)") }
    }
}

/// A machine with a tab: its connection and its picture.
@MainActor @Observable
final class MachineSession: Identifiable {
    private(set) var machine: Machine
    private(set) var state = ConnectionState.connecting
    private var readiness = StreamReadiness()
    /// It showed its desktop before, so it's coming back rather than new.
    private(set) var wasLive = false
    /// The desktop's size in pixels, once known.
    private(set) var desktop = CGSize(width: 16, height: 10)

    /// What the machine does with files, once it's connected; nil if nothing.
    private(set) var fileAccess: FileAccess?
    let transfers = Transfers()
    /// The machine takes this Mac's microphone, now that it's connected.
    private(set) var takesMicrophone = false

    @ObservationIgnored let view = StreamView()
    @ObservationIgnored var onPlatform: ((String) -> Void)?
    /// Reads the password again and connects.
    @ObservationIgnored var loadPassword: (() -> Void)?
    /// It can't have the microphone any more: disconnected, closed or taken by another client.
    @ObservationIgnored var onMicrophoneLost: ((Microphone.Loss) -> Void)?
    /// The one in use; nil until it's read from the Keychain.
    @ObservationIgnored private(set) var password: String?
    @ObservationIgnored private var connection: MachineConnection?
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var isPreviewed = false

    nonisolated let id: UUID

    static func sharpeningKey(_ id: UUID) -> String { "sharpenVideo." + id.uuidString }

    private(set) var sharpenVideo = false

    func toggleSharpening() {
        sharpenVideo.toggle()
        UserDefaults.standard.set(sharpenVideo, forKey: Self.sharpeningKey(id))
        view.renderer.setSharpening(sharpenVideo)
    }

    init(machine: Machine) {
        self.machine = machine
        id = machine.id
        sharpenVideo = UserDefaults.standard.bool(forKey: Self.sharpeningKey(id))
        view.renderer.setSharpening(sharpenVideo)
        view.onPresented = { [weak self] stream in
            guard let self else { return }
            readiness.presented(stream)
            if isLive { wasLive = true }
            if let connection { Task { await connection.presented(stream: stream) } }
        }
    }

    var isStarted: Bool { connection != nil }
    var isLive: Bool { state == .connected && readiness.hasPicture }
    /// The desktop on screen is the machine as it is now, so clicks land where they should.
    var takesInput: Bool { state == .connected && readiness.takesInput }

    func connect(to machine: Machine, password: String) {
        stop()
        self.machine = machine
        self.password = password
        wasLive = false
        enter(.connecting)
        let connection = MachineConnection(
            machine: machine, password: password, onStream: view.renderer.begin,
            onStreamEnd: view.renderer.end, onFrame: view.renderer.show)
        self.connection = connection
        transfers.connect(FileClient(access: MachineAccess(machine: machine, password: password)))
        view.send = { [weak connection] in connection?.send($0) }
        view.sendClipboardImage = { [weak connection] in connection?.sendClipboardImage($0) }
        events = Task { [weak self] in
            for await event in connection.events { self?.handle(event) }
        }
        let visible = isVisible, previewed = isPreviewed
        Task {
            await connection.setVideo(visible)
            await connection.setPreview(previewed)
            await connection.start()
        }
    }

    func stop() {
        loseMicrophone(.closed)
        transfers.stop()
        fileAccess = nil
        view.releaseKeys()
        view.resetClipboard()
        view.send = nil
        view.sendClipboardImage = nil
        events?.cancel()
        if let connection { Task { await connection.stop() } }
        connection = nil
    }

    func setMicrophone(_ on: Bool) { connection?.send(.microphone(on)) }

    /// Where packets go, from any thread: this connection only, not one that replaces it.
    var microphonePackets: @Sendable (Data) -> Void { { [weak connection] in connection?.sendMicrophone($0) } }

    private func loseMicrophone(_ loss: Microphone.Loss) {
        takesMicrophone = false
        onMicrophoneLost?(loss)
    }

    func waitForPassword(of machine: Machine) {
        self.machine = machine
        enter(.connecting)
    }

    func passwordFailed(_ error: any Error) { enter(.passwordUnavailable(error.localizedDescription)) }

    func setVisible(_ on: Bool) {
        guard isVisible != on else { return }
        isVisible = on
        view.renderer.setShown(on)
        // What's on screen when it's shown again is from before.
        readiness.paused()
        if !on { view.releaseKeys() }
        if let connection { Task { await connection.setVideo(on) } }
    }

    /// In the overview, which shows it now and then even if it isn't visible otherwise.
    func setPreviewed(_ on: Bool) {
        guard isPreviewed != on else { return }
        isPreviewed = on
        if let connection { Task { await connection.setPreview(on) } }
    }

    func retry() {
        if let connection { Task { await connection.retryNow() } } else if state.needsUser { loadPassword?() }
    }

    private func enter(_ new: ConnectionState) {
        state = new
        if new != .connected {
            readiness.disconnected()
            loseMicrophone(.disconnected)
            view.resetClipboard()
        }
        // Its password or certificate isn't good any more, for files either.
        if new.needsUser { transfers.stop(because: "The machine is no longer connected.") }
    }

    private func handle(_ event: MachineConnection.Event) {
        switch event {
        case .state(let new):
            enter(new)
            if isLive { wasLive = true }
        case .stream(let stream):
            readiness.began(stream)
        case .hello(let hello):
            view.show(hello)
            fileAccess = hello.files
            transfers.connected(hello)
            if hello.microphone { takesMicrophone = true } else { loseMicrophone(.closed) }
            desktop = CGSize(width: hello.width, height: hello.height)
            if let os = hello.os { onPlatform?(os) }
        case .cursor(let image):
            view.setCursor(image)
        case .clipboard(let item):
            view.receiveClipboard(item)
        case .microphone(let on):
            if !on { onMicrophoneLost?(.taken) }
        }
    }
}

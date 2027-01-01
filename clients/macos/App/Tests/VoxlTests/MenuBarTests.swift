import AppKit
import Synchronization
import Testing
import VoxlKit
@testable import Voxl

/// The menu bar icon's menu, and what closing windows does with and without the icon. `open`
/// and `other` have tabs, `up` and `down` are only saved. Nothing answers at their addresses.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) final class MenuBarTests {
    private final class Secrets: SecretStore {
        private let ids = Mutex<[UUID]>([])
        var reads: Set<UUID> { ids.withLock { Set($0) } }
        func password(for id: UUID) throws -> String? {
            ids.withLock { $0.append(id) }
            throw KeychainError(.read, errSecAuthFailed)
        }
        func setPassword(_ password: String, for id: UUID) throws {}
    }

    /// Answers when told to, and keeps who was asked about.
    private final class Probe: Sendable {
        private let state = Mutex<(asked: [String], isHeld: Bool, cancelled: Int)>(([], false, 0))
        var asked: [String] { state.withLock { $0.asked.sorted() } }
        var cancelled: Int { state.withLock { $0.cancelled } }
        func hold(_ on: Bool) { state.withLock { $0.isHeld = on } }

        func problem(with machine: Machine) async -> ConnectionState? {
            state.withLock { $0.asked.append(machine.name) }
            while state.withLock({ $0.isHeld }) {
                do { try await Task.sleep(for: .milliseconds(5)) } catch {
                    state.withLock { $0.cancelled += 1 }
                    break
                }
            }
            return machine.name == "up" ? nil : .unreachable
        }
    }

    private let directory = FileManager.default.temporaryDirectory.appending(path: "voxl-\(UUID())")
    private let secrets = Secrets()
    private let probe = Probe()
    private let machines = ["open", "other", "up", "down"].map { Machine(name: $0, url: URL(string: "http://127.0.0.1:9")!) }
    private let model: AppModel

    init() throws {
        UserDefaults.standard.removeObject(forKey: MenuBarIcon.key)
        var library = Library()
        library.machines = machines
        library.tabs = machines.prefix(2).map(\.id)
        library.selected = machines[0].id
        let store = MachineStore(directory: directory)
        try store.save(library)
        model = AppModel(store: store, secrets: secrets)
    }

    private func finish() {
        for window in NSApplication.shared.windows.compactMap({ $0 as? MainWindow }) { window.orderOut(nil) }
        UserDefaults.standard.removeObject(forKey: MenuBarIcon.key)
        try? FileManager.default.removeItem(at: directory)
    }

    private func wait(for condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: The menu

    private func makeIcon() -> MenuBarIcon {
        MenuBarIcon(model: model, open: { _ in }, add: {}, probe: { [probe] in await probe.problem(with: $0) })
    }

    private func labels(_ icon: MenuBarIcon) -> [String?] { icon.menu.items.prefix(4).map(\.subtitle) }

    @Test func theMenuHasEveryMachineAndThenTheCommands() {
        defer { finish() }
        let icon = makeIcon()
        icon.menuNeedsUpdate(icon.menu)
        icon.menuNeedsUpdate(icon.menu)
        #expect(icon.menu.items.map { $0.isSeparatorItem ? "-" : $0.title } == [
            "open", "other", "up", "down", "-", "Add Machine…", "Open voxl", "Quit voxl",
        ])
        #expect(icon.menu.items.prefix(4).map { $0.representedObject as? UUID } == machines.map(\.id))
    }

    @Test func openMachinesShowTheirConnectionAndOthersWhetherVoxlAnswers() async throws {
        defer { finish() }
        model.restore()
        try await wait { self.model.tabs.allSatisfy { $0.state.needsUser } }
        let reads = secrets.reads
        let icon = makeIcon()
        probe.hold(true)
        icon.menuNeedsUpdate(icon.menu)
        icon.menuWillOpen(icon.menu)
        let open = ConnectionState.passwordUnavailable("").label
        #expect(labels(icon) == [open, open, "Not Connected", "Not Connected"], "shown before anything answers")

        probe.hold(false)
        try await wait { self.labels(icon).suffix(2) == ["Available", "Not Responding"] }
        #expect(probe.asked == ["down", "up"], "an open machine isn't asked")
        #expect(secrets.reads == reads && reads == Set(machines.prefix(2).map(\.id)))

        model.select(machines[2].id)
        try await wait { self.labels(icon)[2] == open }
        icon.menuDidClose(icon.menu)
    }

    @Test func nothingIsAskedWhileTheMenuIsClosed() async throws {
        defer { finish() }
        let icon = makeIcon()
        icon.update()
        icon.menuNeedsUpdate(icon.menu)
        try await Task.sleep(for: .milliseconds(100))
        #expect(probe.asked.isEmpty)

        probe.hold(true)
        icon.menuWillOpen(icon.menu)
        try await wait { self.probe.asked.count == 4 }
        icon.menuDidClose(icon.menu)
        try await wait { self.probe.cancelled == 4 }
        icon.menuNeedsUpdate(icon.menu)
        try await Task.sleep(for: .milliseconds(100))
        #expect(probe.asked.count == 4)
        #expect(labels(icon) == Array(repeating: "Not Connected", count: 4), "late answers are dropped")
        #expect(secrets.reads.isEmpty)
        UserDefaults.standard.set(false, forKey: MenuBarIcon.key)
        icon.update()
    }

    // MARK: Closing and quitting

    private func launch() throws -> (AppDelegate, MainWindow) {
        let before = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        let delegate = AppDelegate(model: model)
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let window = NSApp.windows.lazy.compactMap { $0 as? MainWindow }.first { !before.contains(ObjectIdentifier($0)) }
        return (delegate, try #require(window))
    }

    private func perform(_ title: String, in menu: NSMenu) throws {
        let i = try #require(menu.items.firstIndex { $0.title == title })
        menu.performActionForItem(at: i)
    }

    @Test func withTheIconClosingTheLastWindowLeavesTheMachinesOpen() throws {
        defer { finish() }
        let (delegate, window) = try launch()
        #expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp))
        let sessions = model.tabs
        window.close()
        #expect(!window.isVisible && model.tabs.map(\.id) == sessions.map(\.id))
        // ⌘W must not go on to close tabs nobody sees.
        let closeTab = NSMenuItem(title: "", action: NSSelectorFromString("closeTab"), keyEquivalent: "w")
        #expect(!delegate.validateMenuItem(closeTab))

        _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        #expect(window.isVisible && window.isMovable && delegate.validateMenuItem(closeTab))
        #expect(zip(model.tabs, sessions).allSatisfy { $0 === $1 })
    }

    @Test func choosingAMachineOpensTheClosedWindowWithItsTab() throws {
        defer { finish() }
        let (delegate, window) = try launch()
        let menu = delegate.menuBar.menu
        for name in ["other", "up"] {
            window.close()
            delegate.menuBar.menuNeedsUpdate(menu)
            try perform(name, in: menu)
            #expect(window.isVisible && model.selected?.machine.name == name)
        }
        #expect(model.tabs.map(\.machine.name) == ["open", "other", "up"])
    }

    @Test func theOverviewOpensTheClosedWindowAndChoosingAMachineLeavesIt() throws {
        defer { finish() }
        let (delegate, window) = try launch()
        // Where the menu bar's commands go.
        NSApp.delegate = delegate
        defer { NSApp.delegate = nil }
        let view = try #require(NSApp.mainMenu?.items.lazy.compactMap(\.submenu).first { $0.title == "View" })
        let menu = delegate.menuBar.menu
        for name in ["other", "up", "up"] {
            window.close()
            #expect(!window.overview.isOpen)
            view.update()
            try perform("Show All Machines", in: view)
            #expect(window.isVisible && window.overview.isOpen)
            delegate.menuBar.menuNeedsUpdate(menu)
            try perform(name, in: menu)
            #expect(!window.overview.isOpen && window.chromeView?.hidesContent == false)
            #expect(window.isVisible && model.selected?.machine.name == name)
        }
    }

    @Test func withoutTheIconTheLastWindowQuitsAndTheSettingIsRemembered() throws {
        defer { finish() }
        let (delegate, window) = try launch()
        let view = try #require(NSApp.mainMenu?.items.lazy.compactMap(\.submenu).first { $0.title == "View" })
        // OverviewTests runs at the same time, and its window would count as one of voxl's.
        for other in NSApp.windows where other is MainWindow { other.orderOut(nil) }
        window.close()
        try perform("Show in Menu Bar", in: view)
        #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp))
        #expect(window.isVisible, "nothing else would show that voxl still runs")
        #expect(!makeIcon().isOn)
        try perform("Show in Menu Bar", in: view)
        #expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp) && makeIcon().isOn)
    }
}

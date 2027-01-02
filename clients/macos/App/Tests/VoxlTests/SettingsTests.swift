import AppKit
import Testing
import VoxlKit
@testable import Voxl

/// The settings window, opened from the menu of a running app with two tabs.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) final class SettingsTests {
    private final class Secrets: SecretStore {
        func password(for id: UUID) throws -> String? { throw KeychainError(.read, errSecAuthFailed) }
        func setPassword(_ password: String, for id: UUID) throws {}
    }

    private let directory = FileManager.default.temporaryDirectory.appending(path: "voxl-\(UUID())")
    private let model: AppModel
    private let delegate: AppDelegate

    init() throws {
        _ = NSApplication.shared
        Self.forget()
        var library = Library()
        library.machines = ["a", "b"].map { Machine(name: $0, url: URL(string: "http://127.0.0.1:9")!) }
        library.tabs = library.machines.map(\.id)
        library.selected = library.tabs[1]
        let store = MachineStore(directory: directory)
        try store.save(library)
        model = AppModel(store: store, secrets: Secrets())
        delegate = AppDelegate(model: model)
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        // Where the menu bar's commands go.
        NSApp.delegate = delegate
    }

    private static func forget() {
        for key in [AppearanceSetting.key, MenuBarIcon.key] { UserDefaults.standard.removeObject(forKey: key) }
    }

    private func finish() {
        for window in NSApp.windows where window is MainWindow || window is SettingsWindow { window.orderOut(nil) }
        Self.forget()
        delegate.menuBar.update()
        NSApp.delegate = nil
        NSApp.appearance = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func menu(_ title: String) throws -> NSMenu {
        try #require(NSApp.mainMenu?.items.lazy.compactMap(\.submenu).first { $0.title == title })
    }

    private func perform(_ title: String, in menu: NSMenu) throws {
        menu.update()
        menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == title }))
    }

    private var open: [SettingsWindow] { NSApp.windows.compactMap { $0 as? SettingsWindow }.filter(\.isVisible) }

    private func openSettings() throws -> SettingsWindow {
        try perform("Settings…", in: menu("voxl"))
        return try #require(open.first)
    }

    private func use(_ control: NSControl) { control.sendAction(control.action, to: control.target) }

    @Test func onlyOneOpensAndTheTabsStayAsTheyAre() throws {
        defer { finish() }
        let main = try #require(NSApp.windows.lazy.compactMap { $0 as? MainWindow }.first { $0.model === model })
        let tabs = model.tabs
        let settings = try openSettings()
        #expect(try openSettings() === settings && open.count == 1)
        #expect(!settings.canBecomeMain)
        settings.cancelOperation(nil)
        #expect(open.isEmpty && main.isVisible)
        #expect(model.selected === tabs[1] && zip(model.tabs, tabs).allSatisfy { $0 === $1 })

        // With only the menu bar icon left.
        main.close()
        #expect(try openSettings() === settings && !main.isVisible)
    }

    @Test func theAppearanceChangesTheAppAndIsSaved() throws {
        defer { finish() }
        let control = try openSettings().appearanceControl
        #expect(control.selectedSegment == 0 && NSApp.appearance?.name == .aqua)
        for (i, choice, name) in [(1, .dark, .darkAqua), (2, .system, nil), (0, .light, .aqua)]
            as [(Int, AppearanceSetting.Choice, NSAppearance.Name?)] {
            control.selectedSegment = i
            use(control)
            #expect(NSApp.appearance?.name == name && AppearanceSetting().choice == choice)
        }
    }

    @Test func theSwitchAndTheViewMenuAgree() throws {
        defer { finish() }
        let menuBarSwitch = try openSettings().menuBarSwitch
        let view = try menu("View")
        let item = try #require(view.items.first { $0.title == "Show in Menu Bar" })
        #expect(menuBarSwitch.state == .on)

        menuBarSwitch.state = .off
        use(menuBarSwitch)
        view.update()
        #expect(item.state == .off && !delegate.menuBar.isOn)
        #expect(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp))
        #expect(UserDefaults.standard.object(forKey: MenuBarIcon.key) as? Bool == false)

        try perform("Show in Menu Bar", in: view)
        #expect(menuBarSwitch.state == .on && delegate.menuBar.isOn)
    }
}

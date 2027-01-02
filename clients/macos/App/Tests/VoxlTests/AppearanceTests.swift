import AppKit
import Testing
import VoxlKit
@testable import Voxl

/// Light and dark, in the app's own windows. `a` has a tab and `b` a window of its own.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) final class AppearanceTests {
    private final class Secrets: SecretStore {
        func password(for id: UUID) throws -> String? { throw KeychainError(.read, errSecAuthFailed) }
        func setPassword(_ password: String, for id: UUID) throws {}
    }

    private let directory = FileManager.default.temporaryDirectory.appending(path: "voxl-\(UUID())")
    private let model: AppModel
    private let setting = AppearanceSetting()

    init() throws {
        _ = NSApplication.shared
        UserDefaults.standard.removeObject(forKey: AppearanceSetting.key)
        var library = Library()
        library.machines = ["a", "b"].map { Machine(name: $0, url: URL(string: "http://127.0.0.1:9")!) }
        library.tabs = library.machines.map(\.id)
        library.selected = library.tabs[0]
        let store = MachineStore(directory: directory)
        try store.save(library)
        model = AppModel(store: store, secrets: Secrets())
    }

    private func finish() {
        for window in NSApp.windows.compactMap({ $0 as? MainWindow }) { window.orderOut(nil) }
        UserDefaults.standard.removeObject(forKey: AppearanceSetting.key)
        NSApp.appearance = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func choose(_ choice: AppearanceSetting.Choice) throws {
        let menu = try #require(setting.makeMenu().submenu)
        menu.performActionForItem(at: try #require(AppearanceSetting.Choice.allCases.firstIndex(of: choice)))
    }

    private var checked: [AppearanceSetting.Choice] {
        (setting.makeMenu().submenu?.items ?? []).filter { setting.validateMenuItem($0) && $0.state == .on }
            .compactMap { $0.representedObject as? AppearanceSetting.Choice }
    }

    @Test func itIsLightUntilTheUserChooses() {
        defer { finish() }
        setting.apply()
        #expect(NSApp.appearance?.name == .aqua && checked == [.light])
        UserDefaults.standard.set("sepia", forKey: AppearanceSetting.key)
        #expect(setting.choice == .light, "a value from another version")
    }

    @Test func theChoiceIsSaved() throws {
        defer { finish() }
        for (choice, name) in [(.dark, .darkAqua), (.system, nil), (.light, .aqua)] as [(AppearanceSetting.Choice, NSAppearance.Name?)] {
            try choose(choice)
            #expect(NSApp.appearance?.name == name && checked == [choice])
            // As the next launch does.
            NSApp.appearance = nil
            AppearanceSetting().apply()
            #expect(NSApp.appearance?.name == name)
        }
    }

    /// Layers keep the colour they were given, so these are the ones that could be left behind.
    @Test func openWindowsChangeAtOnce() throws {
        defer { finish() }
        setting.apply()
        model.restore()
        model.expand(model.machines[1].id)
        let windows = [MainWindow(model: model) { _ in }, MainWindow(model: model, machine: model.machines[1].id) { _ in }]
        for window in windows { window.orderFront(nil) }
        windows[0].overview.open(from: windows[0])
        let grid = try #require(windows[0].chromeView?.overlay as? OverviewGrid)
        let tile = try #require(grid.tiles.first)
        // It fades in, and AppKit doesn't draw what can't be seen.
        grid.alphaValue = 1

        func brightness() throws -> [CGFloat] {
            // What the end of an event does in a running app.
            CATransaction.flush()
            let layers = windows.map(\.chromeView?.layer) + [grid.layer] + (tile.layer?.sublayers ?? []).filter { $0 is CAMetalLayer }
            return try layers.map {
                let color = try #require($0?.backgroundColor.flatMap(NSColor.init(cgColor:))?.usingColorSpace(.deviceGray))
                return color.whiteComponent
            }
        }
        for choice in [AppearanceSetting.Choice.dark, .light, .dark] {
            try choose(choice)
            let all = try brightness()
            #expect(all.count == 4 && all.allSatisfy { choice == .dark ? $0 < 0.2 : $0 > 0.8 }, "\(choice): \(all)")
        }
    }
}

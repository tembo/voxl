import AppKit
import VoxlKit

/// The icon in the menu bar. Its menu has every saved machine with its status, and brings one
/// forward from anywhere. While it's on, voxl keeps running without a window.
@MainActor
final class MenuBarIcon: NSObject, NSMenuDelegate, NSMenuItemValidation {
    static let key = "showInMenuBar"

    private let model: AppModel
    /// Brings voxl forward with a machine, or with the main window as it is.
    private let open: (UUID?) -> Void
    /// Brings voxl forward to add a machine.
    private let add: () -> Void
    /// What keeps voxl from answering on a machine; nil if it does answer.
    private let probe: @Sendable (Machine) async -> ConnectionState?

    private var item: NSStatusItem?
    let menu = NSMenu()
    private var isOpen = false
    private var probes: [Task<Void, Never>] = []
    /// What was found out since the menu opened, about machines that aren't open.
    private var found: [UUID: MachineStatus] = [:]

    init(
        model: AppModel, open: @escaping (UUID?) -> Void, add: @escaping () -> Void,
        probe: @escaping @Sendable (Machine) async -> ConnectionState? = ServerProbe.problem
    ) {
        self.model = model
        self.open = open
        self.add = add
        self.probe = probe
        super.init()
        menu.delegate = self
    }

    /// Saved, and applied at once.
    var isOn: Bool {
        get { UserDefaults.standard.object(forKey: Self.key) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.key)
            update()
            // Without the icon voxl doesn't run without a window.
            let hasWindow = NSApp.windows.contains { $0 is MainWindow && ($0.isVisible || $0.isMiniaturized) }
            if !newValue, !hasWindow { open(nil) }
        }
    }
    /// The setting may have changed.
    var onUpdate: (() -> Void)?

    /// Puts the icon in the menu bar or takes it out, by the setting.
    func update() {
        if !isOn {
            item.map(NSStatusBar.system.removeStatusItem)
            item = nil
        } else if item == nil {
            let new = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            new.button?.image = Self.image
            new.menu = menu
            item = new
        }
        onUpdate?()
    }

    // MARK: View menu

    /// Show in Menu Bar.
    func makeToggle() -> NSMenuItem { makeItem("Show in Menu Bar", #selector(toggle)) }

    @objc private func toggle() { isOn.toggle() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggle) { item.state = isOn ? .on : .off }
        return true
    }

    // MARK: The icon's menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for machine in model.machines {
            let item = makeItem(machine.name, #selector(choose(_:)))
            item.representedObject = machine.id
            menu.addItem(item)
        }
        if !model.machines.isEmpty { menu.addItem(.separator()) }
        menu.addItem(makeItem("Add Machine…", #selector(addMachine)))
        menu.addItem(makeItem("Open voxl", #selector(openApp)))
        let quit = NSMenuItem(title: "Quit voxl", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApp
        menu.addItem(quit)
        showStatus()
    }

    /// Only an open menu asks machines whether voxl answers. macOS also updates closed ones.
    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        followStatus()
        probes = model.machines.filter { model.sessions[$0.id] == nil }.map { machine in
            Task { [weak self, probe] in
                let problem = await probe(machine)
                guard !Task.isCancelled, let self else { return }
                found[machine.id] = problem.map(MachineStatus.connection) ?? .available
                showStatus()
            }
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        isOpen = false
        probes.forEach { $0.cancel() }
        probes = []
        found = [:]
    }

    /// Open machines change by themselves while the menu is open.
    private func followStatus() {
        guard isOpen else { return }
        withObservationTracking { showStatus() } onChange: { [weak self] in
            Task { @MainActor in self?.followStatus() }
        }
    }

    private func showStatus() {
        for item in menu.items {
            guard let id = item.representedObject as? UUID else { continue }
            let status = model.sessions[id].map { .connection($0.state) } ?? found[id] ?? .connection(.disconnected)
            item.image = status.dot
            item.subtitle = status.label
        }
    }

    private func makeItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func choose(_ item: NSMenuItem) { open(item.representedObject as? UUID) }
    @objc private func addMachine() { add() }
    @objc private func openApp() { open(nil) }

    // MARK: Drawing

    /// The app icon's stack of screens, with every edge on a whole point.
    static let image: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.set()
            for (rect, radius) in [
                (NSRect(x: 2, y: 7, width: 14, height: 8), 2), (NSRect(x: 3, y: 5, width: 12, height: 1), 0.5),
                (NSRect(x: 5, y: 3, width: 8, height: 1), 0.5),
            ] as [(NSRect, CGFloat)] {
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "voxl"
        return image
    }()
}

/// How a machine is doing: its connection, or for one that isn't open whether voxl answers.
enum MachineStatus: Equatable {
    case connection(ConnectionState)
    /// Not open, and voxl answers.
    case available

    @MainActor var dot: NSImage {
        switch self {
        case .connection(let state): state.dot
        case .available: ConnectionState.connected.dot
        }
    }

    var label: String {
        switch self {
        case .connection(let state): state.label
        case .available: "Available"
        }
    }
}

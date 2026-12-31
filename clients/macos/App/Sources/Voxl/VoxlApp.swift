import AppKit
import SwiftUI
import VoxlKit

@main
@MainActor
enum VoxlApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let model: AppModel
    private lazy var window = MainWindow(model: model) { [unowned self] in show($0) }
    /// The windows of the machines that have one of their own.
    private var machineWindows: [UUID: MainWindow] = [:]
    private(set) lazy var menuBar = MenuBarIcon(
        model: model, open: { [unowned self] in open($0) }, add: { [unowned self] in open(nil); window.edit(nil) })
    /// The one in front, also while it has a sheet.
    private var front: MainWindow {
        let key = NSApp.keyWindow
        return (key?.sheetParent ?? key) as? MainWindow ?? NSApp.mainWindow as? MainWindow ?? window
    }
    /// A link that launched the app arrives before `applicationDidFinishLaunching`. Empty if
    /// it wasn't a valid URL.
    private var isLaunched = false
    private var launchLinks: [URL]?

    init(model: AppModel = AppModel()) { self.model = model }

    init(model: AppModel = AppModel()) { self.model = model }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.mainMenu = makeMenu()
        model.restore(connects: launchLinks == nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        updateWindows()
        menuBar.update()
        NotificationCenter.default.addObserver(
            self, selector: #selector(settleWindows), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(settleWindows), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        model.lookForMachines()
        isLaunched = true
        if let link = launchLinks?.first { open(link) }
        launchLinks = nil
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard isLaunched else { return launchLinks = urls }
        if let url = urls.first { open(url) }
    }

    /// Handles a link in a window the user can see: the one in front, or another in this
    /// space. If there's none, the main window comes forward, unless it's closed.
    private func open(_ link: URL) {
        let all = [window] + machineWindows.values
        let target = ([front] + all).first { $0.isVisible && $0.isOnActiveSpace }
            ?? all.first { $0.isVisible || $0.isMiniaturized } ?? window
        // macOS may bring up the others too.
        for window in all { window.linkOpened(comesForward: window === target) }
        target.open(link)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !window.isVisible { open(nil) }
        return true
    }

    /// Opens and closes machines' own windows, now and whenever one is expanded or put back.
    private func updateWindows() {
        let expanded = withObservationTracking {
            model.expanded.map(\.id)
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateWindows() }
        }
        for (id, old) in machineWindows where !expanded.contains(id) {
            machineWindows[id] = nil
            old.close()
            // The content holds on to its window.
            old.contentViewController = nil
        }
        holdWindows()
        for id in expanded where machineWindows[id] == nil {
            let new = MainWindow(model: model, machine: id) { [unowned self] in show($0) }
            machineWindows[id] = new
            new.setFrame(new.constrainFrameRect(window.frameForMachine, to: window.screen), display: false)
            new.makeKeyAndOrderFront(nil)
            // From a full screen window, macOS opens the new one like that by itself.
            if !new.styleMask.contains(.fullScreen) { new.toggleFullScreen(nil) }
        }
    }

    /// Going to and from a full screen space hides and shows the Dock. AppKit then lays the
    /// other windows out again, where and as large as they first were, unless they can't be
    /// moved. The title bar can still drag them. After the last machine is put back, this ends
    /// once the main window's space is in front again.
    private func holdWindows() {
        let hold = !model.expanded.isEmpty || !window.isOnActiveSpace
        for window in [window] + machineWindows.values { window.isMovable = !hold }
    }

    /// Another space is in front, the Dock came or went, or a display did.
    @objc private func settleWindows() {
        holdWindows()
        for window in [window] + machineWindows.values where window.isVisible {
            if window.screen == nil { window.center() }
            window.fit()
        }
    }

    /// Brings a machine to the front: its own window, or its tab in the main one.
    private func show(_ id: UUID) {
        model.select(id)
        if let own = machineWindows[id], model.library.expanded.contains(id) { return own.makeKeyAndOrderFront(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    /// Brings voxl forward from wherever it is, with a machine or with the main window as it is.
    private func open(_ id: UUID?) {
        NSApp.unhide(nil)
        // Plain activate() does nothing for a choice made in the icon's menu with the keyboard.
        NSApp.activate(ignoringOtherApps: true)
        if let id { show(id) } else { window.makeKeyAndOrderFront(nil) }
        // A window that was closed missed changes to the displays and to its desktop's size.
        settleWindows()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !menuBar.isOn }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: Menus

    private func makeMenu() -> NSMenu {
        let main = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) {
            let menu = NSMenu(title: title)
            menu.items = items
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        func item(_ title: String, _ action: Selector, _ key: String = "", _ flags: NSEvent.ModifierFlags = .command, tag: Int = 0) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = flags
            item.tag = tag
            return item
        }
        menu("voxl", [
            item("About voxl", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Hide voxl", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit voxl", #selector(NSApplication.terminate(_:)), "q"),
        ])
        menu("Machine", [
            item("Add Machine…", #selector(addMachine), "t"),
            item("Edit Machine…", #selector(editMachine)),
            item("Switch Machine…", #selector(showSwitcher), "k"),
            item("Reconnect", #selector(reconnect), "r"),
            item("Remove Machine…", #selector(removeMachine)),
            .separator(),
            item("Close Tab", #selector(closeTab), "w"),
        ])
        // The address and password fields need these; a machine gets its own shortcuts.
        menu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        menu("View", [
            item("Sharpen Upscaled Video", #selector(toggleSharpening), "u", [.command, .control]),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
            menuBar.makeToggle(),
        ])
        menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("Show Next Tab", #selector(showNextTab), "\t", .control),
            item("Show Previous Tab", #selector(showPreviousTab), "\u{19}", [.control, .shift]),
            .separator(),
        ] + (1...9).map { item("Tab \($0)", #selector(selectTab(_:)), "\($0)", tag: $0) })
        return main
    }

    /// Every window is closed, and the menu bar icon keeps voxl running.
    private var isWindowless: Bool { front === window && !window.isVisible && !window.isMiniaturized }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        // What's left opens the window. The rest would change tabs nobody sees.
        if isWindowless, ![#selector(addMachine), #selector(showSwitcher), #selector(selectTab(_:))].contains(item.action) {
            return false
        }
        switch item.action {
        case #selector(editMachine), #selector(reconnect), #selector(removeMachine): return front.session != nil
        case #selector(toggleSharpening):
            item.state = front.session?.sharpenVideo == true ? .on : .off
            return front.session?.isLive == true
        case #selector(closeTab):
            item.title = front.machine == nil ? "Close Tab" : "Close Window"
            return true
        // A machine's own window has neither tabs nor the switcher.
        case #selector(showSwitcher): return front.machine == nil
        case #selector(showNextTab), #selector(showPreviousTab): return front.machine == nil && model.tabs.count > 1
        case #selector(selectTab(_:)):
            let tabs = model.tabs
            let open = tabs.indices.contains(item.tag - 1)
            item.title = open ? tabs[item.tag - 1].machine.name : "Tab \(item.tag)"
            item.isHidden = !open
            return open
        default: return true
        }
    }

    @objc private func addMachine() {
        if isWindowless { open(nil) }
        front.edit(nil)
    }
    @objc private func editMachine() { (front.session?.machine).map { front.edit($0) } }
    @objc private func removeMachine() { (front.session?.machine).map(front.confirmRemoval) }
    @objc private func showSwitcher() {
        if isWindowless { open(nil) }
        window.openSwitcher()
    }
    @objc private func toggleSharpening() { front.session?.toggleSharpening() }
    @objc private func reconnect() { front.session?.retry() }
    @objc private func showNextTab() { model.selectTab(offset: 1) }
    @objc private func showPreviousTab() { model.selectTab(offset: -1) }
    @objc private func selectTab(_ sender: NSMenuItem) {
        if model.tabs.indices.contains(sender.tag - 1) { show(model.tabs[sender.tag - 1].id) }
    }

    @objc private func closeTab() {
        if let other = NSApp.keyWindow, other !== window { return other.performClose(nil) }
        if let tab = model.selected { window.closeTab(tab.id) } else { window.performClose(nil) }
    }
}

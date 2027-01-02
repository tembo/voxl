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
    private let appearance = AppearanceSetting()
    private lazy var settings = SettingsWindow(appearance: appearance, menuBar: menuBar)
    private lazy var files = FilesPanel(model: model) { [unowned self] in front }
    /// The one in front, also while it has a sheet.
    private var front: MainWindow {
        let key = NSApp.keyWindow
        return (key?.sheetParent ?? key) as? MainWindow ?? NSApp.mainWindow as? MainWindow ?? window
    }

    init(model: AppModel = AppModel()) { self.model = model }

    func applicationDidFinishLaunching(_ notification: Notification) {
        appearance.apply()
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.mainMenu = makeMenu()
        model.restore()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        updateWindows()
        menuBar.update()
        model.microphone.onProblem = { [unowned self] in show($0) }
        NotificationCenter.default.addObserver(
            self, selector: #selector(settleWindows), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(settleWindows), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        // A connection can outlive a short sleep, and the microphone must not.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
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
        defer { window.overview.leave() }
        if let own = machineWindows[id], model.library.expanded.contains(id) { return own.makeKeyAndOrderFront(nil) }
        model.select(id)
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
    /// Nothing is left of a download that isn't whole. voxl throws away a part of an upload.
    func applicationWillTerminate(_ notification: Notification) {
        model.microphone.stop()
        model.sessions.values.forEach { $0.transfers.stop() }
        ScratchFolder.removeAll()
    }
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
            item("Settings…", #selector(showSettings), ","),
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
            item("Use Microphone", #selector(toggleMicrophone), "m", [.command, .control]),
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
            item("Show All Machines", #selector(showAllMachines), "\\", [.command, .shift]),
            item("Show Files", #selector(showFiles), "l", [.command, .control]),
            .separator(),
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

    /// The machine on screen; nil in the overview and without a window.
    private var microphoneSession: MachineSession? {
        isWindowless || window.overview.isOpen && front === window ? nil : front.session
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        // With no machine on screen it can still be turned off, but never on.
        if item.action == #selector(toggleMicrophone) {
            let session = microphoneSession, user = model.microphone.user
            item.state = user != nil && (session == nil || session?.id == user) ? .on : .off
            return session.map(\.takesMicrophone) ?? (user != nil)
        }
        // Closes the settings, also when there's no other window.
        if item.action == #selector(closeTab), NSApp.keyWindow is SettingsWindow {
            item.title = "Close Window"
            return true
        }
        // What's left opens the window. The rest would change tabs nobody sees.
        if isWindowless, ![
            #selector(addMachine), #selector(showSwitcher), #selector(showAllMachines), #selector(selectTab(_:)),
            #selector(showSettings),
        ].contains(item.action) {
            return false
        }
        // These are for the machine on screen, and in the overview that's all of them.
        if window.overview.isOpen, front === window, let action = item.action, [
            #selector(editMachine), #selector(reconnect), #selector(removeMachine), #selector(toggleSharpening), #selector(closeTab),
            #selector(showFiles),
        ].contains(action) { return false }
        switch item.action {
        case #selector(showAllMachines): return !model.machines.isEmpty
        case #selector(editMachine), #selector(reconnect), #selector(removeMachine): return front.session != nil
        case #selector(toggleSharpening):
            item.state = front.session?.sharpenVideo == true ? .on : .off
            return front.session?.isLive == true
        case #selector(showFiles):
            item.title = files.isVisible ? "Hide Files" : "Show Files"
            return files.isVisible || front.session?.fileAccess != nil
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

    @objc private func showSettings() { settings.show(on: front.screen) }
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
    @objc private func toggleMicrophone() {
        // A held shortcut repeats.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        if let session = microphoneSession { model.microphone.toggle(for: session) } else { model.microphone.stop() }
    }
    @objc private func willSleep() { model.microphone.stop() }

    private func show(_ problem: MicrophoneProblem) {
        let alert = problem.alert
        let answered = { (answer: NSApplication.ModalResponse) in
            if problem == .denied, answer == .alertFirstButtonReturn { NSWorkspace.shared.open(MicrophoneProblem.settings) }
        }
        if front.isVisible, front.attachedSheet == nil {
            alert.beginSheetModal(for: front, completionHandler: answered)
        } else {
            answered(alert.runModal())
        }
    }

    @objc private func toggleSharpening() { front.session?.toggleSharpening() }
    @objc private func reconnect() { front.session?.retry() }
    @objc private func showAllMachines() {
        if isWindowless { open(nil) }
        window.overview.toggle(from: front)
    }
    @objc private func showFiles() { files.toggle() }
    @objc private func showNextTab() { selectTab(offset: 1) }
    @objc private func showPreviousTab() { selectTab(offset: -1) }
    private func selectTab(offset: Int) {
        model.selectTab(offset: offset)
        window.overview.leave()
    }
    @objc private func selectTab(_ sender: NSMenuItem) {
        if model.tabs.indices.contains(sender.tag - 1) { show(model.tabs[sender.tag - 1].id) }
    }

    @objc private func closeTab() {
        if let other = NSApp.keyWindow, other !== window { return other.performClose(nil) }
        if let tab = model.selected { window.closeTab(tab.id) } else { window.performClose(nil) }
    }
}

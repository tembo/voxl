import AppKit
import SwiftUI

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
    private lazy var window = MainWindow(model: model)
    /// A link that launched the app arrives before `applicationDidFinishLaunching`. Empty if
    /// it wasn't a valid URL.
    private var isLaunched = false
    private var launchLinks: [URL]?

    init(model: AppModel = AppModel()) { self.model = model }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.mainMenu = makeMenu()
        model.restore(connects: launchLinks == nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        model.lookForMachines()
        isLaunched = true
        if let link = launchLinks?.first { window.open(link) }
        launchLinks = nil
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard isLaunched else { return launchLinks = urls }
        if let url = urls.first { window.open(url) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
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
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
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

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(editMachine), #selector(reconnect), #selector(removeMachine): return model.selected != nil
        case #selector(showNextTab), #selector(showPreviousTab): return model.tabs.count > 1
        case #selector(selectTab(_:)):
            let tabs = model.tabs
            let open = tabs.indices.contains(item.tag - 1)
            item.title = open ? tabs[item.tag - 1].machine.name : "Tab \(item.tag)"
            item.isHidden = !open
            return open
        default: return true
        }
    }

    @objc private func addMachine() { window.edit(nil) }
    @objc private func editMachine() { (model.selected?.machine).map { window.edit($0) } }
    @objc private func removeMachine() { (model.selected?.machine).map(window.confirmRemoval) }
    @objc private func showSwitcher() { window.openSwitcher() }
    @objc private func reconnect() { model.selected?.retry() }
    @objc private func showNextTab() { model.selectTab(offset: 1) }
    @objc private func showPreviousTab() { model.selectTab(offset: -1) }
    @objc private func selectTab(_ sender: NSMenuItem) {
        if model.tabs.indices.contains(sender.tag - 1) { model.select(model.tabs[sender.tag - 1].id) }
    }

    @objc private func closeTab() {
        if let other = NSApp.keyWindow, other !== window { return other.performClose(nil) }
        if let tab = model.selected { window.closeTab(tab.id) } else { window.performClose(nil) }
    }
}

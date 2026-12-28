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
    private let model = AppModel()
    private var window: MainWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.mainMenu = makeMenu()
        let window = MainWindow(model: model)
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        window?.makeKeyAndOrderFront(nil)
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
        menu("voxl Desktop", [
            item("About voxl Desktop", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Hide voxl Desktop", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit voxl Desktop", #selector(NSApplication.terminate(_:)), "q"),
        ])
        menu("Machine", [
            item("Add Machine…", #selector(addMachine), "t"),
            item("Edit Machine…", #selector(editMachine)),
            item("Switch Machine…", #selector(showSwitcher), "k"),
            item("Reconnect", #selector(reconnect), "r"),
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
        menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
            .separator(),
            item("Next Tab", #selector(nextTab), "\t", .control),
            item("Previous Tab", #selector(previousTab), "\u{19}", [.control, .shift]),
            .separator(),
        ] + (1...9).map { item("Tab \($0)", #selector(selectTab(_:)), "\($0)", tag: $0) })
        return main
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(editMachine), #selector(reconnect), #selector(closeTab): return model.selected != nil
        case #selector(nextTab), #selector(previousTab): return model.tabs.count > 1
        case #selector(selectTab(_:)):
            let open = model.tabs.indices.contains(item.tag - 1)
            item.title = open ? model.tabs[item.tag - 1].machine.name : "Tab \(item.tag)"
            item.isHidden = !open
            return open
        default: return true
        }
    }

    @objc private func addMachine() { model.editor = .add }
    @objc private func editMachine() { model.selectedID.map { model.editor = .edit($0) } }
    @objc private func showSwitcher() { model.isSwitcherShown.toggle() }
    @objc private func reconnect() { model.selected?.retry() }
    @objc private func closeTab() {
        if model.editor != nil { model.editor = nil } else { model.selectedID.map(model.close) }
    }
    @objc private func nextTab() { model.step(1) }
    @objc private func previousTab() { model.step(-1) }
    @objc private func selectTab(_ sender: NSMenuItem) { model.select(tab: sender.tag - 1) }
}

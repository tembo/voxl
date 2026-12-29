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
    private lazy var windows = Windows(model: model)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.mainMenu = makeMenu()
        windows.restore()
        NSApp.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        windows.current?.makeKeyAndOrderFront(nil)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        windows.quit()
        return .terminateNow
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
            item("Add Machine…", #selector(newWindowForTab(_:)), "t"),
            item("Edit Machine…", #selector(editMachine)),
            item("Switch Machine…", #selector(showSwitcher), "k"),
            item("Reconnect", #selector(reconnect), "r"),
            item("Remove Machine…", #selector(removeMachine)),
            .separator(),
            item("Close Tab", #selector(NSWindow.performClose(_:)), "w"),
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
        // AppKit adds Show Tab Bar and Show All Tabs.
        menu("View", [
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("Show Next Tab", #selector(NSWindow.selectNextTab(_:)), "\t", .control),
            item("Show Previous Tab", #selector(NSWindow.selectPreviousTab(_:)), "\u{19}", [.control, .shift]),
            .separator(),
        ] + (1...9).map { item("Tab \($0)", #selector(selectTab(_:)), "\($0)", tag: $0) })
        return main
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(editMachine), #selector(reconnect), #selector(removeMachine): return windows.current?.session != nil
        case #selector(selectTab(_:)):
            let tabs = windows.tabs
            let open = tabs.indices.contains(item.tag - 1)
            item.title = open ? tabs[item.tag - 1].title : "Tab \(item.tag)"
            item.isHidden = !open
            return open
        default: return true
        }
    }

    /// Also what the tab bar's + button sends.
    @objc func newWindowForTab(_ sender: Any?) { windows.add() }
    @objc private func editMachine() { (windows.current?.session?.machine).map { windows.edit($0) } }
    @objc private func removeMachine() { (windows.current?.session?.machine).map(windows.confirmRemoval) }
    @objc private func showSwitcher() { windows.current?.openSwitcher() }
    @objc private func reconnect() { windows.current?.session?.retry() }
    @objc private func selectTab(_ sender: NSMenuItem) {
        let tabs = windows.tabs
        if tabs.indices.contains(sender.tag - 1) { tabs[sender.tag - 1].makeKeyAndOrderFront(nil) }
    }
}

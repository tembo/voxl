import AppKit
import SwiftUI
import VoxlKit

/// One machine's window, normally a tab among the others: a standard toolbar with the
/// machine switcher, and the desktop below it.
@MainActor
final class MachineWindow: NSWindow, NSToolbarDelegate {
    static let frameName = "machine"
    private static let switcherItem = NSToolbarItem.Identifier("switcher")

    /// Nil in the window that's shown while no machine is open.
    let session: MachineSession?
    private let model: AppModel
    private unowned let windows: Windows
    /// Pulls down: near the top of the screen, a pop-up's menu would run off it.
    private let switcher = NSPopUpButton(frame: .zero, pullsDown: true)

    init(session: MachineSession?, model: AppModel, windows: Windows) {
        self.session = session
        self.model = model
        self.windows = windows
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 784),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isRestorable = false
        delegate = windows
        tabbingIdentifier = "machines"
        tabbingMode = session == nil ? .disallowed : .preferred
        contentMinSize = NSSize(width: 640, height: 400)

        let content = NSHostingController(rootView: MachineView(session: session, model: model, windows: windows))
        content.sizingOptions = []
        contentViewController = content
        setContentSize(NSSize(width: 1200, height: 784))
        if !setFrameUsingName(Self.frameName) { center() }

        // The switcher says which machine this is, so the title would only repeat it.
        titleVisibility = .hidden
        // Black from edge to edge: the toolbar and the tab bar show the window through them.
        backgroundColor = .black
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        toolbarStyle = .unified
        let toolbar = NSToolbar(identifier: "machine")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        self.toolbar = toolbar
        refresh()
    }

    /// Opens the switcher's menu, as a click would.
    func openSwitcher() { switcher.performClick(nil) }

    /// In full screen macOS moves the toolbar and tabs to a window of their own, on grey.
    /// This puts black behind them, like the rest.
    func blackenFullScreenToolbar() {
        guard styleMask.contains(.fullScreen), let bar = standardWindowButton(.closeButton)?.window, bar !== self,
              let content = bar.contentView, !content.subviews.contains(where: { $0 is NSBox })
        else { return }
        let black = NSBox(frame: content.bounds)
        black.boxType = .custom
        black.borderWidth = 0
        black.fillColor = .black
        black.autoresizingMask = [.width, .height]
        content.addSubview(black, positioned: .below, relativeTo: nil)
    }

    // MARK: Size

    /// What the toolbar and the tab bar take of the window's height.
    var barsHeight: CGFloat { frame.height - contentLayoutRect.height }

    /// The window size, up to `limit`, that leaves only the thin margin around the desktop.
    /// Goes by the width, unless the desktop would be too tall for the limit.
    func size(width: CGFloat, limit: NSSize) -> NSSize {
        guard let desktop = session?.desktop, desktop.width > 0, desktop.height > 0 else { return frame.size }
        let aspect = desktop.width / desktop.height
        let sides = 2 * MachineView.margin, rest = barsHeight + MachineView.margin
        let width = max(min(width, limit.width), contentMinSize.width)
        let height = ((width - sides) / aspect).rounded() + rest
        guard height > limit.height else { return NSSize(width: width, height: height) }
        return NSSize(
            width: max(((limit.height - rest) * aspect).rounded() + sides, contentMinSize.width), height: limit.height)
    }

    override func toggleTabBar(_ sender: Any?) {
        super.toggleTabBar(sender)
        windows.fit(self)
    }

    // MARK: Title, tab and switcher

    /// Fills in what depends on the machines, now and whenever one of them changes.
    private func refresh() {
        withObservationTracking {
            title = session?.machine.name ?? "voxl Desktop"
            if let session {
                if session.isLive, session.desktop.width > 0 { windows.fit(self) }
                let dot = NSImageView(image: session.state.dot)
                dot.toolTip = session.state.label
                tab.accessoryView = dot
            }
            fillSwitcher()
        } onChange: { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func fillSwitcher() {
        let menu = NSMenu()
        // A pull-down shows its first item as the button.
        let current = NSMenuItem(title: session?.machine.name ?? "No Machine", action: nil, keyEquivalent: "")
        current.image = session?.state.dot
        menu.addItem(current)
        for machine in model.machines {
            let state = model.sessions[machine.id]?.state ?? .disconnected
            let item = NSMenuItem(title: machine.name, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = machine.id
            item.image = state.dot
            item.subtitle = state.label
            item.state = machine.id == session?.id ? .on : .off
            menu.addItem(item)
        }
        if !model.machines.isEmpty { menu.addItem(.separator()) }
        menu.addItem(NSMenuItem(title: "Add Machine…", action: #selector(AppDelegate.newWindowForTab(_:)), keyEquivalent: ""))
        switcher.menu = menu
    }

    @objc private func choose(_ item: NSMenuItem) {
        if let id = item.representedObject as? UUID { windows.show(id) }
    }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.switcherItem] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.switcherItem] }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "Machine"
        item.toolTip = "Switch machine"
        item.isNavigational = true
        switcher.bezelStyle = .toolbar
        switcher.setAccessibilityLabel("Machine")
        item.view = switcher
        return item
    }
}

extension ConnectionState {
    /// A small status dot. It always comes with `label`, so nothing depends on the colour.
    var dot: NSImage {
        let color: NSColor = switch self {
        case .connected: .systemGreen
        case .connecting, .reconnecting: .systemYellow
        case .wrongPassword, .unknownCertificate, .refused: .systemOrange
        case .disconnected, .unreachable, .notRunning: .systemGray
        }
        let style = NSImage.SymbolConfiguration(pointSize: 7, weight: .regular).applying(.init(paletteColors: [color]))
        return NSImage(systemSymbolName: "circle.fill", accessibilityDescription: label)?.withSymbolConfiguration(style) ?? NSImage()
    }

    var label: String {
        switch self {
        case .disconnected: "Not Connected"
        case .connecting: "Connecting…"
        case .connected: "Connected"
        case .reconnecting: "Reconnecting…"
        case .unreachable: "Not Responding"
        case .notRunning: "voxl Not Running"
        case .wrongPassword: "Password Needed"
        case .unknownCertificate: "Certificate Changed"
        case .refused: "Connection Refused"
        }
    }
}

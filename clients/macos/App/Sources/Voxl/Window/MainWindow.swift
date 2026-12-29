import AppKit
import SwiftUI
import VoxlKit

/// The window. Its title bar is one row: the traffic lights, the machine switcher and the
/// tabs, in a compact toolbar. The selected machine's desktop is below it.
@MainActor
final class MainWindow: NSWindow, NSWindowDelegate, NSToolbarDelegate {
    private static let switcherItem = NSToolbarItem.Identifier("switcher")
    private static let tabsItem = NSToolbarItem.Identifier("tabs")

    private let model: AppModel
    /// Pulls down: near the top of the screen, a pop-up's menu would run off it.
    private let switcher = NSPopUpButton(frame: .zero, pullsDown: true)
    private lazy var tabStrip = TabStrip(model: model, window: self)
    /// The desktop and bars the window was last sized for, and the width it got.
    private var fitted: (desktop: CGSize, bars: CGFloat, width: CGFloat)?
    /// The width the user chose, for when a tall desktop's window had to be narrower.
    private var chosenWidth: CGFloat = 0

    init(model: AppModel) {
        self.model = model
        let size = NSSize(width: 1200, height: 748)
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isRestorable = false
        delegate = self
        tabbingMode = .disallowed
        contentMinSize = NSSize(width: 640, height: 400)

        // The switcher says which machine this is, so the title would only repeat it.
        titleVisibility = .hidden
        // Black from edge to edge: the title bar shows the window through it.
        backgroundColor = .black
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        toolbarStyle = .unifiedCompact
        let toolbar = NSToolbar(identifier: "main")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        self.toolbar = toolbar

        let content = NSHostingController(rootView: MachineView(model: model, window: self))
        content.sizingOptions = []
        contentViewController = content
        setContentSize(size)
        if !setFrameUsingName("machine") { center() }
        setFrameAutosaveName("machine")
        refresh()
    }

    /// Opens the switcher's menu, as a click would.
    func openSwitcher() { switcher.performClick(nil) }

    /// Closing the last tab closes the window, and the next launch reopens it.
    func closeTab(_ id: UUID) {
        if model.tabs.count == 1 { performClose(nil) } else { model.close(id) }
    }

    /// Brings the window in line with the machines, now and whenever one of them changes.
    private func refresh() {
        withObservationTracking {
            title = model.selected?.machine.name ?? "voxl Desktop"
            fillSwitcher()
            showVideo()
            fit()
        } onChange: { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// Only the tab on screen gets video: not in a covered or minimised window either.
    private func showVideo() {
        for tab in model.tabs { tab.setVisible(tab === model.selected && occlusionState.contains(.visible)) }
    }

    // MARK: Size

    /// What the title bar takes of the window's height.
    private var barsHeight: CGFloat { frame.height - contentLayoutRect.height }

    /// The window size, up to `limit`, that leaves only the thin margin around the desktop.
    /// Goes by the width, unless the desktop would be too tall for the limit.
    private func size(width: CGFloat, limit: NSSize) -> NSSize {
        guard let desktop = model.selected?.desktop, desktop.width > 0, desktop.height > 0 else { return frame.size }
        let aspect = desktop.width / desktop.height
        let sides = 2 * MachineView.margin, rest = barsHeight + MachineView.margin
        let width = max(min(width, limit.width), contentMinSize.width)
        let height = ((width - sides) / aspect).rounded() + rest
        guard height > limit.height else { return NSSize(width: width, height: height) }
        return NSSize(
            width: max(((limit.height - rest) * aspect).rounded() + sides, contentMinSize.width), height: limit.height)
    }

    /// Gives the window the shape of its desktop, so there are no bars beside it. Only when
    /// the desktop or the bars changed: otherwise the size is the user's, or a tile's.
    private func fit() {
        guard let session = model.selected, session.isLive, session.desktop.width > 0,
              !styleMask.contains(.fullScreen), let screen = screen?.visibleFrame
        else { return }
        let old = frame, bars = barsHeight
        if let fitted, fitted.desktop == session.desktop, fitted.bars == bars { return }
        if old.width != fitted?.width { chosenWidth = old.width }
        let size = size(width: chosenWidth, limit: screen.size)
        fitted = (session.desktop, bars, size.width)
        setFrame(
            NSRect(
                x: max(min(old.minX, screen.maxX - size.width), screen.minX),
                y: max(old.maxY - size.height, screen.minY), width: size.width, height: size.height),
            display: true)
    }

    /// Resizing keeps the desktop's shape. Dragging the top or bottom edge goes by the height.
    func windowWillResize(_ sender: NSWindow, to size: NSSize) -> NSSize {
        guard inLiveResize, model.selected?.isLive == true, let screen = screen?.visibleFrame.size else { return size }
        let byHeight = size.width == frame.width
        return self.size(
            width: byHeight ? screen.width : size.width,
            limit: byHeight ? NSSize(width: screen.width, height: min(size.height, screen.height)) : screen)
    }

    /// The green button's zoom: as large as the screen allows, in the desktop's shape.
    func windowWillUseStandardFrame(_ sender: NSWindow, defaultFrame: NSRect) -> NSRect {
        guard model.selected?.isLive == true else { return defaultFrame }
        let size = size(width: defaultFrame.width, limit: defaultFrame.size)
        return NSRect(
            x: defaultFrame.midX - size.width / 2, y: defaultFrame.maxY - size.height, width: size.width, height: size.height)
    }

    // MARK: NSWindowDelegate

    func windowDidChangeOcclusionState(_ notification: Notification) { showVideo() }
    func windowDidEnterFullScreen(_ notification: Notification) { blackenFullScreenToolbar() }
    func windowDidExitFullScreen(_ notification: Notification) { fit() }

    /// In full screen macOS moves the toolbar to a window of its own, on grey. This puts
    /// black behind it, like the rest.
    private func blackenFullScreenToolbar() {
        guard let bar = standardWindowButton(.closeButton)?.window, bar !== self,
              let content = bar.contentView, !content.subviews.contains(where: { $0 is NSBox })
        else { return }
        let black = NSBox(frame: content.bounds)
        black.boxType = .custom
        black.borderWidth = 0
        black.fillColor = .black
        black.autoresizingMask = [.width, .height]
        content.addSubview(black, positioned: .below, relativeTo: nil)
    }

    // MARK: Machines

    /// Shows the sheet for a machine, or for a new one.
    func edit(_ machine: Machine?) {
        guard attachedSheet == nil, let host = contentViewController else { return }
        let sheet = NSHostingController(rootView: AnyView(EmptyView()))
        sheet.rootView = AnyView(MachineEditor(model: model, existing: machine) { [weak self, weak sheet] saved in
            if let sheet { host.dismiss(sheet) }
            if let saved { self?.model.select(saved) }
        })
        host.presentAsSheet(sheet)
    }

    func confirmRemoval(of machine: Machine) {
        guard attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Remove “\(machine.name)”?"
        alert.informativeText = "Its address and password will be deleted from this Mac."
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: self) { [weak self] answer in
            if answer == .alertFirstButtonReturn { self?.model.remove(machine.id) }
        }
    }

    // MARK: Switcher

    private func fillSwitcher() {
        let menu = NSMenu()
        // A pull-down shows its first item as the button.
        let selected = model.selected
        let current = NSMenuItem(title: selected?.machine.name ?? "No Machine", action: nil, keyEquivalent: "")
        current.image = selected?.state.dot
        menu.addItem(current)
        for machine in model.machines {
            let state = model.sessions[machine.id]?.state ?? .disconnected
            let item = NSMenuItem(title: machine.name, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = machine.id
            item.image = state.dot
            item.subtitle = state.label
            item.state = machine.id == selected?.id ? .on : .off
            menu.addItem(item)
        }
        if !model.machines.isEmpty { menu.addItem(.separator()) }
        let add = NSMenuItem(title: "Add Machine…", action: #selector(addMachine), keyEquivalent: "")
        add.target = self
        menu.addItem(add)
        switcher.menu = menu
    }

    @objc private func choose(_ item: NSMenuItem) {
        if let id = item.representedObject as? UUID { model.select(id) }
    }

    @objc private func addMachine() { edit(nil) }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.switcherItem, Self.tabsItem] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.switcherItem, Self.tabsItem] }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        if id == Self.tabsItem {
            item.label = "Tabs"
            item.isBordered = false
            item.view = tabStrip
            return item
        }
        item.label = "Machine"
        item.toolTip = "Switch machine"
        item.isNavigational = true
        switcher.bezelStyle = .toolbar
        switcher.controlSize = .small
        switcher.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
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

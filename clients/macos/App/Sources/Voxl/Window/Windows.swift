import AppKit
import SwiftUI
import VoxlKit

/// The app's windows. Each open machine is a window of its own and AppKit groups them as
/// tabs, so the tab bar and everything it does (reordering, closing, the + button, tearing
/// a tab off) is the system's.
@MainActor
final class Windows: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var machines: [MachineWindow] = []
    /// Stands in while no machine is open.
    private var empty: MachineWindow?
    /// Machines whose windows closed in this turn of the run loop.
    private var closing: [UUID] = []
    private var isQuitting = false
    /// The desktop and bars a window was last sized for, and the width it got.
    private var fitted: (desktop: CGSize, bars: CGFloat, width: CGFloat)?
    /// The width the user chose, for when a tall desktop's window had to be narrower.
    private var chosenWidth: CGFloat = 0

    init(model: AppModel) {
        self.model = model
    }

    /// Reopens the tabs of the last launch.
    func restore() {
        let selected = model.library.selected
        for id in model.library.tabs { open(id) }
        guard let front = machines.first(where: { $0.session?.id == selected }) ?? machines.first else { return showEmpty() }
        front.makeKeyAndOrderFront(nil)
        showTabBarOnce(front)
    }

    // MARK: Tabs

    /// The open machines, as their tabs are ordered now.
    var tabs: [MachineWindow] {
        var all: [MachineWindow] = []
        for window in machines where !all.contains(window) {
            all += (window.tabGroup?.windows as? [MachineWindow] ?? [window]).filter(machines.contains)
        }
        return all
    }

    /// The window that commands act on, even with a sheet on it.
    var current: MachineWindow? {
        let window = NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow ?? NSApp.mainWindow
        return window as? MachineWindow ?? machines.first { $0.occlusionState.contains(.visible) } ?? empty
    }

    /// Shows a machine, in a new tab if it isn't open.
    func show(_ id: UUID) {
        guard let window = open(id) else { return }
        window.makeKeyAndOrderFront(nil)
        showTabBarOnce(window)
        empty?.close()
        empty = nil
        remember()
    }

    @discardableResult
    private func open(_ id: UUID) -> MachineWindow? {
        if let window = machines.first(where: { $0.session?.id == id }) { return window }
        guard let session = model.open(id) else { return nil }
        let window = MachineWindow(session: session, model: model, windows: self)
        if let last = (current?.tabGroup?.windows.last as? MachineWindow) ?? tabs.last, last.session != nil {
            last.addTabbedWindow(window, ordered: .above)
        } else if let empty {
            window.setFrame(empty.frame, display: false)
        }
        machines.append(window)
        return window
    }

    private func showEmpty() {
        guard empty == nil else { return }
        let window = MachineWindow(session: nil, model: model, windows: self)
        if let old = machines.first { window.setFrame(old.frame, display: false) }
        empty = window
        window.makeKeyAndOrderFront(nil)
    }

    /// AppKit hides a lone tab until View > Show Tab Bar. Here it's how machines are added,
    /// so it starts out shown; after that the user's choice stands, which AppKit remembers.
    private func showTabBarOnce(_ window: NSWindow) {
        guard !UserDefaults.standard.bool(forKey: "showedTabBar") else { return }
        UserDefaults.standard.set(true, forKey: "showedTabBar")
        if window.tabGroup?.isTabBarVisible != true { window.toggleTabBar(nil) }
    }

    /// Remembers the tabs one last time: AppKit ungroups the windows as the app goes.
    func quit() {
        remember()
        isQuitting = true
    }

    private func remember() {
        guard !isQuitting, closing.isEmpty, !machines.isEmpty else { return }
        let front = machines.first { $0.tabGroup?.selectedWindow === $0 || $0.isKeyWindow }
        model.setTabs(tabs.compactMap { $0.session?.id }, selected: front?.session?.id)
        front?.saveFrame(usingName: MachineWindow.frameName)
    }

    // MARK: Size

    /// Gives the window the shape of its desktop, so there are no bars beside it. Only when
    /// the desktop or the bars changed: otherwise the size is the user's, or a tile's.
    func fit(_ window: MachineWindow) {
        // Next turn: a tab that's just been shown or added isn't laid out yet.
        DispatchQueue.main.async { [self] in
            guard let session = window.session, session.isLive, !window.styleMask.contains(.fullScreen),
                  window.tabGroup?.selectedWindow ?? window === window, let screen = window.screen?.visibleFrame
            else { return }
            let old = window.frame, bars = window.barsHeight
            if let fitted, fitted.desktop == session.desktop, fitted.bars == bars { return }
            if old.width != fitted?.width { chosenWidth = old.width }
            let size = window.size(width: chosenWidth, limit: screen.size)
            fitted = (session.desktop, bars, size.width)
            window.setFrame(
                NSRect(
                    x: max(min(old.minX, screen.maxX - size.width), screen.minX),
                    y: max(old.maxY - size.height, screen.minY), width: size.width, height: size.height),
                display: true)
        }
    }

    /// Resizing keeps the desktop's shape. Dragging the top or bottom edge goes by the height.
    func windowWillResize(_ sender: NSWindow, to size: NSSize) -> NSSize {
        // Only by the user: AppKit also asks as it gives a tab the size of the one before it.
        guard let window = sender as? MachineWindow, window.inLiveResize, window.session?.isLive == true,
              let screen = window.screen?.visibleFrame.size
        else { return size }
        let byHeight = size.width == window.frame.width
        return window.size(
            width: byHeight ? screen.width : size.width,
            limit: byHeight ? NSSize(width: screen.width, height: min(size.height, screen.height)) : screen)
    }

    /// The green button's zoom: as large as the screen allows, in the desktop's shape.
    func windowWillUseStandardFrame(_ sender: NSWindow, defaultFrame: NSRect) -> NSRect {
        guard let window = sender as? MachineWindow, window.session?.isLive == true else { return defaultFrame }
        let size = window.size(width: defaultFrame.width, limit: defaultFrame.size)
        return NSRect(x: defaultFrame.midX - size.width / 2, y: defaultFrame.maxY - size.height, width: size.width, height: size.height)
    }

    // MARK: Machines

    func add() { edit(nil) }

    func edit(_ machine: Machine?) {
        guard let window = current, window.attachedSheet == nil, let host = window.contentViewController else { return }
        let sheet = NSHostingController(rootView: AnyView(EmptyView()))
        sheet.rootView = AnyView(MachineEditor(model: model, existing: machine) { [weak self, weak sheet] saved in
            if let sheet { host.dismiss(sheet) }
            if let saved { self?.show(saved) }
        })
        host.presentAsSheet(sheet)
    }

    func confirmRemoval(of machine: Machine) {
        guard let window = current, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Remove “\(machine.name)”?"
        alert.informativeText = "Its address and password will be deleted from this Mac."
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] answer in
            if answer == .alertFirstButtonReturn { self?.remove(machine.id) }
        }
    }

    private func remove(_ id: UUID) {
        if let window = machines.first(where: { $0.session?.id == id }) {
            if machines.count == 1 { showEmpty() }
            window.close()
        }
        model.remove(id)
    }

    // MARK: NSWindowDelegate

    /// A tab in the background, a covered window and a minimised one all count as hidden.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window = notification.object as? MachineWindow else { return }
        window.session?.setVisible(window.occlusionState.contains(.visible))
    }

    func windowDidBecomeKey(_ notification: Notification) {
        remember()
        guard let window = notification.object as? MachineWindow else { return }
        window.blackenFullScreenToolbar()
        fit(window)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        (notification.object as? MachineWindow)?.blackenFullScreenToolbar()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if let window = notification.object as? MachineWindow { fit(window) }
    }

    /// The last moment the tabs are still as the user left them.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        remember()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? MachineWindow, let id = window.session?.id else { return }
        // Closing the whole window closes its tabs one by one, all in one go.
        if closing.isEmpty {
            DispatchQueue.main.async { [self] in finishClosing() }
        }
        closing.append(id)
        machines.removeAll { $0 === window }
    }

    private func finishClosing() {
        closing.forEach(model.close)
        closing = []
        // With nothing left the app quits, and the next launch reopens these tabs.
        remember()
    }
}

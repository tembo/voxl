import AppKit
import SwiftUI
import VoxlKit
import VoxlProtocol

/// The window: one row with the traffic lights, the machine switcher and the tabs, and the
/// selected machine's desktop below it. A machine can also have a window of its own, which is
/// this one with the machine's name for a title bar.
///
/// A titled window always gets the system's corner radius, so this one is borderless and
/// draws its own shape (ChromeView). The shadow, edge line and traffic lights are still the
/// system's.
@MainActor
final class MainWindow: NSWindow, NSWindowDelegate {
    /// Of the window and of the desktop's frame in it.
    static let cornerRadius: CGFloat = 11

    private let model: AppModel
    private let windowRetry = WindowRetry()
    /// The one machine in this window; nil in the main window.
    let machine: UUID?
    /// Brings a machine to the front, in whichever window it is.
    let show: (UUID) -> Void
    let fullScreen = FullScreen()
    /// A closed machine's window has no machine, even when that gets another window.
    private var isClosed = false
    private var machineLabel: MachineLabel?
    /// Pulls down: near the top of the screen, a pop-up's menu would run off it.
    private let switcher = NSPopUpButton(frame: .zero, pullsDown: true)
    private let chrome = NSViewController()
    private var titleBar: TitleBar?
    /// The frame to go back to after full screen, from just before it to just after.
    private var windowedFrame: NSRect?
    /// The desktop the window was last sized for, and the width it got.
    private var fitted: (desktop: CGSize, width: CGFloat)?
    /// The width the user chose, for when a tall desktop's window had to be narrower.
    private var chosenWidth: CGFloat = 0

    init(model: AppModel, machine: UUID? = nil, show: @escaping (UUID) -> Void) {
        self.model = model
        self.machine = machine
        self.show = show
        let size = NSSize(width: 1200, height: 748)
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isRestorable = false
        delegate = self
        tabbingMode = .disallowed
        contentMinSize = NSSize(width: 640, height: 400)

        // The black shape is the content's, so its corners are the ones that show.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.fullScreenPrimary, .managed]
        setAccessibilitySubrole(.standardWindow)

        let host = NSHostingController(rootView: MachineView(model: model, window: self))
        host.sizingOptions = []
        chrome.addChild(host)
        if machine != nil { machineLabel = MachineLabel(target: self, action: #selector(putBack)) }
        let titleBar = TitleBar(
            machineLabel.map(TitleBar.Content.machine) ?? .tabs(TabStrip(model: model, window: self), switcher: switcher))
        self.titleBar = titleBar
        chrome.view = ChromeView(fullScreen: fullScreen, titleBar: titleBar, content: host.view)
        contentViewController = chrome
        setContentSize(size)
        if machine == nil {
            // A window without the system's frame isn't moved back onto a screen by AppKit.
            if !setFrameUsingName("machine") || screen == nil { center() }
            setFrameAutosaveName("machine")
        }
        refresh()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// The machines in this window. Each is in one window only.
    var sessions: [MachineSession] { machine == nil ? model.tabs : model.expanded.filter { $0.id == machine && !isClosed } }
    /// The one it shows.
    var session: MachineSession? { machine == nil ? model.selected : sessions.first }

    /// Where a machine's window that comes out of this one goes: a step down from it, and as
    /// wide as the user made it.
    var frameForMachine: NSRect {
        var frame = windowedFrame ?? frame
        frame.size.width = max(frame.width, chosenWidth)
        return frame.offsetBy(dx: 24, dy: -24)
    }

    @objc private func putBack() {
        guard let machine, attachedSheet == nil else { return }
        model.putBack(machine)
        show(machine)
    }

    /// Opens the switcher's menu, as a click would.
    func openSwitcher() {
        (chrome.view as? ChromeView)?.showBar()
        switcher.performClick(nil)
    }

    /// Closing the last tab closes the window, and the next launch reopens it.
    func closeTab(_ id: UUID) {
        if model.tabs.count == 1 { performClose(nil) } else { model.close(id) }
    }

    /// Brings the window in line with the machines, now and whenever one of them changes.
    private func refresh() {
        guard !isClosed else { return }
        withObservationTracking {
            title = session?.machine.name ?? "voxl"
            if let machineLabel { machineLabel.show(title) } else { fillSwitcher() }
            showVideo()
            fit()
        } onChange: { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// Only the tab on screen gets video: not in a covered or minimised window either.
    private func showVideo() {
        let visible = occlusionState.contains(.visible)
        let appeared = windowRetry.update(isVisible: visible) { [weak self] in self?.session?.retryIfLost() }
        for tab in sessions { tab.setVisible(tab === session && visible, retries: !appeared) }
    }

    // MARK: Size

    /// The window size, up to `limit`, that leaves only the thin margin around the desktop.
    /// Goes by the width, unless the desktop would be too tall for the limit.
    private func size(width: CGFloat, limit: NSSize) -> NSSize {
        guard let desktop = session?.desktop, desktop.width > 0, desktop.height > 0 else { return frame.size }
        let aspect = desktop.width / desktop.height
        let sides = 2 * MachineView.margin, rest = TitleBar.height + MachineView.margin
        let width = max(min(width, limit.width), contentMinSize.width)
        let height = ((width - sides) / aspect).rounded() + rest
        guard height > limit.height else { return NSSize(width: width, height: height) }
        return NSSize(
            width: max(((limit.height - rest) * aspect).rounded() + sides, contentMinSize.width), height: limit.height)
    }

    /// Gives the window the shape of its desktop, so there are no bars beside it. Only when
    /// the desktop changed: otherwise the size is the user's, or a tile's. Not while a full
    /// screen space is in front of the window: there's no Dock then to leave room for.
    func fit() {
        guard let session, session.isLive, session.desktop.width > 0,
              windowedFrame == nil, isVisible,
              isOnActiveSpace || !NSApp.currentSystemPresentationOptions.contains(.fullScreen), let screen = screen?.visibleFrame
        else { return }
        let old = frame
        if let fitted, fitted.desktop == session.desktop { return }
        if old.width != fitted?.width { chosenWidth = old.width }
        let size = size(width: chosenWidth, limit: screen.size)
        fitted = (session.desktop, size.width)
        setFrame(
            NSRect(
                x: max(min(old.minX, screen.maxX - size.width), screen.minX),
                y: max(old.maxY - size.height, screen.minY), width: size.width, height: size.height),
            display: true)
    }

    /// Resizing keeps the desktop's shape. Dragging the top or bottom edge goes by the height.
    func windowWillResize(_ sender: NSWindow, to size: NSSize) -> NSSize {
        guard inLiveResize, session?.isLive == true, let screen = screen?.visibleFrame.size else { return size }
        let byHeight = size.width == frame.width
        return self.size(
            width: byHeight ? screen.width : size.width,
            limit: byHeight ? NSSize(width: screen.width, height: min(size.height, screen.height)) : screen)
    }

    /// The green button's zoom: as large as the screen allows, in the desktop's shape.
    func windowWillUseStandardFrame(_ sender: NSWindow, defaultFrame: NSRect) -> NSRect {
        guard session?.isLive == true else { return defaultFrame }
        let size = size(width: defaultFrame.width, limit: defaultFrame.size)
        return NSRect(
            x: defaultFrame.midX - size.width / 2, y: defaultFrame.maxY - size.height, width: size.width, height: size.height)
    }

    // MARK: NSWindowDelegate

    /// A sheet blocks clicks, but VoiceOver still presses the buttons behind it. The sheet, and
    /// pairing in it, would outlive the window.
    func windowShouldClose(_ sender: NSWindow) -> Bool { attachedSheet == nil }
    func windowDidChangeOcclusionState(_ notification: Notification) { showVideo() }
    func windowDidBecomeMain(_ notification: Notification) { titleBar?.setActive(true) }
    func windowDidResignMain(_ notification: Notification) { titleBar?.setActive(false) }
    func window(
        _ window: NSWindow, willUseFullScreenPresentationOptions options: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions { ChromeView.presentation(showsBar: false) }
    func windowWillEnterFullScreen(_ notification: Notification) { windowedFrame = frame }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { windowedFrame = nil }
    func windowWillClose(_ notification: Notification) {
        guard let machine, !isClosed else { return }
        isClosed = true
        model.putBack(machine)
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        // AppKit goes back to the size before fit(), if the user never resized since.
        if let windowedFrame { setFrame(windowedFrame, display: true) }
        windowedFrame = nil
        fit()
    }

    // MARK: Machines

    /// Shows the sheet for a machine, or for a new one.
    func edit(_ machine: Machine?, draft: MachineDraft? = nil, pairs: Bool = false) {
        guard attachedSheet == nil, let host = contentViewController else { return }
        let sheet = NSHostingController(rootView: AnyView(EmptyView()))
        sheet.rootView = AnyView(MachineEditor(model: model, existing: machine, draft: draft, pairs: pairs) { [weak self, weak sheet] saved in
            if let sheet { host.dismiss(sheet) }
            if let saved { self?.show(saved) }
        })
        host.presentAsSheet(sheet)
    }

    func add(_ machine: NearbyMachine) { edit(nil, draft: MachineDraft(address: machine.address, name: machine.name)) }

    /// A link arrived, for this window or another. If that brings this one up, its machine
    /// doesn't try again because of it.
    func linkOpened(comesForward: Bool) { windowRetry.linkOpened(comesForward: comesForward) }

    /// Shows the machine a link is for, wherever it is, and asks in this window. Any web page
    /// can open one, so the link itself never adds or contacts a machine, and a saved one keeps
    /// its password.
    func open(_ link: URL) {
        makeKeyAndOrderFront(nil)
        guard let address = ServerAddress(link.absoluteString) else { return }
        model.library.open(
            address, shown: session?.id, state: { model.sessions[$0]?.state },
            add: { edit(nil, draft: MachineDraft(address: address, isLink: true)) },
            ask: ask,
            select: { [weak self] id in
                self?.show(id)
                // Its own window may have been in view all along.
                self?.model.sessions[id]?.retryIfLost()
            })
    }

    private func ask(_ question: LinkQuestion, yes: @escaping @MainActor () -> Void) {
        guard attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "\(question.connects ? "Connect to" : "Show") “\(question.machine.name)”?"
        alert.informativeText = question.connects
            ? "A link asked to open this machine. Its saved password or key will be used."
            : "A link asked to switch to this machine’s \(model.library.expanded.contains(question.machine.id) ? "window" : "tab")."
        alert.addButton(withTitle: question.connects ? "Connect" : "Show")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: self) { answer in
            if answer == .alertFirstButtonReturn { yes() }
        }
    }

    func confirmRemoval(of machine: Machine) {
        guard attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Remove “\(machine.name)”?"
        alert.informativeText = "Its address and its password or key will be deleted from this Mac."
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: self) { [weak self] answer in
            guard answer == .alertFirstButtonReturn, let self else { return }
            do { try model.remove(machine.id) } catch { show(error, "“\(machine.name)” Wasn’t Removed") }
        }
    }

    private func show(_ error: any Error, _ title: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        // After the sheet that led here is gone.
        DispatchQueue.main.async { alert.beginSheetModal(for: self) }
    }

    // MARK: Switcher

    private func fillSwitcher() {
        let menu = NSMenu()
        // A pull-down shows its first item as the button.
        let selected = model.selected
        let none = model.expanded.isEmpty ? "No Machine" : "Choose Machine"
        let current = NSMenuItem(title: selected?.machine.name ?? none, action: nil, keyEquivalent: "")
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
        let nearby = model.nearby
        if !nearby.isEmpty { menu.addItem(.sectionHeader(title: "On This Network")) }
        for machine in nearby {
            let item = NSMenuItem(title: machine.name, action: #selector(addNearby(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = machine
            item.subtitle = machine.address.text
            menu.addItem(item)
        }
        if !model.machines.isEmpty || !nearby.isEmpty { menu.addItem(.separator()) }
        let add = NSMenuItem(title: "Add Machine…", action: #selector(addMachine), keyEquivalent: "")
        add.target = self
        menu.addItem(add)
        switcher.menu = menu
        switcher.superview?.needsLayout = true
    }

    @objc private func choose(_ item: NSMenuItem) {
        if let id = item.representedObject as? UUID { show(id) }
    }

    @objc private func addNearby(_ item: NSMenuItem) {
        if let machine = item.representedObject as? NearbyMachine { add(machine) }
    }

    @objc private func addMachine() { edit(nil) }
}

extension ConnectionState {
    /// A small status dot. It always comes with `label`, so nothing depends on the colour.
    var dot: NSImage { dot(color) }

    /// Grey, for a window that isn't in front.
    var dimmedDot: NSImage { dot(NSColor(white: 0.337, alpha: 1)) }

    private var color: NSColor {
        switch self {
        case .connected: .systemGreen
        case .connecting, .reconnecting: .systemYellow
        case .wrongPassword, .unknownCertificate, .passwordUnavailable, .refused, .keyRefused, .keyWithheld: .systemOrange
        case .disconnected, .unreachable, .notRunning: .systemGray
        }
    }

    private func dot(_ color: NSColor) -> NSImage {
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
        case .passwordUnavailable: "Password Unavailable"
        case .refused: "Connection Refused"
        case .keyRefused, .keyWithheld: "Not Paired"
        }
    }
}

import AppKit
import VoxlKit

/// The tabs, in the title bar. AppKit only puts its own tab bar on a row below that, so this
/// is that tab bar drawn again, with its sizes and fonts.
@MainActor
final class TabStrip: NSView {
    static let height: CGFloat = 28
    private static let inset: CGFloat = 2
    private static let addGap: CGFloat = 4

    private let model: AppModel
    private unowned let mainWindow: MainWindow
    private var tabs: [TabButton] = []
    private let add = BarButton("plus", "Add Machine")
    /// The tab that follows the pointer, and where it was when the drag began.
    private var drag: (tab: TabButton, startX: CGFloat, mouseX: CGFloat, moved: Bool)?

    init(model: AppModel, window: MainWindow) {
        self.model = model
        mainWindow = window
        super.init(frame: .zero)
        add.target = self
        add.action = #selector(addMachine)
        addSubview(add)
        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Tabs")
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(updateActive), name: name, object: window)
        }
        observe()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    override var isFlipped: Bool { true }
    @objc private func addMachine() { mainWindow.edit(nil) }

    // MARK: Content

    private func observe() {
        withObservationTracking {
            update()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func update() {
        let sessions = model.tabs
        let changed = sessions.map(\.id) != tabs.map(\.id)
        let old = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0) })
        tabs = sessions.map { old[$0.id] ?? TabButton(id: $0.id, strip: self) }
        for tab in old.values where !tabs.contains(tab) { tab.removeFromSuperview() }
        for (tab, session) in zip(tabs, sessions) {
            tab.show(session, isSelected: session === model.selected)
            if tab.superview == nil { addSubview(tab) }
        }
        isHidden = tabs.isEmpty
        setAccessibilityTabs(tabs)
        updateActive()
        if changed { place(animated: true) }
        needsDisplay = true
    }

    @objc private func updateActive() {
        for tab in tabs { tab.isInActiveWindow = mainWindow.isMainWindow }
        add.isInActiveWindow = mainWindow.isMainWindow
        updateHover()
    }

    // MARK: Layout

    private var track: NSRect {
        NSRect(x: 0, y: 0, width: bounds.width - Self.height - Self.addGap, height: bounds.height)
    }

    /// A tab's width and the point to its right that holds the separator.
    private var step: CGFloat { (track.width - 2 * Self.inset + 1) / CGFloat(max(tabs.count, 1)) }

    private func frame(at index: Int) -> NSRect {
        let left = (CGFloat(index) * step).rounded(), right = (CGFloat(index + 1) * step).rounded() - 1
        return NSRect(x: Self.inset + left, y: Self.inset, width: right - left, height: Self.height - 2 * Self.inset)
    }

    override func layout() {
        super.layout()
        add.frame = NSRect(x: bounds.width - Self.height, y: 0, width: Self.height, height: Self.height)
        place(animated: false)
    }

    private func place(animated: Bool) {
        guard bounds.width > 0 else { return }
        let animated = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.2 : 0
            for (i, tab) in tabs.enumerated() where tab !== drag?.tab {
                // A new tab has nowhere to come from.
                if animated, tab.frame.width > 0 { tab.animator().frame = frame(at: i) } else { tab.frame = frame(at: i) }
            }
        }
        updateHover()
    }

    /// The pointer may be over another tab now, without having moved, or over a window that
    /// just opened above this one.
    private func updateHover() {
        guard let window, drag == nil else { return }
        let mouse = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        for (i, tab) in tabs.enumerated() { tab.isHovered = window.isMainWindow && frame(at: i).contains(mouse) }
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        Palette.track.setFill()
        NSBezierPath(roundedRect: track, xRadius: track.height / 2, yRadius: track.height / 2).fill()
        Palette.tabSeparator.setFill()
        for i in tabs.indices.dropLast() where drag == nil && !tabs[i].isFilled && !tabs[i + 1].isFilled {
            NSRect(x: frame(at: i).maxX, y: 5, width: 1, height: 18).fill()
        }
    }

    // MARK: What the tabs do

    fileprivate func select(_ tab: TabButton) {
        model.select(tab.id)
        mainWindow.overview.leave()
    }
    fileprivate func expand(_ tab: TabButton) { model.expand(tab.id) }
    fileprivate func close(_ tab: TabButton) { mainWindow.closeTab(tab.id) }
    fileprivate func closeOthers(_ tab: TabButton) {
        model.select(tab.id)
        for other in tabs where other !== tab { model.close(other.id) }
    }
    fileprivate var hasOthers: Bool { tabs.count > 1 }

    fileprivate func press(_ tab: TabButton, _ event: NSEvent) {
        // A lone tab has nowhere to move. Let the title bar handle dragging and double-clicks.
        guard hasOthers else {
            mainWindow.overview.leave()
            superview?.mouseDown(with: event)
            return
        }
        select(tab)
        drag = (tab, tab.frame.minX, event.locationInWindow.x, false)
    }

    /// The tab follows the pointer, and takes a neighbour's place once it's past its middle.
    fileprivate func dragged(_ event: NSEvent) {
        guard var drag else {
            superview?.mouseDragged(with: event)
            return
        }
        guard tabs.count > 1 else { return }
        let travel = event.locationInWindow.x - drag.mouseX
        guard drag.moved || abs(travel) > 3 else { return }
        drag.moved = true
        self.drag = drag
        drag.tab.layer?.zPosition = 1
        let x = min(max(drag.startX + travel, Self.inset), frame(at: tabs.count - 1).minX)
        drag.tab.setFrameOrigin(NSPoint(x: x, y: Self.inset))
        model.moveTab(drag.tab.id, to: Int(((x - Self.inset) / step).rounded()))
        update()
    }

    fileprivate func released(_ event: NSEvent) {
        guard let drag else {
            superview?.mouseUp(with: event)
            return
        }
        self.drag = nil
        drag.tab.layer?.zPosition = 0
        if drag.moved { place(animated: true) }
        needsDisplay = true
    }
}

/// One tab: its name and a status dot. While the pointer is over it, a close button, and one
/// that gives it a window of its own in the dot's place.
@MainActor
private final class TabButton: NSView, NSMenuItemValidation {
    let id: UUID
    private unowned let strip: TabStrip
    private let label = NSTextField(labelWithString: "")
    private let dot = NSImageView()
    private let closeButton = NSButton()
    private let expandButton = NSButton()
    private var isSelected = false
    private var state = ConnectionState.disconnected

    var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            closeButton.isHidden = !isHovered
            expandButton.isHidden = !isHovered
            dot.isHidden = isHovered
            redraw()
        }
    }
    var isInActiveWindow = true {
        didSet {
            guard isInActiveWindow != oldValue else { return }
            redraw()
            updateToolTip()
        }
    }
    /// Drawn as a shape of its own, with no separator beside it.
    var isFilled: Bool { isSelected || isHovered }

    init(id: UUID, strip: TabStrip) {
        self.id = id
        self.strip = strip
        super.init(frame: .zero)
        wantsLayer = true
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        for (button, symbol, title, action) in [
            (closeButton, "xmark", "Close Tab", #selector(closeTab)),
            (expandButton, "arrow.up.left.and.arrow.down.right", "Open in Full Screen Window", #selector(expandTab)),
        ] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .regular))
            button.isBordered = false
            button.contentTintColor = Palette.symbol
            button.toolTip = title
            button.setAccessibilityLabel(title)
            button.target = self
            button.action = action
            button.isHidden = true
        }
        [label, dot, closeButton, expandButton].forEach(addSubview)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        let menu = NSMenu()
        // VoiceOver can't hover, so the button's action is here too.
        menu.addItem(withTitle: "Open in Full Screen Window", action: #selector(expandTab), keyEquivalent: "").target = self
        for (title, action) in [("Close Tab", #selector(closeTab)), ("Close Other Tabs", #selector(closeOthers))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        self.menu = menu
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilitySubrole(.tabButtonSubrole)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    func show(_ session: MachineSession, isSelected: Bool) {
        self.isSelected = isSelected
        label.stringValue = session.machine.name
        label.font = .systemFont(ofSize: 11, weight: isSelected ? .medium : .regular)
        state = session.state
        updateToolTip()
        setAccessibilityLabel("\(session.machine.name), \(session.state.label)")
        setAccessibilityValue(isSelected)
        needsLayout = true
        redraw()
    }

    /// None behind another window: it would come up over the one a tab was just expanded into.
    private func updateToolTip() { toolTip = isInActiveWindow ? label.stringValue : nil }

    private func redraw() {
        label.textColor = !isInActiveWindow ? Palette.inactiveText : isSelected ? Palette.text : Palette.secondaryText
        dot.image = isInActiveWindow ? state.dot : state.dimmedDot
        needsDisplay = true
        superview?.needsDisplay = true
    }

    override func layout() {
        super.layout()
        closeButton.frame = NSRect(x: 5, y: 4, width: 16, height: 16)
        expandButton.frame = NSRect(x: bounds.width - 21, y: 4, width: 16, height: 16)
        let size = dot.image?.size ?? .zero
        dot.frame = NSRect(x: bounds.width - 5 - size.width, y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height)
        label.frame = NSRect(x: 22, y: 5, width: max(bounds.width - 44, 0), height: 14)
        let radius = bounds.height / 2
        layer?.cornerRadius = radius
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// The layer draws the shape, as its shadow falls outside the tab.
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        guard let layer else { return }
        let fill = !isSelected ? Palette.hoveredTab : isInActiveWindow ? Palette.selectedTab : Palette.inactiveTab
        layer.backgroundColor = isFilled ? fill.cgColor : nil
        layer.borderColor = (isInActiveWindow ? Palette.selectedTabEdge : Palette.inactiveTabEdge).cgColor
        layer.borderWidth = isSelected ? 1 : 0
        // Not by the layer: AppKit sets the shadow of a view's layer itself.
        let soft = NSShadow()
        soft.shadowColor = Palette.tabShadow.usingColorSpace(.sRGB)
        soft.shadowBlurRadius = 2.5
        soft.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow = isSelected && isInActiveWindow ? soft : nil
    }

    // MARK: Mouse

    /// The strip decides whether a drag reorders tabs or moves the window.
    override var mouseDownCanMoveWindow: Bool { false }
    /// The whole tab is one target, except for the buttons.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is NSButton ? hit : self
    }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !strip.hasOthers }
    override func mouseDown(with event: NSEvent) { strip.press(self, event) }
    override func mouseDragged(with event: NSEvent) { strip.dragged(event) }
    override func mouseUp(with event: NSEvent) { strip.released(event) }

    override func accessibilityPerformPress() -> Bool {
        strip.select(self)
        return true
    }

    @objc private func expandTab() { strip.expand(self) }
    @objc private func closeTab() { strip.close(self) }
    @objc private func closeOthers() { strip.closeOthers(self) }
    func validateMenuItem(_ item: NSMenuItem) -> Bool { item.action != #selector(closeOthers) || strip.hasOthers }
}

/// The + at the end of the tabs, and the button in a machine's own window: just the symbol,
/// stronger while the pointer is over it.
@MainActor
final class BarButton: NSButton {
    var isInActiveWindow = true { didSet { updateColor() } }
    private var isHovered = false { didSet { updateColor() } }

    init(_ symbol: String, _ title: String) {
        super.init(frame: .zero)
        isBordered = false
        // The weight of the tabs' names, a little larger.
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        toolTip = title
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        updateColor()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    private func updateColor() {
        contentTintColor = !isInActiveWindow ? Palette.inactiveText : isHovered ? .labelColor : Palette.symbol
    }
}

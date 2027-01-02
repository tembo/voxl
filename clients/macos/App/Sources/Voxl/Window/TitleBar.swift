import AppKit
import Observation
import VoxlProtocol

/// What a window's content has to know about full screen.
@MainActor @Observable
final class FullScreen {
    /// The desktop fills the screen, with the title bar hidden above it.
    fileprivate(set) var isOn = false
    /// How far that bar reaches down over the desktop while it shows.
    fileprivate(set) var covered: CGFloat = 0
}

/// What the window looks like: one colour, with the title bar above the content. In full screen
/// the content has all of it, and the bar shows over that when BarReveal says so.
@MainActor
final class ChromeView: NSView {
    private let fullScreen: FullScreen
    private let titleBar: TitleBar
    private let content: NSView
    /// The overview, over the content.
    var overlay: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let overlay { addSubview(overlay, positioned: .below, relativeTo: titleBar) }
            needsLayout = true
        }
    }
    /// While the overlay covers all of it. A hidden view gets no input and isn't there for VoiceOver.
    var hidesContent = false { didSet { content.isHidden = hidesContent } }
    private var reveal = BarReveal()
    private var mouse: Any?
    /// Runs while the bar shows or is about to: over the menu bar there are no mouse events.
    private var timer: Timer?

    init(fullScreen: FullScreen, titleBar: TitleBar, content: NSView) {
        self.fullScreen = fullScreen
        self.titleBar = titleBar
        self.content = content
        super.init(frame: .zero)
        wantsLayer = true
        [content, titleBar].forEach(addSubview)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Closed in full screen: this ends the event monitor and the timer.
        if window == nil { setFullScreen(false) }
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = fullScreen.isOn ? .black : Palette.frame.cgColor
        // In full screen it hides what's below it. In a window the picture's edge line reaches into it.
        titleBar.layer?.backgroundColor = fullScreen.isOn ? Palette.frame.cgColor : nil
    }

    override func layout() {
        super.layout()
        let isFullScreen = window?.styleMask.contains(.fullScreen) == true
        if fullScreen.isOn != isFullScreen { setFullScreen(isFullScreen) }
        // The view around this one too: AppKit dims all of that while a sheet is open.
        superview?.wantsLayer = true
        for layer in [layer, superview?.layer] {
            layer?.cornerRadius = isFullScreen ? 0 : MainWindow.cornerRadius
            layer?.cornerCurve = .continuous
            layer?.masksToBounds = true
        }
        let bar = isFullScreen ? barDepth : TitleBar.height
        // While it's hidden it's above the window: a sheet dims all but the lights, even hidden ones.
        titleBar.frame = NSRect(x: 0, y: bounds.height - (titleBar.isHidden ? 0 : bar), width: bounds.width, height: bar)
        content.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - (isFullScreen ? 0 : bar))
        overlay?.frame = content.frame
        // The shadow follows the shape, once that's been drawn.
        DispatchQueue.main.async { [weak self] in self?.window?.invalidateShadow() }
    }

    // MARK: Full screen

    /// Shows the title bar if it's hidden.
    func showBar() {
        guard fullScreen.isOn else { return }
        reveal.show()
        barChanged()
    }

    /// The menu bar normally drops down as soon as the pointer touches the edge, over the
    /// remote's own top bar. So it's off until the title bar shows. The Dock has to go with it.
    static func presentation(showsBar: Bool) -> NSApplication.PresentationOptions {
        showsBar ? [.fullScreen, .autoHideMenuBar, .autoHideDock] : [.fullScreen, .hideMenuBar, .hideDock]
    }

    private func setFullScreen(_ on: Bool) {
        fullScreen.isOn = on
        needsDisplay = true
        fullScreen.covered = 0
        reveal = BarReveal()
        timer?.invalidate()
        timer = nil
        if let mouse { NSEvent.removeMonitor(mouse) }
        mouse = !on ? nil : NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            self?.pointerChanged(isDown: event.type != .mouseMoved)
            return event
        }
        titleBar.layer?.removeAllAnimations()
        titleBar.alphaValue = on ? 0 : 1
        titleBar.isHidden = on
    }

    /// Down to the bottom of the title bar, with the menu bar above it.
    private var barDepth: CGFloat {
        guard let window, let screen = window.screen else { return TitleBar.height }
        let menuBar = max(NSApp.mainMenu?.menuBarHeight ?? 0, screen.safeAreaInsets.top)
        return TitleBar.height + BarReveal.menuBarOverlap(
            windowTop: window.frame.maxY, screenTop: screen.frame.maxY, menuBar: menuBar)
    }

    private func pointerChanged(isDown: Bool = false) {
        guard let window, let screen = window.screen else { return }
        let pointer = NSEvent.mouseLocation, frame = window.frame
        // In another space there's another window under the pointer.
        let isInside = window.isOnActiveSpace && NSMouseInRect(pointer, screen.frame, false) && (frame.minX...frame.maxX).contains(pointer.x)
        let wasShown = reveal.isShown
        reveal.update(
            depth: isInside ? frame.maxY - pointer.y : nil, bar: barDepth,
            // An open menu runs the loop in this mode.
            isHeld: isDown || NSEvent.pressedMouseButtons != 0 || RunLoop.main.currentMode == .eventTracking,
            at: ProcessInfo.processInfo.systemUptime)
        if reveal.isShown != wasShown { barChanged() } else { watchPointer() }
    }

    private func barChanged() {
        let isShown = reveal.isShown
        fullScreen.covered = isShown ? barDepth : 0
        needsLayout = true
        titleBar.isHidden = false
        if NSApp.presentationOptions.contains(.fullScreen) { NSApp.presentationOptions = Self.presentation(showsBar: isShown) }
        // The system's own title bar for full screen comes down with the menu bar, over this one.
        for strip in window?.childWindows ?? [] where !strip.isSheet {
            strip.contentView?.isHidden = true
            strip.backgroundColor = .clear
            strip.ignoresMouseEvents = true
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            titleBar.animator().alphaValue = isShown ? 1 : 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // Unless it's back by now, or full screen is over.
                guard let self, self.fullScreen.isOn, !self.reveal.isShown else { return }
                self.titleBar.isHidden = true
                self.needsLayout = true
            }
        }
        watchPointer()
    }

    private func watchPointer() {
        if reveal.isSettled {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.pointerChanged() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }
}

/// The top row: the traffic lights, the machine switcher and the tabs, or the name of the one
/// machine in the window. It drags the window.
@MainActor
final class TitleBar: NSView {
    static let height: CGFloat = 40
    /// Where a compact toolbar has them.
    private static let lightsX: CGFloat = 12
    private static let lightsStep: CGFloat = 23

    private let lights: [NSButton]
    private let symbols = LightSymbols()
    private let content: Content
    private var dragOffset: NSPoint?

    enum Content {
        case tabs(TabStrip, switcher: NSPopUpButton)
        case machine(MachineLabel)
    }

    init(_ content: Content) {
        self.content = content
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        lights = [.closeButton, .miniaturizeButton, .zoomButton].compactMap { NSWindow.standardWindowButton($0, for: style) }
        super.init(frame: .zero)
        wantsLayer = true
        (lights + [symbols]).forEach(addSubview)
        switch content {
        case .tabs(let tabs, let switcher):
            if #available(macOS 26, *) {
                switcher.bezelStyle = .glass
                switcher.borderShape = .capsule
            } else {
                switcher.bezelStyle = .toolbar
            }
            switcher.toolTip = "Switch machine"
            switcher.setAccessibilityLabel("Machine")
            [switcher, tabs].forEach(addSubview)
        case .machine(let label):
            addSubview(label)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    override func layout() {
        super.layout()
        func centre(_ view: NSView, x: CGFloat, size: NSSize) {
            view.frame = NSRect(x: x, y: ((Self.height - size.height) / 2).rounded(), width: size.width, height: size.height)
        }
        for (i, light) in lights.enumerated() { centre(light, x: Self.lightsX + CGFloat(i) * Self.lightsStep, size: light.frame.size) }
        symbols.frame = lights.reduce(.null) { $0.union($1.frame) }
        let left = Self.lightsX + 3 * Self.lightsStep + 7
        guard case .tabs(let tabs, let switcher) = content else {
            if case .machine(let label) = content { label.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.height) }
            return
        }
        centre(switcher, x: left, size: NSSize(width: min(switcher.fittingSize.width, 200), height: 24))
        let tabsX = switcher.frame.maxX + MachineView.margin
        // Leave room to drag the window even when every tab can be reordered.
        let dragSpace: CGFloat = 80
        centre(tabs, x: tabsX, size: NSSize(width: max(bounds.width - dragSpace - tabsX, 0), height: TabStrip.height))
    }

    /// The system greys out what's in a window's title bar while another one is in front.
    func setActive(_ isActive: Bool) {
        switch content {
        case .tabs(_, let switcher): switcher.alphaValue = isActive ? 1 : 0.5
        case .machine(let label): label.isActive = isActive
        }
        symbols.isActive = isActive
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        dragOffset = nil
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        guard event.clickCount == 2 else {
            dragOffset = event.locationInWindow
            return
        }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.performMiniaturize(nil)
        case "None": break
        default: window.performZoom(nil)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let dragOffset else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        var frame = window.frame
        frame.origin = NSPoint(x: point.x - dragOffset.x, y: point.y - dragOffset.y)
        let screen = NSScreen.screens.first { $0.frame.contains(point) }
        window.setFrameOrigin(window.constrainFrameRect(frame, to: screen).origin)
    }

    override func mouseUp(with event: NSEvent) {
        dragOffset = nil
    }
}

/// In a machine's own window: its name, and a button that makes it a tab again.
@MainActor
final class MachineLabel: NSView {
    private let name = NSTextField(labelWithString: "")
    private let putBack = BarButton("arrow.down.right.and.arrow.up.left", "Put Back as Tab")
    var isActive = true {
        didSet {
            name.textColor = isActive ? Palette.text : Palette.inactiveText
            putBack.isInActiveWindow = isActive
        }
    }

    init(target: AnyObject, action: Selector) {
        super.init(frame: .zero)
        name.font = .systemFont(ofSize: 13, weight: .medium)
        name.textColor = Palette.text
        name.alignment = .center
        name.lineBreakMode = .byTruncatingTail
        putBack.target = target
        putBack.action = action
        [name, putBack].forEach(addSubview)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    func show(_ title: String) { name.stringValue = title }

    /// The lights are below this.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit?.isDescendant(of: putBack) == true ? hit : nil
    }

    override func layout() {
        super.layout()
        // As far from both ends, so that the name is in the middle of the window.
        let side: CGFloat = 96, height = name.intrinsicContentSize.height
        name.frame = NSRect(
            x: side, y: ((bounds.height - height) / 2).rounded(), width: max(bounds.width - 2 * side, 0), height: height)
        let size = TabStrip.height
        putBack.frame = NSRect(
            x: bounds.width - MachineView.margin - size, y: (bounds.height - size) / 2, width: size, height: size)
    }
}

/// The symbols in the traffic lights while the pointer is over them. The lights are the
/// system's, but outside a system title bar they don't draw these.
@MainActor
private final class LightSymbols: NSView {
    var isActive = true { didSet { needsDisplay = true } }
    private var isHovered = false { didSet { needsDisplay = true } }

    init() {
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    /// Clicks are for the lights below.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func draw(_ dirtyRect: NSRect) {
        guard isHovered, isActive else { return }
        let y = bounds.midY, r = bounds.height / 2
        let close = r, minimize = bounds.midX, zoom = bounds.maxX - r
        NSColor(white: 0, alpha: 0.55).set()
        let lines = NSBezierPath()
        lines.lineWidth = 1.5
        lines.lineCapStyle = .round
        for (from, to) in [
            (NSPoint(x: close - 2.5, y: y - 2.5), NSPoint(x: close + 2.5, y: y + 2.5)),
            (NSPoint(x: close - 2.5, y: y + 2.5), NSPoint(x: close + 2.5, y: y - 2.5)),
            (NSPoint(x: minimize - 3.5, y: y), NSPoint(x: minimize + 3.5, y: y)),
        ] {
            lines.move(to: from)
            lines.line(to: to)
        }
        lines.stroke()
        // Two corners pointing away from each other.
        for side in [-1.0, 1.0] {
            let corner = NSBezierPath()
            corner.move(to: NSPoint(x: zoom + side * 3.2, y: y - side * 3.2))
            corner.line(to: NSPoint(x: zoom - side * 1.6, y: y - side * 3.2))
            corner.line(to: NSPoint(x: zoom + side * 3.2, y: y + side * 1.6))
            corner.close()
            corner.fill()
        }
    }
}

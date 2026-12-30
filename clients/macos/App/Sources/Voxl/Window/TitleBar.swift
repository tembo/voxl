import AppKit
import VoxlProtocol

/// What the window looks like: black, with the title bar above the content. In full screen
/// the content has all of it, and the bar shows over that when BarReveal says so.
@MainActor
final class ChromeView: NSView {
    private let model: AppModel
    private let titleBar: TitleBar
    private let content: NSView
    private var reveal = BarReveal()
    private var mouse: Any?
    /// Runs while the bar shows or is about to: over the menu bar there are no mouse events.
    private var timer: Timer?

    init(model: AppModel, titleBar: TitleBar, content: NSView) {
        self.model = model
        self.titleBar = titleBar
        self.content = content
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        [content, titleBar].forEach(addSubview)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    override func layout() {
        super.layout()
        let isFullScreen = window?.styleMask.contains(.fullScreen) == true
        if model.isFullScreen != isFullScreen { setFullScreen(isFullScreen) }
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
        // The shadow follows the shape, once that's been drawn.
        DispatchQueue.main.async { [weak self] in self?.window?.invalidateShadow() }
    }

    // MARK: Full screen

    /// Shows the title bar if it's hidden.
    func showBar() {
        guard model.isFullScreen else { return }
        reveal.show()
        barChanged()
    }

    /// The menu bar normally drops down as soon as the pointer touches the edge, over the
    /// remote's own top bar. So it's off until the title bar shows. The Dock has to go with it.
    static func presentation(showsBar: Bool) -> NSApplication.PresentationOptions {
        showsBar ? [.fullScreen, .autoHideMenuBar, .autoHideDock] : [.fullScreen, .hideMenuBar, .hideDock]
    }

    private func setFullScreen(_ on: Bool) {
        model.isFullScreen = on
        model.covered = 0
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
        let isInside = NSMouseInRect(pointer, screen.frame, false) && (frame.minX...frame.maxX).contains(pointer.x)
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
        model.covered = isShown ? barDepth : 0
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
                guard let self, self.model.isFullScreen, !self.reveal.isShown else { return }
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

/// The top row: the traffic lights, the machine switcher and the tabs. It drags the window.
@MainActor
final class TitleBar: NSView {
    static let height: CGFloat = 40
    /// Where a compact toolbar has them.
    private static let lightsX: CGFloat = 12
    private static let lightsStep: CGFloat = 23

    private let lights: [NSButton]
    private let symbols = LightSymbols()
    private let switcher: NSPopUpButton
    private let tabs: TabStrip
    private let expand = BarButton("", "")
    private var dragOffset: NSPoint?

    init(switcher: NSPopUpButton, tabs: TabStrip) {
        self.switcher = switcher
        self.tabs = tabs
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        lights = [.closeButton, .miniaturizeButton, .zoomButton].compactMap { NSWindow.standardWindowButton($0, for: style) }
        super.init(frame: .zero)
        if #available(macOS 26, *) {
            switcher.bezelStyle = .glass
            switcher.borderShape = .capsule
        } else {
            switcher.bezelStyle = .toolbar
        }
        switcher.toolTip = "Switch machine"
        switcher.setAccessibilityLabel("Machine")
        // Hides what's below it in full screen.
        wantsLayer = true
        layer?.backgroundColor = .black
        // The View menu's action, and like that for whichever window has the keyboard.
        expand.action = #selector(NSWindow.toggleFullScreen(_:))
        (lights + [symbols, switcher, tabs, expand]).forEach(addSubview)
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
        centre(switcher, x: left, size: NSSize(width: min(switcher.fittingSize.width, 200), height: 24))
        let tabsX = switcher.frame.maxX + MachineView.margin
        // Leave room to drag the window even when every tab can be reordered.
        let dragSpace: CGFloat = 80
        centre(tabs, x: tabsX, size: NSSize(width: max(bounds.width - dragSpace - tabsX, 0), height: TabStrip.height))
        centre(expand, x: bounds.width - MachineView.margin - TabStrip.height, size: NSSize(width: TabStrip.height, height: TabStrip.height))
    }

    /// The button at the end. In full screen it's a way out, so it stays without a desktop too.
    func showExpand(isLive: Bool, isFullScreen: Bool) {
        expand.isHidden = !isLive && !isFullScreen
        if isFullScreen {
            expand.show("arrow.down.right.and.arrow.up.left", "Exit Full Screen")
        } else {
            expand.show("arrow.up.left.and.arrow.down.right", "Enter Full Screen")
        }
    }

    /// The system greys out what's in a window's title bar while another one is in front.
    func setActive(_ isActive: Bool) {
        switcher.alphaValue = isActive ? 1 : 0.4
        symbols.isActive = isActive
        expand.isInActiveWindow = isActive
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

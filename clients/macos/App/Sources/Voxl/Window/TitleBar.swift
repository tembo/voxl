import AppKit

/// What the window looks like: black, with the title bar above the content.
@MainActor
final class ChromeView: NSView {
    private let titleBar: TitleBar
    private let content: NSView

    init(titleBar: TitleBar, content: NSView) {
        self.titleBar = titleBar
        self.content = content
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        [content, titleBar].forEach(addSubview)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    override func layout() {
        super.layout()
        // The view around this one too: AppKit dims all of that while a sheet is open.
        superview?.wantsLayer = true
        for layer in [layer, superview?.layer] {
            layer?.cornerRadius = window?.styleMask.contains(.fullScreen) == true ? 0 : MainWindow.cornerRadius
            layer?.cornerCurve = .continuous
            layer?.masksToBounds = true
        }
        titleBar.frame = NSRect(x: 0, y: bounds.height - TitleBar.height, width: bounds.width, height: TitleBar.height)
        content.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - TitleBar.height)
        // The shadow follows the shape, once that's been drawn.
        DispatchQueue.main.async { [weak self] in self?.window?.invalidateShadow() }
    }
}

/// The top row: the traffic lights, the machine switcher and the tabs. It drags the window.
@MainActor
final class TitleBar: NSView {
    static let height: CGFloat = 40
    /// Where a compact toolbar has them.
    private static let lightsX: CGFloat = 12
    private static let lightsStep: CGFloat = 23

    /// The switcher's arrow, as toolbars have it.
    static let arrow = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 8, weight: .bold)) ?? NSImage()

    private let lights: [NSButton]
    private let symbols = LightSymbols()
    private let switcher: NSPopUpButton
    private let tabs: TabStrip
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
        // Its own arrow only sits close to the title inside a system toolbar.
        (switcher.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        switcher.imagePosition = .imageTrailing
        switcher.toolTip = "Switch machine"
        switcher.setAccessibilityLabel("Machine")
        (lights + [symbols, switcher, tabs]).forEach(addSubview)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    override func layout() {
        super.layout()
        func centre(_ view: NSView, x: CGFloat, size: NSSize) {
            view.frame = NSRect(x: x, y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height)
        }
        for (i, light) in lights.enumerated() { centre(light, x: Self.lightsX + CGFloat(i) * Self.lightsStep, size: light.frame.size) }
        symbols.frame = lights.reduce(.null) { $0.union($1.frame) }
        let left = Self.lightsX + 3 * Self.lightsStep + 7
        centre(switcher, x: left, size: NSSize(width: min(switcher.fittingSize.width, 200), height: 24))
        let tabsX = switcher.frame.maxX + MachineView.margin
        // Leave room to drag the window even when every tab can be reordered.
        let dragSpace: CGFloat = 80
        centre(tabs, x: tabsX, size: NSSize(width: max(bounds.width - dragSpace - tabsX, 0), height: TabStrip.height))
    }

    /// The switcher's title. Its image is the arrow, so the dot goes in the text.
    static func title(_ name: String, dot: NSImage) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = dot
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        attachment.bounds = NSRect(
            x: 0, y: (font.capHeight - dot.size.height) / 2, width: dot.size.width, height: dot.size.height)
        let title = NSMutableAttributedString(attachment: attachment)
        title.append(NSAttributedString(string: " " + name))
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        title.addAttributes(
            [.font: font, .foregroundColor: NSColor.controlTextColor, .paragraphStyle: style],
            range: NSRange(location: 0, length: title.length))
        return title
    }

    /// The system greys out what's in a window's title bar while another one is in front.
    func setActive(_ isActive: Bool) {
        switcher.alphaValue = isActive ? 1 : 0.4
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

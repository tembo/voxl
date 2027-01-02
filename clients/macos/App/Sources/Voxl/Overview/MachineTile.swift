import AppKit
import QuartzCore
import VoxlKit

/// One machine in the overview: its picture with the window's rounded corners, and its name and
/// status below that.
@MainActor
final class MachineTile: NSView {
    /// The height of the name and status.
    static let caption: CGFloat = 42

    let id: UUID
    private unowned let grid: OverviewGrid
    private var session: MachineSession?
    private(set) var aspect: CGFloat = 1.6
    /// The size to draw for during a zoom, instead of the tile's.
    private var zoomSize: CGSize?

    private let card = StreamRenderer.makeLayer()
    private let ring = CALayer()
    private let name = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let dot = NSImageView()

    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ring.isHidden = !isSelected
            CATransaction.commit()
        }
    }

    init(id: UUID, grid: OverviewGrid) {
        self.id = id
        self.grid = grid
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        card.isOpaque = false
        card.maximumDrawableCount = 2
        card.cornerRadius = MainWindow.cornerRadius
        card.cornerCurve = .continuous
        card.masksToBounds = true
        card.borderWidth = 1
        ring.borderWidth = 2
        ring.cornerRadius = MainWindow.cornerRadius + 4
        ring.cornerCurve = .continuous
        ring.isHidden = true
        [ring, card].forEach { layer?.addSublayer($0) }
        name.font = .systemFont(ofSize: 13, weight: .medium)
        name.textColor = Palette.text
        status.font = .systemFont(ofSize: 11)
        status.textColor = Palette.secondaryText
        for label in [name, status] {
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.allowsExpansionToolTips = true
        }
        [name, status, dot].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    override var isFlipped: Bool { true }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The same as the card behind a message in MachineView, until there's a picture.
        card.backgroundColor = Palette.panel.cgColor
        card.borderColor = Palette.edge.cgColor
        ring.borderColor = Palette.ring.cgColor
        CATransaction.commit()
    }

    // MARK: Content

    func show(_ machine: Machine, _ session: MachineSession?, hasOwnWindow: Bool) {
        if self.session !== session {
            self.session?.view.renderer.setTile(nil)
            self.session = session
            session?.view.renderer.setTile(card)
        }
        let state = session?.state ?? .disconnected
        if let desktop = session?.desktop, desktop.width > 0, desktop.height > 0 { aspect = desktop.width / desktop.height }
        name.stringValue = machine.name
        status.stringValue = state == .connected && hasOwnWindow ? "In Its Own Window" : state.label
        dot.image = state.dot
        setAccessibilityLabel("\(machine.name), \(status.stringValue)")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // A picture from before the connection was lost.
        card.opacity = session == nil || state == .connected ? 1 : 0.35
        CATransaction.commit()
        needsLayout = true
    }

    /// Stops drawing here.
    func finish() {
        session?.view.renderer.setTile(nil)
        session = nil
    }

    // MARK: Layout

    private var picture: NSRect { NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height - Self.caption, 0)) }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        card.frame = picture
        ring.frame = picture.insetBy(dx: -4, dy: -4)
        CATransaction.commit()
        updateDrawable()
        let y = picture.maxY + 9, size = dot.image?.size ?? .zero, gap: CGFloat = 5
        // A label needs a little more than its text.
        let width = min(name.intrinsicContentSize.width.rounded(.up) + 4, max(bounds.width - size.width - gap, 0))
        let x = ((bounds.width - width - size.width - gap) / 2).rounded()
        dot.frame = NSRect(x: x, y: y + ((16 - size.height) / 2).rounded(), width: size.width, height: size.height)
        name.frame = NSRect(x: x + size.width + gap, y: y, width: width, height: 16)
        status.frame = NSRect(x: 0, y: y + 17, width: bounds.width, height: 14)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawable()
    }

    private func updateDrawable() {
        let scale = window?.backingScaleFactor ?? 2, size = zoomSize ?? picture.size
        let pixels = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        guard pixels.width > 0, pixels.height > 0, card.drawableSize != pixels || card.contentsScale != scale else { return }
        card.contentsScale = scale
        card.drawableSize = pixels
        session?.view.renderer.redraw()
    }

    // MARK: Zoom

    /// Draws as many pixels as the desktop has at this size.
    func sharpen(for size: CGSize) {
        zoomSize = size
        updateDrawable()
    }

    /// Moves the picture between its place in the grid and another frame, in the grid's
    /// coordinates. Nil is where it is now.
    func zoom(from: NSRect?, to: NSRect?, duration: Double) {
        let start = from.map(inTile) ?? card.presentation()?.frame ?? picture
        let end = to.map(inTile) ?? picture
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, to == nil else { return }
                self.zoomSize = nil
                self.updateDrawable()
            }
        }
        card.frame = end
        card.add(Self.animation("bounds", from: NSRect(origin: .zero, size: start.size), to: NSRect(origin: .zero, size: end.size), duration), forKey: "bounds")
        card.add(Self.animation("position", from: NSPoint(x: start.midX, y: start.midY), to: NSPoint(x: end.midX, y: end.midY), duration), forKey: "position")
        let show = to == nil
        for layer in [ring, name.layer, status.layer, dot.layer].compactMap({ $0 }) {
            layer.opacity = show ? 1 : 0
            layer.add(Self.animation("opacity", from: show ? 0 : 1, to: show ? 1 : 0, duration), forKey: "opacity")
        }
        CATransaction.commit()
    }

    func fade(from: Float?, to: Float, duration: Double) {
        guard let layer else { return }
        let start = from ?? layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = to
        layer.add(Self.animation("opacity", from: start, to: to, duration), forKey: "opacity")
        CATransaction.commit()
    }

    private func inTile(_ rect: NSRect) -> NSRect { convert(rect, from: superview) }

    private static func animation(_ key: String, from: Any, to: Any, _ duration: Double) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
        return animation
    }

    // MARK: Mouse and VoiceOver

    override var mouseDownCanMoveWindow: Bool { false }
    /// The whole tile is one target.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) {}
    /// Once the button is up, so that no part of the click is left for the machine.
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { grid.press(self) }
    }

    override func isAccessibilityFocused() -> Bool { isSelected }
    override func accessibilityPerformPress() -> Bool {
        grid.press(self)
        return true
    }
}

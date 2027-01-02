import AppKit
import VoxlKit
import VoxlProtocol

/// The tiles. Takes the mouse and keyboard while it's there, so no machine does.
@MainActor
final class OverviewGrid: NSView {
    private let model: AppModel
    private let fullScreen: FullScreen
    private let choose: (UUID) -> Void
    private let cancel: () -> Void
    private let scroll = NSScrollView()
    private let content = Content()
    private(set) var tiles: [MachineTile] = []
    private var layoutGrid = MachineGrid(aspects: [], in: .zero, caption: 0)
    private(set) var selected: UUID?
    /// Closing: the tiles stay where they are, whatever changes.
    private var isFrozen = false

    /// Flipped, like the grid's coordinates.
    private final class Content: NSView {
        override var isFlipped: Bool { true }
    }

    init(
        model: AppModel, fullScreen: FullScreen, selected: UUID?, choose: @escaping (UUID) -> Void,
        cancel: @escaping () -> Void
    ) {
        self.model = model
        self.fullScreen = fullScreen
        self.selected = selected
        self.choose = choose
        self.cancel = cancel
        super.init(frame: .zero)
        wantsLayer = true
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = content
        addSubview(scroll)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("All Machines")
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
        observe()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = Palette.frame.cgColor }

    // MARK: Content

    private func observe() {
        guard !isFrozen else { return }
        withObservationTracking {
            update()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func update() {
        // In the order of the tabs, then those that aren't open.
        let open = model.library.tabs
        let machines = open.compactMap { id in model.machines.first { $0.id == id } }
            + model.machines.filter { !open.contains($0.id) }
        let old = Dictionary(uniqueKeysWithValues: tiles.map { ($0.id, $0) })
        tiles = machines.map { old[$0.id] ?? MachineTile(id: $0.id, grid: self) }
        for tile in old.values where !tiles.contains(tile) {
            tile.finish()
            tile.removeFromSuperview()
        }
        for (tile, machine) in zip(tiles, machines) {
            tile.show(machine, model.sessions[machine.id], hasOwnWindow: model.library.expanded.contains(machine.id))
            if tile.superview == nil { content.addSubview(tile) }
        }
        if !tiles.contains(where: { $0.id == selected }) { selected = tiles.first?.id }
        for tile in tiles { tile.isSelected = tile.id == selected }
        content.setAccessibilityChildren(tiles)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard !isFrozen, bounds.width > 0 else { return }
        scroll.frame = bounds
        layoutGrid = MachineGrid(aspects: tiles.map(\.aspect), in: bounds.size, caption: MachineTile.caption)
        content.frame = NSRect(x: 0, y: 0, width: bounds.width, height: layoutGrid.height)
        for (tile, picture) in zip(tiles, layoutGrid.pictures) {
            tile.frame = NSRect(x: picture.minX, y: picture.minY, width: picture.width, height: picture.height + MachineTile.caption)
        }
    }

    private func select(_ id: UUID, reveals: Bool) {
        guard selected != id else { return }
        selected = id
        for tile in tiles { tile.isSelected = tile.id == id }
        guard reveals, let tile = tiles.first(where: { $0.id == id }) else { return }
        content.scrollToVisible(tile.frame.insetBy(dx: 0, dy: -MachineGrid.gap))
        NSAccessibility.post(element: tile, notification: .focusedUIElementChanged)
    }

    func press(_ tile: MachineTile) { if !isFrozen { choose(tile.id) } }

    /// The overview is closing.
    func freeze() { isFrozen = true }

    /// It's gone.
    func finish() {
        isFrozen = true
        for tile in tiles { tile.finish() }
    }

    // MARK: Zoom

    /// Where a machine's desktop, or its message, is while the overview isn't there.
    private func desktopFrame(_ session: MachineSession) -> NSRect {
        let margin = fullScreen.isOn ? 0 : MachineView.margin
        let area = NSRect(
            x: margin, y: 0, width: max(bounds.width - 2 * margin, 1), height: max(bounds.height - margin, 1))
        let frame: NSRect
        if session.isLive, session.desktop.width > 0, session.desktop.height > 0 {
            let scale = min(area.width / session.desktop.width, area.height / session.desktop.height)
            let size = NSSize(width: session.desktop.width * scale, height: session.desktop.height * scale)
            frame = NSRect(
                x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
        } else {
            frame = area
        }
        return content.convert(frame, from: self)
    }

    private var front: (tile: MachineTile, session: MachineSession)? {
        guard let session = model.selected, let tile = tiles.first(where: { $0.id == session.id }) else { return nil }
        return (tile, session)
    }

    /// Puts the machine that's on screen in its tile at that size, so the zoom starts sharp.
    func prepareToOpen() {
        guard let (tile, session) = front else { return }
        tile.sharpen(for: desktopFrame(session).size)
    }

    func open(duration: Double) {
        guard let (tile, session) = front else { return }
        raise(tile)
        tile.zoom(from: desktopFrame(session), to: nil, duration: duration)
        for other in tiles where other !== tile { other.fade(from: 0, to: 1, duration: duration) }
    }

    /// False if there's no tile to go into.
    func close(into session: MachineSession, duration: Double) -> Bool {
        guard let tile = tiles.first(where: { $0.id == session.id }) else { return false }
        scroll.frame = bounds
        raise(tile)
        let frame = desktopFrame(session)
        tile.sharpen(for: frame.size)
        tile.zoom(from: nil, to: frame, duration: duration)
        for other in tiles where other !== tile { other.fade(from: nil, to: 0, duration: duration / 2) }
        return true
    }

    private func raise(_ tile: MachineTile) {
        for other in tiles { other.layer?.zPosition = other === tile ? 1 : 0 }
    }

    // MARK: Mouse and keyboard

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    /// Clicks beside the tiles, and all of them while it closes, end here.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return !isFrozen && (hit is MachineTile || hit is NSScroller) ? hit : self
    }
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) { if !isFrozen { scroll.scrollWheel(with: event) } }

    override func mouseMoved(with event: NSEvent) {
        guard !isFrozen else { return }
        let point = content.convert(event.locationInWindow, from: nil)
        if let tile = tiles.first(where: { $0.frame.contains(point) }) { select(tile.id, reveals: false) }
    }

    override func keyDown(with event: NSEvent) {
        guard !isFrozen else { return }
        switch event.keyCode {
        case 123: move(.left)
        case 124: move(.right)
        case 125: move(.down)
        case 126: move(.up)
        // Return, Enter and the space bar. A held one may be from before the overview.
        case 36, 76, 49:
            if !event.isARepeat, let selected { choose(selected) }
        case 53: if !event.isARepeat { cancel() }
        default: break
        }
    }

    override func cancelOperation(_ sender: Any?) { if !isFrozen { cancel() } }

    private func move(_ direction: MachineGrid.Direction) {
        guard !tiles.isEmpty else { return }
        let index = tiles.firstIndex { $0.id == selected } ?? 0
        select(tiles[layoutGrid.move(from: index, direction)].id, reveals: true)
    }
}

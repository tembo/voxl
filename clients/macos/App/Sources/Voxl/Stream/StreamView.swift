import AppKit
import VoxlProtocol

/// A machine's desktop: draws it, and sends it the mouse and keyboard while it has focus.
@MainActor
final class StreamView: NSView {
    let renderer = StreamRenderer()
    /// Sends to the machine; nil while there's no connection.
    var send: ((Command) -> Void)?
    var sendClipboardImage: ((Data) -> Void)?
    var pasteboard: NSPasteboard = .general
    var clipboardClock: () -> ContinuousClock.Instant = { .now }
    /// Test hook for AppKit key-window state when running without an activated app.
    var clipboardWindowState: (() -> (isKey: Bool, otherIsKey: Bool))?
    /// Whether the machine takes input: only while it's the one on screen, uncovered.
    var acceptsInput = false {
        didSet {
            guard acceptsInput != oldValue else { return }
            if !acceptsInput { releaseKeys() }
            updateClipboardFocus()
            window?.invalidateCursorRects(for: self)
        }
    }
    /// Whether this window has the keyboard. While another app does there's no such window, and
    /// scrolling works as it does everywhere.
    private var isInUse: Bool { acceptsInput && (NSApp.keyWindow == nil || window?.isKeyWindow == true) }
    /// How far the title bar reaches down over the window. The pointer is the bar's there.
    var covered: CGFloat = 0 {
        didSet { if covered != oldValue { window?.invalidateCursorRects(for: self) } }
    }
    /// The first picture of a stream is on screen.
    var onPresented: ((_ stream: UInt64) -> Void)?

    private var hello: Hello?
    private var held = HeldInput()
    private var clipboard = RemoteClipboardGate()
    private var cursor = NSCursor.arrow
    private var cursorImage: CursorImage?
    private var lastMove: (x: Int, y: Int)?
    private var keyUps: Any?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        renderer.setOnPresented { [weak self] stream in
            Task { @MainActor in self?.onPresented?(stream) }
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    override func makeBackingLayer() -> CALayer { renderer.layer }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: Picture

    func show(_ hello: Hello) {
        self.hello = hello
        layoutPicture()
        window?.invalidateCursorRects(for: self)
    }

    override func layout() {
        super.layout()
        layoutPicture()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutPicture()
        applyCursor()
    }

    private var scale: Double { Double(window?.backingScaleFactor ?? 2) }

    /// The desktop's place in this view, in backing pixels so it lands on whole ones.
    private var fit: DesktopFit? {
        guard let hello else { return nil }
        return DesktopFit(
            desktopWidth: hello.width, desktopHeight: hello.height,
            viewWidth: (bounds.width * scale).rounded(), viewHeight: (bounds.height * scale).rounded())
    }

    private func layoutPicture() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        renderer.layer.contentsScale = scale
        renderer.layer.drawableSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        renderer.redraw()
        applyCursor()
    }

    // MARK: Cursor

    func setCursor(_ image: CursorImage) {
        cursorImage = image
        applyCursor()
    }

    /// The remote's cursor as this Mac's own, at the size the desktop is shown but never
    /// smaller than a normal pointer (web/src/client/cursor.ts).
    private func applyCursor() {
        guard let image = cursorImage else { return }
        if image.isHidden {
            cursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }, hotSpot: .zero)
        } else if let cg = Self.picture(image), let fit {
            let longer = Double(max(image.width, image.height))
            let k = min(max(1 / (fit.desktopPerView * scale), 24 / longer), 128 / longer)
            cursor = NSCursor(
                image: NSImage(cgImage: cg, size: NSSize(width: Double(image.width) * k, height: Double(image.height) * k)),
                hotSpot: NSPoint(x: Double(image.hotX) * k, y: Double(image.hotY) * k))
        }
        window?.invalidateCursorRects(for: self)
    }

    private static func picture(_ c: CursorImage) -> CGImage? {
        guard let provider = CGDataProvider(data: c.rgba as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: c.width, height: c.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: c.width * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    override func resetCursorRects() {
        guard acceptsInput, let fit else { return }
        let r = NSRect(x: fit.x / scale, y: fit.y / scale, width: fit.width / scale, height: fit.height / scale)
        var visible = r.intersection(bounds)
        let top = min(max(visible.minY, uncoveredY), visible.maxY)
        visible.size.height = visible.maxY - top
        visible.origin.y = top
        addCursorRect(visible, cursor: cursor)
    }

    /// Where this view comes out from under the title bar.
    private var uncoveredY: CGFloat {
        guard covered > 0, let window else { return 0 }
        return convert(NSPoint(x: 0, y: window.frame.height - covered), from: nil).y
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func move(_ e: NSEvent) {
        guard acceptsInput, let fit else { return }
        let p = convert(e.locationInWindow, from: nil)
        let at = fit.desktopPoint(x: p.x * scale, y: p.y * scale)
        if let last = lastMove, last == at { return }
        lastMove = at
        send?(.move(x: at.x, y: at.y))
    }

    private func button(_ e: NSEvent, down: Bool) {
        // The right button also reaches a window behind the one in use.
        guard down ? isInUse : acceptsInput else { return }
        // Mac numbers: left, right, middle, back, forward. X's: 1, 3, 2, 8, 9.
        let numbers = [1, 3, 2, 8, 9]
        guard numbers.indices.contains(e.buttonNumber), let command = held.button(numbers[e.buttonNumber], down: down) else { return }
        move(e)
        send(command)
    }

    override func mouseMoved(with e: NSEvent) {
        if covered == 0 || convert(e.locationInWindow, from: nil).y >= uncoveredY { move(e) }
    }
    override func mouseDragged(with e: NSEvent) { move(e) }
    override func rightMouseDragged(with e: NSEvent) { move(e) }
    override func otherMouseDragged(with e: NSEvent) { move(e) }
    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        button(e, down: true)
    }
    override func mouseUp(with e: NSEvent) { button(e, down: false) }
    override func rightMouseDown(with e: NSEvent) { button(e, down: true) }
    override func rightMouseUp(with e: NSEvent) { button(e, down: false) }
    override func otherMouseDown(with e: NSEvent) { button(e, down: true) }
    override func otherMouseUp(with e: NSEvent) { button(e, down: false) }

    override func scrollWheel(with e: NSEvent) {
        guard isInUse, let fit else { return }
        move(e)
        // AppKit's positive delta moves the content down, voxl's scrolls down. A wheel
        // without precise deltas counts lines.
        let k = -(e.hasPreciseScrollingDeltas ? 1 : 40) * fit.desktopPerView * scale
        let dx = e.scrollingDeltaX * k, dy = e.scrollingDeltaY * k
        if abs(dx) >= 0.05 || abs(dy) >= 0.05 { send?(.scroll(dx: dx, dy: dy)) }
    }

    // MARK: Keyboard

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        releaseKeys()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let keyUps { NSEvent.removeMonitor(keyUps) }
        keyUps = nil
        updateClipboardFocus()
        guard let window else { return }
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidResignKey), name: NSWindow.didResignKeyNotification, object: window)
        // AppKit doesn't deliver the key up of a key released while Command is held.
        keyUps = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] e in
            if e.modifierFlags.contains(.command) { self?.keyUp(with: e) }
            return e
        }
    }

    @objc private func windowDidBecomeKey() {
        updateClipboardFocus()
    }

    @objc private func windowDidResignKey() {
        releaseKeys()
        updateClipboardFocus()
    }

    override func resignFirstResponder() -> Bool {
        releaseKeys()
        return true
    }

    /// Lets go of what's held down here, so nothing stays held when this loses focus.
    @objc func releaseKeys() {
        lastMove = nil
        send(held.releaseAll())
    }

    private func send(_ command: Command?) {
        if let command { send?(command) }
    }

    /// Shortcuts that switch machines or run the app stay here; every other one goes to the
    /// machine, before the menus see it.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard isInUse, e.type == .keyDown, window?.firstResponder === self, !Self.belongsToApp(e) else { return false }
        keyDown(with: e)
        return true
    }

    private static func belongsToApp(_ e: NSEvent) -> Bool {
        let flags = e.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = e.charactersIgnoringModifiers ?? ""
        if e.keyCode == 48 { return flags == .control || flags == [.control, .shift] }
        if flags == [.control, .command] { return key == "f" || key == "u" || key == "l" || key == "m" }
        // Show All Machines, with or without Shift applied to the backslash.
        if flags == [.command, .shift] { return key == "\\" || key == "|" }
        return flags == .command && key.count == 1 && "123456789tkqhm,".contains(key)
    }

    private func currentWindowKeyState() -> (isKey: Bool, otherIsKey: Bool) {
        if let clipboardWindowState { return clipboardWindowState() }
        guard let window else { return (false, true) }
        let isKey = window.isKeyWindow
        let otherIsKey = NSApp.keyWindow != nil && NSApp.keyWindow !== window
        return (isKey, otherIsKey)
    }

    func updateClipboardFocus() {
        let state = currentWindowKeyState()
        let focused = acceptsInput && state.isKey
        let allowGrace = !state.isKey && !state.otherIsKey
        clipboard.setFocused(
            focused, allowGrace: allowGrace, pasteboardChangeCount: pasteboard.changeCount, now: clipboardClock())
    }

    func resetClipboard() {
        clipboard.reset()
    }

    /// Writes text or a PNG image received from the remote desktop to the Mac pasteboard when
    /// this machine is focused (or was just left for another Mac app).
    @discardableResult
    func receiveClipboard(_ item: ClipboardItem) -> Bool {
        let state = currentWindowKeyState()
        let focused = acceptsInput && state.isKey
        guard clipboard.shouldApply(
            item, isFocused: focused, otherWindowIsKey: state.otherIsKey,
            pasteboardChangeCount: pasteboard.changeCount, now: clipboardClock()
        ) else { return false }
        pasteboard.clearContents()
        let ok: Bool = switch item {
        case .text(let text): pasteboard.setString(text, forType: .string)
        case .png(let png): pasteboard.setData(png, forType: .png)
        }
        if ok { clipboard.noteWritten(item, pasteboardChangeCount: pasteboard.changeCount) }
        return ok
    }

    /// Only an explicit paste into the focused stream may read the Mac clipboard.
    @objc func paste(_ sender: Any?) {
        paste(shift: false)
    }

    private func paste(shift: Bool) {
        // The menu's Paste looks for a view here while another window of voxl has the keyboard.
        guard isInUse, window?.firstResponder === self, let hello, !hello.readOnly, let send else { return }
        let changeCount = pasteboard.changeCount
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            clipboard.noteSent(.text(text), pasteboardChangeCount: changeCount)
            send(.clipboard(text))
        } else if let sendClipboardImage, pasteboard.availableType(from: [.fileURL]) == nil,
                  let png = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff).flatMap({
                      NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:])
                  }), !png.isEmpty {
            clipboard.noteSent(.png(png), pasteboardChangeCount: changeCount)
            sendClipboardImage(png)
        } else {
            // Never paste stale remote text when the Mac clipboard format is unsupported.
            NSSound.beep()
            return
        }
        // The menu can invoke Paste without a physical Command key. Restore held keys
        // after the tap and never wait for a Command-modified key-up from AppKit.
        let modifier = Keysym.modifier(.command, right: false, remoteOS: hello.os)
        let needsCommand = held.keysym(of: 55) == nil && !(hello.os == "macos" && held.keysym(of: 54) != nil)
        if needsCommand { send(.key(modifier, down: true)) }
        let v = Keysym.character(shift ? "V" : "v")
        send(.key(v, down: true))
        send(.key(v, down: false))
        if needsCommand { send(.key(modifier, down: false)) }
    }

    override func keyDown(with e: NSEvent) {
        guard acceptsInput else { return }
        syncModifiers(e.modifierFlags)
        if e.isARepeat, let keysym = held.keysym(of: e.keyCode) {
            send?(.key(keysym, down: true))
            return
        }
        let shortcut = !e.modifierFlags.isDisjoint(with: [.command, .control])
        let typed = e.characters(byApplyingModifiers: e.modifierFlags.intersection([.shift, .capsLock])) ?? ""
        guard let keysym = Keysym.key(code: e.keyCode, characters: typed, shortcut: shortcut) else { return }
        let flags = e.modifierFlags.intersection([.command, .control, .option, .shift])
        if (flags == .command || flags == [.command, .shift]),
           (keysym == Keysym.character("v") || keysym == Keysym.character("V")),
           hello?.os == "macos" || held.keysym(of: 54) == nil {
            if !e.isARepeat { paste(shift: flags.contains(.shift)) }
            return
        }
        // Down already if its key up got lost: then this repeats it.
        send(held.press(e.keyCode, as: keysym) ?? .key(keysym, down: true))
    }

    override func keyUp(with e: NSEvent) {
        send(held.release(e.keyCode))
    }

    override func flagsChanged(with e: NSEvent) {
        guard acceptsInput, let (modifier, right) = Keysym.modifier(code: e.keyCode) else { return }
        let keysym = Keysym.modifier(modifier, right: right, remoteOS: hello?.os)
        if Self.isDown(modifier, right: right, e.modifierFlags) {
            guard let press = held.press(e.keyCode, as: keysym) else { return }
            send(press)
        } else {
            send(held.release(e.keyCode))
        }
        syncModifiers(e.modifierFlags)
    }

    /// Matches the machine's modifiers to what's really held: one that went down before
    /// this view had the keyboard (Command held on from ⌘1) or came up after it lost it.
    private func syncModifiers(_ flags: NSEvent.ModifierFlags) {
        let all: [(Keysym.Modifier, NSEvent.ModifierFlags, left: UInt16, right: UInt16)] = [
            (.shift, .shift, 56, 60), (.control, .control, 59, 62), (.option, .option, 58, 61), (.command, .command, 55, 54),
        ]
        for (modifier, flag, left, right) in all {
            if !flags.contains(flag) {
                for code in [left, right] { send(held.release(code)) }
            } else if held.keysym(of: left) == nil, held.keysym(of: right) == nil {
                send(held.press(left, as: Keysym.modifier(modifier, right: false, remoteOS: hello?.os)))
            }
        }
    }

    /// Whether this very key is down, not just its twin on the other side: the low bits of
    /// the flags tell them apart (NX_DEVICE…KEYMASK in IOLLEvent.h).
    private static func isDown(_ m: Keysym.Modifier, right: Bool, _ flags: NSEvent.ModifierFlags) -> Bool {
        let (any, sides): (NSEvent.ModifierFlags, (UInt, UInt)) = switch m {
        case .shift: (.shift, (0x2, 0x4))
        case .control: (.control, (0x1, 0x2000))
        case .option: (.option, (0x20, 0x40))
        case .command: (.command, (0x8, 0x10))
        }
        guard flags.contains(any) else { return false }
        // Events made by software may leave the side out.
        let side = flags.rawValue & (sides.0 | sides.1)
        return side == 0 || side & (right ? sides.1 : sides.0) != 0
    }
}

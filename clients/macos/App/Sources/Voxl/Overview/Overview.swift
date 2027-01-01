import AppKit
import VoxlKit

/// Opens and closes the overview: every saved machine as a tile, over the main window's content.
@MainActor
final class Overview {
    private static let duration = 0.28

    private unowned let window: MainWindow
    private let model: AppModel
    private var grid: OverviewGrid?
    /// The machine's own window the overview was opened from, for going back.
    private weak var origin: MainWindow?
    /// Counts openings and closings, so that what an earlier one put off doesn't happen.
    private var turn = 0
    /// Holds back the key that closed the overview until it's let go of.
    private var heldKey: Any?

    init(window: MainWindow, model: AppModel) {
        self.window = window
        self.model = model
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(becameKey), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(windowCloses), name: NSWindow.willCloseNotification, object: window)
    }

    var isOpen: Bool { model.isShowingAll }

    /// The menu item and its shortcut: opens the overview, or goes back to where it was opened.
    func toggle(from front: MainWindow) {
        // A held shortcut repeats.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        guard window.attachedSheet == nil else { return }
        if isOpen, front === window { cancel() } else { open(from: front) }
    }

    func open(from front: MainWindow) {
        origin = front === window ? nil : front
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        guard !isOpen, let chrome = window.chromeView else { return }
        turn += 1
        let turn = turn
        // First of all, no machine gets any more input and what's held down there is let go of.
        model.isShowingAll = true
        for session in model.sessions.values { session.view.acceptsInput = false }
        grid?.finish()
        let grid = OverviewGrid(
            model: model, fullScreen: window.fullScreen, selected: front.session?.id,
            choose: { [weak self] in self?.choose($0) }, cancel: { [weak self] in self?.cancel() })
        self.grid = grid
        // Not visible until the tiles have their pictures.
        grid.alphaValue = 0
        chrome.overlay = grid
        chrome.layoutSubtreeIfNeeded()
        window.makeFirstResponder(grid)
        window.showVideo()
        let zooms = origin == nil && !Self.reducesMotion
        if zooms { grid.prepareToOpen() }
        Task {
            try? await Task.sleep(for: .milliseconds(35))
            guard turn == self.turn else { return }
            chrome.hidesContent = true
            if zooms {
                grid.alphaValue = 1
                grid.open(duration: Self.duration)
            } else {
                fade(grid, to: 1)
            }
        }
    }

    private func choose(_ id: UUID) {
        holdKey()
        origin = nil
        window.show(id)
        // Unless it had nothing to do because the machine was there already.
        leave()
    }

    /// Back to where the overview was opened.
    private func cancel() {
        holdKey()
        let origin = origin
        self.origin = nil
        if let origin, origin.isVisible { origin.makeKeyAndOrderFront(nil) }
        leave()
    }

    /// Closes the overview, into the main window's machine if that's where the user goes.
    func leave() {
        guard isOpen, let grid, let chrome = window.chromeView else { return }
        turn += 1
        let turn = turn
        origin = nil
        grid.freeze()
        model.isShowingAll = false
        chrome.hidesContent = false
        window.showVideo()
        // The machine may have another shape than the one before.
        window.fit()
        chrome.layoutSubtreeIfNeeded()
        let session = model.selected
        var wait = Self.duration
        if window.isKeyWindow, !Self.reducesMotion, let session, grid.close(into: session, duration: Self.duration) {
        } else {
            wait = 0.15
            fade(grid, to: 0)
        }
        Task {
            try? await Task.sleep(for: .seconds(wait))
            // The tile stays over the desktop until that has a picture of its own, but not long.
            for _ in 0..<30 where turn == self.turn && session?.state == .connected && session?.takesInput == false {
                try? await Task.sleep(for: .milliseconds(16))
            }
            if turn == self.turn { remove() }
        }
    }

    private func remove() {
        grid?.finish()
        grid = nil
        window.chromeView?.overlay = nil
    }

    private func fade(_ grid: NSView, to alpha: CGFloat) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            grid.animator().alphaValue = alpha
        }
    }

    /// Another window of a machine is in use now, so its machine gets input again.
    @objc private func becameKey(_ notification: Notification) {
        if isOpen, let other = notification.object as? MainWindow, other !== window { leave() }
    }

    @objc private func windowCloses() {
        guard isOpen else { return }
        turn += 1
        origin = nil
        model.isShowingAll = false
        window.chromeView?.hidesContent = false
        window.showVideo()
        remove()
    }

    /// The key that chose a machine may still be down, and it repeats: that's not for the machine.
    private func holdKey() {
        guard let event = NSApp.currentEvent, event.type == .keyDown else { return }
        let code = event.keyCode
        endHold()
        heldKey = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard event.keyCode == code else { return event }
            if event.type == .keyDown, event.isARepeat { return nil }
            MainActor.assumeIsolated { self?.endHold() }
            return event
        }
    }

    private func endHold() {
        if let heldKey { NSEvent.removeMonitor(heldKey) }
        heldKey = nil
    }

    private static var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

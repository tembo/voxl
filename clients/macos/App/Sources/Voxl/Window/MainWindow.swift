import AppKit
import SwiftUI

/// The black window: one SwiftUI view from edge to edge, with the traffic lights moved in
/// to line up with the tabs.
@MainActor
final class MainWindow: NSWindow {
    init(model: AppModel) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 832),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        title = "voxl Desktop"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        backgroundColor = .black
        isReleasedWhenClosed = false
        // Tabs are dragged in what is the title bar, so the window only moves from the empty
        // parts of it (WindowDragArea).
        isMovable = false
        tabbingMode = .disallowed
        minSize = NSSize(width: 720, height: 480)

        let chrome = WindowChrome()
        let content = NSHostingView(rootView: RootView().environment(model).environment(chrome))
        content.safeAreaRegions = []
        content.sizingOptions = []
        contentView = content
        center()
        setFrameAutosaveName("main")

        let center = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didExitFullScreenNotification, NSWindow.didEndLiveResizeNotification] {
            center.addObserver(self, selector: #selector(placeButtons), name: name, object: self)
        }
        center.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: self, queue: .main) { _ in
            MainActor.assumeIsolated { chrome.isFullScreen = true }
        }
        center.addObserver(forName: NSWindow.willExitFullScreenNotification, object: self, queue: .main) { _ in
            MainActor.assumeIsolated { chrome.isFullScreen = false }
        }
        placeButtons()
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        super.makeKeyAndOrderFront(sender)
        placeButtons()
    }

    /// Centres the traffic lights in the tab strip. AppKit puts them back when it lays out
    /// the title bar, so this runs after everything that makes it do so.
    @objc private func placeButtons() {
        guard !styleMask.contains(.fullScreen) else { return }
        let buttons = [ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap(standardWindowButton)
        guard let first = buttons.first, let bar = first.superview, let container = bar.superview else { return }
        var frame = container.frame
        frame.size.height = Design.stripHeight
        frame.origin.y = self.frame.height - Design.stripHeight
        container.frame = frame
        for (i, button) in buttons.enumerated() {
            button.setFrameOrigin(NSPoint(
                x: Design.lightsInset + CGFloat(i) * Design.lightsSpacing,
                y: ((Design.stripHeight - button.frame.height) / 2).rounded()))
        }
    }
}

/// What the views need to know about the window around them.
@MainActor @Observable
final class WindowChrome {
    /// Full screen has no traffic lights to leave room for.
    var isFullScreen = false
}

/// The empty part of the tab strip: drags the window, and zooms it on a double click.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class DragView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            guard event.clickCount == 2 else { window?.performDrag(with: event); return }
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window?.performMiniaturize(nil)
            case "None": break
            default: window?.performZoom(nil)
            }
        }
    }
}

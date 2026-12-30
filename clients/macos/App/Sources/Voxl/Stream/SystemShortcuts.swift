import AppKit
import Carbon.HIToolbox
import Synchronization
import VoxlProtocol

/// Sends ⌘Tab and ⌘Space to the machine on screen instead of this Mac, if the user turned
/// that on.
///
/// macOS acts on these before any app sees them. With Accessibility permission an event tap
/// sees them first. It's only there while a machine has the keyboard.
@MainActor
final class SystemShortcuts {
    static let shared = SystemShortcuts()

    private static let onKey = "sendSystemShortcuts", explainedKey = "explainedSystemShortcuts"
    /// How long the tap keeps the shortcuts without hearing from the main thread, in seconds.
    private static let lease = 3.0

    private var routing = ShortcutRouting()
    private var tap: KeyTap?
    /// macOS refused the last one, whatever it says about the permission.
    private var tapFailed = false
    /// The desktop the shortcuts go to now.
    private weak var target: StreamView?
    private var timer: Timer?

    func start() {
        routing.isOn = UserDefaults.standard.bool(forKey: Self.onKey)
        let center = NotificationCenter.default
        for name in [
            NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
        ] {
            center.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(menuOpened), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(menuClosed), name: NSMenu.didEndTrackingNotification, object: nil)
        refresh()
    }

    @objc private func menuOpened() {
        routing.isMenuOpen = true
        refresh()
    }

    @objc private func menuClosed() {
        routing.isMenuOpen = false
        refresh()
    }

    /// Goes by how things are now. Permission and Secure Input change without telling the
    /// app, so this also runs every second while it's on and the app is in front.
    @objc func refresh() {
        let window = NSApp.keyWindow
        let view = window?.firstResponder as? StreamView
        routing.isInFront = NSApp.isActive && window?.attachedSheet == nil
        routing.takesInput = view?.takesKeys == true
        routing.isPermitted = routing.isOn && AXIsProcessTrusted()
        routing.isSecureInput = IsSecureEventInputEnabled()

        let polls = routing.isOn && NSApp.isActive
        if polls, timer == nil {
            let timer = Timer(timeInterval: 1, target: self, selector: #selector(refresh), userInfo: nil, repeats: true)
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else if !polls {
            timer?.invalidate()
            timer = nil
        }

        if !routing.captures || view !== target || tap?.isEnabled == false { stop() }
        guard routing.captures else { return }
        if tap == nil {
            tap = KeyTap { [weak self] in self?.target?.releaseKeys() }
            tapFailed = tap == nil
        }
        if tap != nil { target = view }
        tap?.capture(for: Self.lease)
    }

    private func stop() {
        guard let tap else { return }
        tap.stop()
        self.tap = nil
        // ⌘ may come up where this app doesn't see it.
        target?.releaseKeys()
        target = nil
    }

    // MARK: Menu item

    /// A tick only while it works. With a dash, the line below says what's in the way.
    func show(in item: NSMenuItem) {
        refresh()
        if tapFailed { routing.isPermitted = false }
        switch routing.status {
        case .off: (item.state, item.subtitle) = (.off, nil)
        case .ready: (item.state, item.subtitle) = (.on, nil)
        case .needsPermission: (item.state, item.subtitle) = (.mixed, "Needs Accessibility permission in System Settings")
        case .secureInput: (item.state, item.subtitle) = (.mixed, "Paused while a password field is in use")
        }
    }

    func toggle(in window: NSWindow) {
        if routing.isOn { return set(false) }
        if AXIsProcessTrusted(), UserDefaults.standard.bool(forKey: Self.explainedKey) { return set(true) }
        guard window.attachedSheet == nil else { return NSSound.beep() }
        let alert = NSAlert()
        alert.messageText = "Send ⌘Tab and ⌘Space to the machine?"
        alert.informativeText = """
            macOS keeps these shortcuts for itself, so voxl needs Accessibility permission to pass them on.

            Press ⌃⌥⌘K at any time to turn this off or on again.
            """
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .alertFirstButtonReturn, let self else { return }
            UserDefaults.standard.set(true, forKey: Self.explainedKey)
            set(true)
            // The value of kAXTrustedCheckOptionPrompt, which Swift 6 takes for mutable state.
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
    }

    private func set(_ on: Bool) {
        routing.isOn = on
        UserDefaults.standard.set(on, forKey: Self.onKey)
        refresh()
    }

    enum Taken { case press, repeated }

    /// What kind of event the tap took; nil if it didn't take this one.
    static func taken(_ e: NSEvent) -> Taken? {
        switch e.cgEvent?.getIntegerValueField(.eventSourceUserData) {
        case KeyTap.marker: .press
        case KeyTap.repeatMarker: .repeated
        default: nil
        }
    }
}

/// An event tap that takes the system shortcuts and posts them straight back to this app,
/// which skips the system's own handling (the approach of KeyCapture.swift in
/// tembo/voxl#121). Every other key passes through unchanged.
///
/// Typing in every app waits for a tap's answer, so it has its own thread, and never waits for
/// the main one.
private final class KeyTap: Sendable {
    /// Mark the events posted back: "voxl". macOS doesn't deliver repeats posted to one app, so
    /// they go as presses with a mark of their own.
    static let marker: Int64 = 0x766f_786c, repeatMarker = marker + 1

    private struct State {
        var filter = ShortcutFilter()
        // Set once, before the tap's thread starts.
        nonisolated(unsafe) var port: CFMachPort?
    }
    private let state = Mutex(State())
    private let onInterrupted: @MainActor @Sendable () -> Void

    /// Nil without permission. `onInterrupted` is called when macOS turned the tap off for a
    /// moment, so key events may have been missed. Not on the main actor, or its closures would
    /// be too, and trap on the tap's thread.
    init?(onInterrupted: @escaping @MainActor @Sendable () -> Void) {
        self.onInterrupted = onInterrupted
        let mask = 1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, me in
                guard let me else { return Unmanaged.passUnretained(event) }
                return Unmanaged<KeyTap>.fromOpaque(me).takeUnretainedValue().tapped(type, event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return nil }
        state.withLock { $0.port = port }
        // The thread keeps this object until the port is invalid, and no callback comes after.
        let thread = Thread { [self] in
            guard let port = state.withLock({ $0.port }) else { return }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
            while CFMachPortIsValid(port) { CFRunLoopRunInMode(.defaultMode, 60, true) }
        }
        thread.name = "voxl.shortcuts"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    var isEnabled: Bool { state.withLock { $0.port.map { CGEvent.tapIsEnabled(tap: $0) } ?? false } }

    func capture(for seconds: Double) {
        state.withLock { $0.filter.capture(until: Self.now + seconds) }
    }

    func stop() {
        state.withLock {
            guard let port = $0.port else { return }
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
            $0.port = nil
        }
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    private func tapped(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            state.withLock {
                $0.filter.reset()
                if let port = $0.port { CGEvent.tapEnable(tap: port, enable: true) }
            }
            Task { @MainActor in onInterrupted() }
            return pass
        }
        let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let modifiers = Modifiers(rawValue: UInt(event.flags.rawValue))
        let taken = state.withLock {
            $0.filter.takes(code: code, down: type == .keyDown, isRepeat: isRepeat, modifiers: modifiers, at: Self.now)
        }
        guard taken else { return pass }
        event.setIntegerValueField(.eventSourceUserData, value: isRepeat ? Self.repeatMarker : Self.marker)
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        event.postToPid(getpid())
        return nil
    }
}

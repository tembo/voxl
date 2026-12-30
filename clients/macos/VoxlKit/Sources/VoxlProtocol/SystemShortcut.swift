/// The modifier keys held during a key event, as AppKit and Core Graphics number them.
public struct Modifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }

    public static let shift = Modifiers(rawValue: 1 << 17)
    public static let control = Modifiers(rawValue: 1 << 18)
    public static let option = Modifiers(rawValue: 1 << 19)
    public static let command = Modifiers(rawValue: 1 << 20)

    /// The low bits tell a key from its twin on the other side (NX_DEVICE…KEYMASK in
    /// IOLLEvent.h).
    static let rightCommand = Modifiers(rawValue: 0x10), leftCommand = Modifiers(rawValue: 0x8)
}

/// The shortcuts macOS keeps for itself that can go to a machine instead.
public enum SystemShortcut: Equatable, Sendable {
    /// ⌘Tab and ⌘⇧Tab.
    case switchApps
    /// ⌘Space.
    case launcher

    /// Nil for every other key, and for these with any other modifier held.
    public init?(code: UInt16, modifiers: Modifiers) {
        switch (code, modifiers.intersection([.shift, .control, .option, .command])) {
        case (48, .command), (48, [.command, .shift]): self = .switchApps
        case (49, .command): self = .launcher
        default: return nil
        }
    }
}

/// Whether system shortcuts go to the machine, and if not, why.
public struct ShortcutRouting: Equatable, Sendable {
    /// The user turned it on.
    public var isOn = false
    /// macOS lets the app see other apps' keys (Accessibility).
    public var isPermitted = false
    /// A password field somewhere hides the keyboard from every event tap.
    public var isSecureInput = false
    /// The app is in front, and its window has the keyboard with nothing over it.
    public var isInFront = false
    public var isMenuOpen = false
    /// The selected tab's desktop takes input.
    public var takesInput = false

    public init() {}

    public enum Status: Equatable, Sendable { case off, needsPermission, secureInput, ready }

    /// What the menu item shows.
    public var status: Status {
        if !isOn { return .off }
        if !isPermitted { return .needsPermission }
        return isSecureInput ? .secureInput : .ready
    }

    /// Whether to watch the keyboard now.
    public var captures: Bool { status == .ready && isInFront && !isMenuOpen && takesInput }
}

/// Picks the system shortcuts out of all the keys an event tap sees.
public struct ShortcutFilter: Sendable {
    /// The app has to renew its claim on the shortcuts: if it hangs, they work on this Mac
    /// again, so there's a way out of it. In seconds, on any clock.
    private var deadline = -Double.infinity
    /// Keys whose press was taken, so their repeats and release are too.
    private var taken: Set<UInt16> = []

    public init() {}

    public mutating func capture(until deadline: Double) { self.deadline = deadline }

    /// Whether the event is the app's; otherwise it goes on as if nobody looked.
    public mutating func takes(code: UInt16, down: Bool, isRepeat: Bool, modifiers: Modifiers, at now: Double) -> Bool {
        if !down { return taken.remove(code) != nil }
        if isRepeat { return taken.contains(code) }
        guard now < deadline, SystemShortcut(code: code, modifiers: modifiers) != nil else {
            taken.remove(code)
            return false
        }
        taken.insert(code)
        return true
    }

    /// Events were missed, releases maybe among them.
    public mutating func reset() { taken = [] }
}

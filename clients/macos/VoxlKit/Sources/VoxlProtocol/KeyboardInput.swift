/// Turns this Mac's key events into what a machine is sent, and keeps track of what's held
/// there.
///
/// On Linux and Windows the left Command is Control, so ⌘Tab would arrive as Ctrl+Tab. For a
/// system shortcut another key takes Command's place until it's released, or until another
/// shortcut needs it: Alt after ⌘Tab, so the window switcher stays open, and nothing after
/// ⌘Space, which is a tap of Super.
public struct KeyboardInput: Sendable {
    private enum Code {
        static let tab: UInt16 = 48, leftCommand: UInt16 = 55, rightCommand: UInt16 = 54
        /// Escape and the arrows: they work the window switcher.
        static let switcher: Set<UInt16> = [53, 123, 124, 125, 126]
    }
    private static let alt: UInt32 = 0xffe9, control: UInt32 = 0xffe3, superKey: UInt32 = 0xffeb

    private var held = HeldInput()
    /// Command is down here, but ⌘Space let go of it on the machine.
    private var spentCommand: UInt16?

    public init() {}

    /// What a key is held down as on the machine; nil if it isn't.
    public func keysym(of code: UInt16) -> UInt32? { held.keysym(of: code) }

    // MARK: Events

    /// Gets the machine's modifiers right for a press of `code`. `keyDown` does this itself.
    public mutating func syncModifiers(_ modifiers: Modifiers, before code: UInt16, remoteOS: String?) -> [Command] {
        var out: [Command] = []
        if modifiers.contains(.command), !(isSwitching && Code.switcher.contains(code)) {
            out += restoreCommand(remoteOS: remoteOS)
        }
        return out + sync(modifiers, remoteOS: remoteOS)
    }

    /// `characters` is what the key types with only Shift and Caps Lock applied.
    public mutating func keyDown(
        _ code: UInt16, characters: String, modifiers: Modifiers, isRepeat: Bool = false, remoteOS: String?
    ) -> [Command] {
        let out = syncModifiers(modifiers, before: code, remoteOS: remoteOS)
        if isRepeat, let keysym = held.keysym(of: code) { return out + [.key(keysym, down: true)] }
        let shortcut = !modifiers.isDisjoint(with: [.command, .control])
        guard let keysym = Keysym.key(code: code, characters: characters, shortcut: shortcut) else { return out }
        // Down already if its key up got lost: then this repeats it.
        return out + [held.press(code, as: keysym) ?? .key(keysym, down: true)]
    }

    public mutating func keyUp(_ code: UInt16) -> [Command] { [held.release(code)].compactMap(\.self) }

    /// A modifier key went down or up.
    public mutating func modifierChanged(_ code: UInt16, isDown: Bool, modifiers: Modifiers, remoteOS: String?) -> [Command] {
        guard let (modifier, right) = Keysym.modifier(code: code) else { return [] }
        // The other Command key went down or up: what stands in for them stays.
        if modifier == .command, modifiers.contains(.command), isSwitching || spentCommand != nil { return [] }
        var out: [Command?] = []
        if isDown {
            guard let press = held.press(code, as: Keysym.modifier(modifier, right: right, remoteOS: remoteOS)) else { return [] }
            out.append(press)
        } else {
            out.append(held.release(code))
        }
        return out.compactMap(\.self) + sync(modifiers, remoteOS: remoteOS)
    }

    /// A press of a system shortcut that was kept from this Mac. Its release is a `keyUp`.
    /// `commandIsDown` says whether Command is still down by now. It's only asked if nothing
    /// else tells: this event may come after Command's release, and then nothing else would
    /// let go of the key that stands in for it.
    public mutating func systemShortcut(
        code: UInt16, modifiers: Modifiers, isRepeat: Bool = false, remoteOS: String?,
        commandIsDown: @autoclosure () -> Bool
    ) -> [Command] {
        // A key still down after Command came up is no shortcut any more.
        guard let shortcut = SystemShortcut(code: code, modifiers: modifiers) else { return [] }
        if isRepeat {
            guard shortcut == .switchApps, isSwitching || remoteOS == "macos", let keysym = held.keysym(of: code) else { return [] }
            return [.key(keysym, down: true)]
        }
        let isLate = commandCode == nil && spentCommand == nil && !commandIsDown()
        var out: [Command]
        if remoteOS == "macos" {
            out = keyDown(code, characters: " ", modifiers: modifiers, remoteOS: remoteOS)
        } else {
            let right = !modifiers.isDisjoint(with: .rightCommand) && modifiers.isDisjoint(with: .leftCommand)
            let command = commandCode ?? spentCommand ?? (right ? Code.rightCommand : Code.leftCommand)
            switch shortcut {
            case .switchApps: out = switchApps(command, modifiers, remoteOS)
            case .launcher: out = tapSuper(command)
            }
        }
        if isLate { out += sync(modifiers.subtracting([.command, .shift]), remoteOS: remoteOS) }
        return out
    }

    public mutating func button(_ number: Int, down: Bool) -> Command? { held.button(number, down: down) }

    /// Lets go of everything. Nil if nothing is held.
    public mutating func releaseAll() -> Command? {
        spentCommand = nil
        return held.releaseAll()
    }

    // MARK: Command and its stand-ins

    /// The Command key that holds something on the machine.
    private var commandCode: UInt16? {
        [Code.leftCommand, Code.rightCommand].first { held.keysym(of: $0) != nil }
    }

    /// Alt is down on the machine in Command's place.
    private var isSwitching: Bool { commandCode.flatMap(held.keysym) == Self.alt }

    private mutating func switchApps(_ command: UInt16, _ modifiers: Modifiers, _ remoteOS: String?) -> [Command] {
        var out: [Command] = []
        if !isSwitching {
            // Super opens the launcher if it comes up with nothing pressed since, so Alt goes
            // down before it does.
            let superDown = held.keysym(of: Code.rightCommand) != nil
            if superDown { out.append(.key(Self.alt, down: true)) }
            out += releaseCommand()
            let press = held.press(command, as: Self.alt)
            if !superDown, let press { out.append(press) }
            spentCommand = nil
        }
        out += sync(modifiers, remoteOS: remoteOS)
        out.append(held.press(Code.tab, as: 0xff09) ?? .key(0xff09, down: true))
        return out
    }

    private mutating func tapSuper(_ command: UInt16) -> [Command] {
        var out: [Command] = []
        // As above: a tap of Control keeps the right Command's Super from counting as a tap
        // too, which would close the launcher again.
        let superDown = !isSwitching && held.keysym(of: Code.rightCommand) != nil
        if superDown { out.append(.key(Self.control, down: true)) }
        out += releaseCommand()
        // Which lets go of the left Command's Control too, if both were down.
        if superDown, out.last != .key(Self.control, down: false) { out.append(.key(Self.control, down: false)) }
        spentCommand = command
        return out + [.key(Self.superKey, down: true), .key(Self.superKey, down: false)]
    }

    /// Puts Command itself back for the next shortcut, such as ⌘C straight after ⌘Tab.
    private mutating func restoreCommand(remoteOS: String?) -> [Command] {
        guard let command = isSwitching ? commandCode : spentCommand else { return [] }
        spentCommand = nil
        let press = Keysym.modifier(.command, right: command == Code.rightCommand, remoteOS: remoteOS)
        return releaseCommand() + [held.press(command, as: press)].compactMap(\.self)
    }

    private mutating func releaseCommand() -> [Command] {
        [held.release(Code.rightCommand), held.release(Code.leftCommand)].compactMap(\.self)
    }

    /// Matches the machine's modifiers to what's really held: one that went down before
    /// this app had the keyboard (Command held on from ⌘1) or came up after it lost it.
    private mutating func sync(_ modifiers: Modifiers, remoteOS: String?) -> [Command] {
        let all: [(Keysym.Modifier, Modifiers, left: UInt16, right: UInt16)] = [
            (.shift, .shift, 56, 60), (.control, .control, 59, 62), (.option, .option, 58, 61),
            (.command, .command, Code.leftCommand, Code.rightCommand),
        ]
        var out: [Command?] = []
        for (modifier, flag, left, right) in all {
            if !modifiers.contains(flag) {
                out += [held.release(left), held.release(right)]
                if modifier == .command { spentCommand = nil }
            } else if held.keysym(of: left) == nil, held.keysym(of: right) == nil, modifier != .command || spentCommand == nil {
                out.append(held.press(left, as: Keysym.modifier(modifier, right: false, remoteOS: remoteOS)))
            }
        }
        return out.compactMap(\.self)
    }
}

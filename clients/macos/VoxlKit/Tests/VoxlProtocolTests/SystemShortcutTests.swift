import Testing
@testable import VoxlProtocol

private let tab: UInt16 = 48, space: UInt16 = 49, leftCommand: UInt16 = 55, rightCommand: UInt16 = 54

/// When the shortcuts are kept from this Mac.
@Suite struct ShortcutCaptureTests {
    private var ready: ShortcutRouting {
        var r = ShortcutRouting()
        (r.isOn, r.isPermitted, r.isInFront, r.takesInput) = (true, true, true, true)
        return r
    }

    @Test func everythingHasToBeInPlace() {
        #expect(ready.captures && ready.status == .ready)
        let missing: [(ShortcutRouting.Status, (inout ShortcutRouting) -> Void)] = [
            (.off, { $0.isOn = false }), (.needsPermission, { $0.isPermitted = false }),
            (.secureInput, { $0.isSecureInput = true }), (.ready, { $0.isInFront = false }),
            (.ready, { $0.isMenuOpen = true }), (.ready, { $0.takesInput = false }),
        ]
        for (status, change) in missing {
            var r = ready
            change(&r)
            #expect(!r.captures && r.status == status)
        }
    }

    /// A tap's filter, for `#expect`, which can't call mutating methods.
    private final class Tap {
        var filter = ShortcutFilter()
        func down(_ code: UInt16, _ modifiers: Modifiers, isRepeat: Bool = false, at now: Double) -> Bool {
            filter.takes(code: code, down: true, isRepeat: isRepeat, modifiers: modifiers, at: now)
        }
        func up(_ code: UInt16, _ modifiers: Modifiers, at now: Double) -> Bool {
            filter.takes(code: code, down: false, isRepeat: false, modifiers: modifiers, at: now)
        }
    }

    @Test func onlyTheseShortcutsAreTaken() {
        func takes(_ code: UInt16, _ modifiers: Modifiers) -> Bool {
            let tap = Tap()
            tap.filter.capture(until: 10)
            return tap.down(code, modifiers, at: 0)
        }
        #expect(takes(tab, .command) && takes(tab, [.command, .shift]) && takes(space, .command))
        // Caps Lock and which side Command is on don't matter.
        #expect(takes(tab, [.command, .rightCommand, Modifiers(rawValue: 1 << 16)]))
        #expect(!takes(tab, []) && !takes(space, []) && !takes(tab, .control) && !takes(tab, .option))
        #expect(!takes(space, [.command, .shift]) && !takes(space, [.command, .option]) && !takes(space, [.command, .control]))
        #expect(!takes(tab, [.command, .option]) && !takes(tab, [.command, .control]))
        // C, `, and the up arrow of Mission Control.
        for code: UInt16 in [8, 50, 126] { #expect(!takes(code, .command)) }
    }

    @Test func aKeysRepeatsAndReleaseGoWhereItsPressWent() {
        let keys = Tap()
        // Pressed on this Mac, and still down when the machine gets the keyboard.
        #expect(!keys.down(tab, .command, at: 0))
        keys.filter.capture(until: 10)
        #expect(!keys.down(tab, .command, isRepeat: true, at: 1))
        #expect(!keys.up(tab, .command, at: 1))
        // Pressed for the machine. Command comes up first, and capture ends.
        #expect(keys.down(tab, .command, at: 2))
        keys.filter.capture(until: 0)
        #expect(keys.down(tab, [], isRepeat: true, at: 3))
        #expect(keys.up(tab, [], at: 3))
        #expect(!keys.up(tab, [], at: 3))
    }

    @Test func anAppThatHangsLosesTheShortcuts() {
        let keys = Tap()
        keys.filter.capture(until: 10)
        #expect(keys.down(space, .command, at: 9))
        #expect(!keys.down(space, .command, at: 11))
    }
}

/// What a machine is sent.
@Suite struct SystemShortcutKeysTests {
    /// A Mac keyboard: takes key presses, and keeps what's sent in readable form.
    private struct Keyboard {
        let os: String?
        var input = KeyboardInput()
        var modifiers: Modifiers = []
        var sent: [String] = []

        init(_ os: String?) { self.os = os }

        private mutating func add(_ commands: [Command]) {
            let names: [UInt32: String] = [
                0xffe1: "Shift", 0xffe3: "Ctrl", 0xffe9: "Alt", 0xffeb: "SuperL", 0xffec: "SuperR", 0xff09: "Tab",
                0x20: "Space", 0x63: "c", 0xff1b: "Esc",
            ]
            for command in commands {
                switch command {
                case .key(let keysym, let down): sent.append((down ? "+" : "-") + (names[keysym] ?? "\(keysym)"))
                default: sent.append(command.text)
                }
            }
        }

        mutating func modifier(_ code: UInt16, _ flags: Modifiers, down: Bool) {
            if down { modifiers.formUnion(flags) } else { modifiers.subtract(flags) }
            add(input.modifierChanged(code, isDown: down, modifiers: modifiers, remoteOS: os))
        }
        mutating func command(down: Bool) { modifier(leftCommand, [.command, .leftCommand], down: down) }
        mutating func right(down: Bool) { modifier(rightCommand, [.command, .rightCommand], down: down) }
        mutating func shift(down: Bool) { modifier(56, .shift, down: down) }

        mutating func press(_ code: UInt16, isRepeat: Bool = false, commandIsDown: Bool = true) {
            if SystemShortcut(code: code, modifiers: modifiers) != nil || isRepeat {
                add(input.systemShortcut(
                    code: code, modifiers: modifiers, isRepeat: isRepeat, remoteOS: os, commandIsDown: commandIsDown))
            } else {
                add(input.keyDown(code, characters: code == 8 ? "c" : "", modifiers: modifiers, remoteOS: os))
            }
        }
        mutating func release(_ code: UInt16) { add(input.keyUp(code)) }
        mutating func tap(_ code: UInt16) { press(code); release(code) }
        mutating func releaseAll() { add([input.releaseAll()].compactMap(\.self)) }

        /// What's still down on the machine, by what it was sent.
        var stuck: Set<String> {
            sent.reduce(into: []) { down, s in
                if s == "r" { down = [] } else if s.first == "+" { down.insert(String(s.dropFirst())) } else { down.remove(String(s.dropFirst())) }
            }
        }
    }

    private func sent(to os: String?, _ keys: (inout Keyboard) -> Void) -> String {
        var keyboard = Keyboard(os)
        keys(&keyboard)
        #expect(keyboard.stuck.isEmpty)
        return keyboard.sent.joined(separator: " ")
    }

    @Test func aMacGetsThemAsTheyAre() {
        #expect(sent(to: "macos") { $0.command(down: true); $0.tap(tab); $0.tap(tab); $0.command(down: false) }
            == "+SuperL +Tab -Tab +Tab -Tab -SuperL")
        #expect(sent(to: "macos") { $0.command(down: true); $0.shift(down: true); $0.tap(tab); $0.shift(down: false); $0.command(down: false) }
            == "+SuperL +Shift +Tab -Tab -Shift -SuperL")
        #expect(sent(to: "macos") { $0.right(down: true); $0.tap(space); $0.right(down: false) } == "+SuperR +Space -Space -SuperR")
        // Holding Tab goes on through the apps. Holding Space must not close Spotlight again.
        #expect(sent(to: "macos") { $0.command(down: true); $0.press(tab); $0.press(tab, isRepeat: true); $0.release(tab); $0.command(down: false) }
            == "+SuperL +Tab +Tab -Tab -SuperL")
        #expect(sent(to: "macos") { $0.command(down: true); $0.press(space); $0.press(space, isRepeat: true); $0.release(space); $0.command(down: false) }
            == "+SuperL +Space -Space -SuperL")
    }

    @Test(arguments: ["linux", "windows", nil])
    func commandTabIsAltTab(os: String?) {
        // Control is let go of first, and Alt stays down until Command comes up.
        #expect(sent(to: os) { $0.command(down: true); $0.tap(tab); $0.tap(tab); $0.command(down: false) }
            == "+Ctrl -Ctrl +Alt +Tab -Tab +Tab -Tab -Alt")
        #expect(sent(to: os) { $0.command(down: true); $0.press(tab); $0.press(tab, isRepeat: true); $0.release(tab); $0.command(down: false) }
            == "+Ctrl -Ctrl +Alt +Tab +Tab -Tab -Alt")
        // Command up first, with Tab held on.
        #expect(sent(to: os) { $0.command(down: true); $0.press(tab); $0.command(down: false); $0.press(tab, isRepeat: true); $0.release(tab) }
            == "+Ctrl -Ctrl +Alt +Tab -Alt -Tab")
        // Shift comes and goes while the switcher is open.
        #expect(sent(to: os) {
            $0.command(down: true); $0.tap(tab); $0.shift(down: true); $0.tap(tab); $0.shift(down: false); $0.command(down: false)
        } == "+Ctrl -Ctrl +Alt +Tab -Tab +Shift +Tab -Tab -Shift -Alt")
        #expect(sent(to: os) { $0.shift(down: true); $0.command(down: true); $0.tap(tab); $0.command(down: false); $0.shift(down: false) }
            == "+Shift +Ctrl -Ctrl +Alt +Tab -Tab -Alt -Shift")
        // Escape closes the switcher, so Alt has to stay.
        #expect(sent(to: os) { $0.command(down: true); $0.tap(tab); $0.tap(53); $0.command(down: false) }
            == "+Ctrl -Ctrl +Alt +Tab -Tab +Esc -Esc -Alt")
    }

    @Test(arguments: ["linux", "windows"])
    func commandSpaceIsATapOfSuper(os: String) {
        #expect(sent(to: os) { $0.command(down: true); $0.press(space); $0.press(space, isRepeat: true); $0.release(space); $0.command(down: false) }
            == "+Ctrl -Ctrl +SuperL -SuperL")
        #expect(sent(to: os) { $0.command(down: true); $0.press(space); $0.command(down: false); $0.release(space) }
            == "+Ctrl -Ctrl +SuperL -SuperL")
    }

    @Test(arguments: ["linux", "windows"])
    func theRightCommandDoesTheSame(os: String) {
        // Its own Super never counts as a tap: another key goes down before it comes up.
        #expect(sent(to: os) { $0.right(down: true); $0.tap(tab); $0.tap(tab); $0.right(down: false) }
            == "+SuperR +Alt -SuperR +Tab -Tab +Tab -Tab -Alt")
        #expect(sent(to: os) { $0.right(down: true); $0.tap(space); $0.right(down: false) }
            == "+SuperR +Ctrl -SuperR -Ctrl +SuperL -SuperL")
        // It's Super again for the next shortcut.
        #expect(sent(to: os) { $0.right(down: true); $0.tap(tab); $0.tap(8); $0.right(down: false) }
            == "+SuperR +Alt -SuperR +Tab -Tab -Alt +SuperR +c -c -SuperR")
    }

    @Test(arguments: ["linux", "windows"])
    func otherShortcutsWorkStraightAfter(os: String) {
        #expect(sent(to: os) { $0.command(down: true); $0.tap(tab); $0.tap(8); $0.command(down: false) }
            == "+Ctrl -Ctrl +Alt +Tab -Tab -Alt +Ctrl +c -c -Ctrl")
        #expect(sent(to: os) { $0.command(down: true); $0.tap(space); $0.tap(8); $0.command(down: false) }
            == "+Ctrl -Ctrl +SuperL -SuperL +Ctrl +c -c -Ctrl")
        #expect(sent(to: os) { $0.command(down: true); $0.tap(tab); $0.tap(space); $0.tap(tab); $0.command(down: false) }
            == "+Ctrl -Ctrl +Alt +Tab -Tab -Alt +SuperL -SuperL +Alt +Tab -Tab -Alt")
        #expect(sent(to: os) { $0.command(down: true); $0.tap(tab); $0.command(down: false); $0.command(down: true); $0.tap(8); $0.command(down: false) }
            == "+Ctrl -Ctrl +Alt +Tab -Tab -Alt +Ctrl +c -c -Ctrl")
    }

    /// The app pastes by itself, so it needs Control down, or to know the right ⌘ is Super.
    @Test(arguments: [tab, space])
    func pasteStraightAfterHasItsModifier(code: UInt16) {
        for (command, modifier, keysym) in [
            (leftCommand, Modifiers.leftCommand, UInt32(0xffe3)), (rightCommand, .rightCommand, 0xffec),
        ] {
            var keyboard = Keyboard("linux")
            keyboard.modifier(command, [.command, modifier], down: true)
            keyboard.tap(code)
            #expect(keyboard.input.keysym(of: command) != keysym)
            _ = keyboard.input.syncModifiers(keyboard.modifiers, before: 9, remoteOS: "linux")
            #expect(keyboard.input.keysym(of: command) == keysym)
        }
    }

    @Test(arguments: ["linux", "windows"])
    func theOtherCommandKeyDoesNotEndIt(os: String) {
        #expect(sent(to: os) {
            $0.command(down: true); $0.tap(tab); $0.right(down: true)
            // One of the two comes up; Command is still held.
            $0.modifiers = [.command, .rightCommand]
            $0.modifier(leftCommand, .leftCommand, down: false)
            $0.tap(tab); $0.right(down: false)
        } == "+Ctrl -Ctrl +Alt +Tab -Tab +Tab -Tab -Alt")
        #expect(sent(to: os) { $0.command(down: true); $0.right(down: true); $0.tap(space); $0.right(down: false) }
            == "+Ctrl +SuperR +Ctrl -SuperR -Ctrl +SuperL -SuperL")
    }

    /// Switching tabs, losing focus, disconnecting, turning this off, losing the permission
    /// and a tap that's interrupted all come down to this.
    @Test(arguments: ["linux", "windows", "macos"])
    func lettingGoMidShortcutLeavesNothingHeld(os: String) {
        let ends = [
            sent(to: os) { $0.command(down: true); $0.press(tab); $0.releaseAll(); $0.release(tab); $0.command(down: false) },
            sent(to: os) { $0.command(down: true); $0.tap(tab); $0.releaseAll(); $0.command(down: false) },
        ]
        // And nothing is sent for the keys that come up later: they aren't this app's any more.
        for keys in ends { #expect(keys.hasSuffix(" r")) }
        // Command is still down when the machine gets the keyboard back.
        #expect(sent(to: "linux") { $0.command(down: true); $0.tap(space); $0.releaseAll(); $0.tap(8); $0.command(down: false) }
            == "+Ctrl -Ctrl +SuperL -SuperL +Ctrl +c -c -Ctrl")
    }

    @Test func aShortcutThatComesAfterCommandIsUpLeavesNothingHeld() {
        for os in ["linux", "macos"] {
            for code in [tab, space] {
                _ = sent(to: os) {
                    $0.modifiers = [.command, .shift]
                    if code == space { $0.modifiers = .command }
                    $0.press(code, commandIsDown: false)
                    $0.release(code)
                }
            }
        }
        // Command went down before this app had the keyboard: its release is still to come.
        #expect(sent(to: "linux") { $0.modifiers = [.command, .leftCommand]; $0.tap(tab); $0.command(down: false) }
            == "+Alt +Tab -Tab -Alt")
    }
}

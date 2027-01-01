import AppKit
import Testing
import VoxlProtocol
@testable import Voxl

/// Remote → Mac clipboard delivery on `StreamView`, using a private pasteboard so tests never
/// touch the real Mac clipboard.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) final class ClipboardTests {
    private static let hello: Hello = {
        guard case .hello(let h)? = ServerMessage.parse(text: #"{"t":"hello","w":1280,"h":800,"os":"linux"}"#) else {
            fatalError("bad test hello")
        }
        return h
    }()

    /// Real 1×1 transparent PNG (67 bytes).
    private static let png = Data([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
        0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
        0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
        0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
        0x42, 0x60, 0x82,
    ])

    private let pasteboard = NSPasteboard.withUniqueName()
    private let window: NSWindow
    private let view = StreamView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
    private var now = ContinuousClock.now
    private var keyState: (isKey: Bool, otherIsKey: Bool) = (true, false)
    private var sent: [Command] = []
    private var sentImages: [Data] = []

    init() {
        _ = NSApplication.shared
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeFirstResponder(view)
        view.pasteboard = pasteboard
        view.clipboardClock = { [weak self] in self?.now ?? .now }
        view.clipboardWindowState = { [weak self] in self?.keyState ?? (false, true) }
        view.send = { [weak self] in self?.sent.append($0) }
        view.sendClipboardImage = { [weak self] in self?.sentImages.append($0) }
        view.show(Self.hello)
        view.acceptsInput = true
    }

    private func finish() {
        view.clipboardWindowState = nil
        view.clipboardClock = { .now }
        view.send = nil
        view.sendClipboardImage = nil
        window.contentView = nil
        window.orderOut(nil)
        pasteboard.releaseGlobally()
    }

    @Test func writesRemoteTextAndPNGWhenFocused() {
        defer { finish() }
        #expect(view.receiveClipboard(.text("hello from linux\n🚀")))
        #expect(pasteboard.string(forType: .string) == "hello from linux\n🚀")

        // Non-zero-start Data slice (as ServerMessage.parse produces with dropFirst).
        let sliced = (Data([0x04]) + Self.png).dropFirst()
        #expect(view.receiveClipboard(.png(sliced)))
        #expect(pasteboard.data(forType: .png) == Self.png)
    }

    @Test func ignoresHiddenTabsOverviewAndUnfocusedWindows() {
        defer { finish() }
        pasteboard.clearContents()
        pasteboard.setString("mac secret", forType: .string)

        // Hidden tab / overview: acceptsInput becomes false while window stays key.
        view.acceptsInput = false
        #expect(!view.receiveClipboard(.text("from hidden tab")))
        #expect(pasteboard.string(forType: .string) == "mac secret")

        // Expanded second window is key while this one is visible behind it.
        view.acceptsInput = true
        keyState = (false, true)
        view.updateClipboardFocus()
        #expect(!view.receiveClipboard(.text("from background window")))
        #expect(pasteboard.string(forType: .string) == "mac secret")
    }

    @Test func deliversInFlightCopyAfterSwitchingAppsUnlessLocalClipboardChanged() {
        defer { finish() }
        pasteboard.clearContents()
        pasteboard.setString("before", forType: .string)

        // User presses ⌘C remotely and switches to another Mac app (no voxl window is key).
        keyState = (false, false)
        view.updateClipboardFocus()
        now = now.advanced(by: .milliseconds(250))
        #expect(view.receiveClipboard(.text("remote copy")))
        #expect(pasteboard.string(forType: .string) == "remote copy")

        // Second remote update while still away must not overwrite it.
        now = now.advanced(by: .milliseconds(100))
        #expect(!view.receiveClipboard(.text("unexpected later update")))
        #expect(pasteboard.string(forType: .string) == "remote copy")

        // Re-focus, then leave and copy locally on the Mac before remote arrives.
        keyState = (true, false)
        view.updateClipboardFocus()
        keyState = (false, false)
        view.updateClipboardFocus()
        pasteboard.clearContents()
        pasteboard.setString("copied in Safari", forType: .string)
        now = now.advanced(by: .milliseconds(150))
        #expect(!view.receiveClipboard(.text("late remote copy")))
        #expect(pasteboard.string(forType: .string) == "copied in Safari")
    }

    @Test func pasteEchoPreservesRichMacPasteboardAndChangeCount() {
        defer { finish() }
        // Put rich HTML + plain text on the Mac pasteboard.
        let rtf = Data("{\\rtf1 rich}".utf8)
        pasteboard.clearContents()
        pasteboard.setString("rich text", forType: .string)
        pasteboard.setData(rtf, forType: .rtf)
        let before = pasteboard.changeCount

        view.paste(nil)
        #expect(sent.first == .clipboard("rich text"))

        // Remote echoes the pasted plain text back: must be skipped so RTF isn't stripped.
        #expect(!view.receiveClipboard(.text("rich text")))
        #expect(pasteboard.changeCount == before)
        #expect(pasteboard.data(forType: .rtf) == rtf)

        // After the user copies something else locally, copying "rich text" remotely DOES land.
        pasteboard.clearContents()
        pasteboard.setString("something else", forType: .string)
        #expect(view.receiveClipboard(.text("rich text")))
        #expect(pasteboard.string(forType: .string) == "rich text")
    }

    @Test func invalidPayloadsNeverClearExistingClipboard() {
        defer { finish() }
        pasteboard.clearContents()
        pasteboard.setString("keep me", forType: .string)
        let before = pasteboard.changeCount

        #expect(!view.receiveClipboard(.text("")))
        #expect(!view.receiveClipboard(.png(Data())))
        #expect(!view.receiveClipboard(.png(Data(repeating: 0xAB, count: 80))))
        #expect(pasteboard.string(forType: .string) == "keep me")
        #expect(pasteboard.changeCount == before)
    }

    @Test func detachedViewNeverWritesToPasteboard() {
        defer { finish() }
        pasteboard.clearContents()
        pasteboard.setString("untouched", forType: .string)

        let detached = StreamView(frame: .zero)
        detached.pasteboard = pasteboard
        detached.acceptsInput = true
        #expect(!detached.receiveClipboard(.text("from detached view")))
        #expect(pasteboard.string(forType: .string) == "untouched")
    }
}

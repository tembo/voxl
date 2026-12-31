import Foundation
import Testing
@testable import VoxlProtocol

@Suite struct ClipboardSyncTests {
    /// A real 1×1 transparent PNG (67 bytes).
    private static let onePixelPNG = Data([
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

    /// A second distinct 1×1 PNG (white pixel).
    private static let otherPNG = Data([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
        0x54, 0x08, 0xD7, 0x63, 0xF8, 0xFF, 0xFF, 0x3F,
        0x00, 0x05, 0xFE, 0x02, 0xFE, 0xDC, 0xCC, 0x59,
        0xE7, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
        0x44, 0xAE, 0x42, 0x60, 0x82,
    ])

    private func apply(
        _ gate: inout RemoteClipboardGate, _ item: ClipboardItem,
        focused: Bool, otherKey: Bool = false, changeCount: Int, now: ContinuousClock.Instant
    ) -> Bool {
        gate.shouldApply(item, isFocused: focused, otherWindowIsKey: otherKey, pasteboardChangeCount: changeCount, now: now)
    }

    @Test func validatesTextAndPNGPayloads() {
        #expect(ClipboardItem.text("hello, 世界\n📝").isValid)
        #expect(!ClipboardItem.text("").isValid)

        #expect(ClipboardItem.png(Self.onePixelPNG).isValid)
        // Non-zero-start Data slice (as ServerMessage.parse produces with dropFirst).
        let sliced = (Data([0x04]) + Self.onePixelPNG).dropFirst()
        #expect(sliced.startIndex == 1)
        #expect(ClipboardItem.png(sliced).isValid)

        #expect(!ClipboardItem.png(Data()).isValid)
        #expect(!ClipboardItem.png(Self.onePixelPNG.prefix(16)).isValid, "truncated PNG")
        #expect(!ClipboardItem.png(Data(repeating: 0xFF, count: 64)).isValid, "non-PNG bytes")
        #expect(!ClipboardItem.png(Self.onePixelPNG + Data(repeating: 0, count: ClipboardItem.maxBytes)).isValid)
        #expect(!ClipboardItem.text(String(repeating: "a", count: ClipboardItem.maxBytes + 1)).isValid)
    }

    @Test func onlyAFocusedMachineMayWrite() {
        var gate = RemoteClipboardGate()
        let t0 = ContinuousClock.now

        #expect(!apply(&gate, .text("bg"), focused: false, changeCount: 1, now: t0))
        #expect(apply(&gate, .text("active"), focused: true, changeCount: 1, now: t0))
        gate.noteWritten(.text("active"), pasteboardChangeCount: 2)

        // Switching to another tab or the overview stays inside voxl: no grace window.
        gate.setFocused(false, allowGrace: false, pasteboardChangeCount: 2, now: t0)
        #expect(!apply(&gate, .text("hidden"), focused: false, changeCount: 2, now: t0))
    }

    @Test func switchingToAnotherAppKeepsAShortOneShotGraceWindow() {
        var gate = RemoteClipboardGate(grace: .seconds(1))
        let t0 = ContinuousClock.now

        gate.setFocused(true, allowGrace: false, pasteboardChangeCount: 10, now: t0)
        // User hits ⌘C and immediately ⌘Tabs to another Mac app.
        gate.setFocused(false, allowGrace: true, pasteboardChangeCount: 10, now: t0)
        // A second unfocused notification (e.g. full-screen Space occlusion) must not extend grace.
        gate.setFocused(false, allowGrace: true, pasteboardChangeCount: 10, now: t0.advanced(by: .milliseconds(600)))

        #expect(apply(&gate, .text("copied right before cmd-tab"), focused: false, changeCount: 10, now: t0.advanced(by: .milliseconds(250))))
        gate.noteWritten(.text("copied right before cmd-tab"), pasteboardChangeCount: 11)

        // Once delivered, the grace window closes so later remote updates can't hijack the Mac clipboard.
        #expect(!apply(&gate, .text("later remote change"), focused: false, changeCount: 11, now: t0.advanced(by: .milliseconds(300))))
    }

    @Test func graceWindowExpiresAndRespectsLocalCopiesAndOtherVoxlWindows() {
        let t0 = ContinuousClock.now

        // 1. Expiry: past the grace deadline.
        var expired = RemoteClipboardGate(grace: .milliseconds(500))
        expired.setFocused(true, allowGrace: false, pasteboardChangeCount: 1, now: t0)
        expired.setFocused(false, allowGrace: true, pasteboardChangeCount: 1, now: t0)
        #expect(!apply(&expired, .text("too late"), focused: false, changeCount: 1, now: t0.advanced(by: .milliseconds(501))))

        // 2. Local copy: Mac user copied something else after leaving voxl.
        var localCopy = RemoteClipboardGate(grace: .seconds(1))
        localCopy.setFocused(true, allowGrace: false, pasteboardChangeCount: 1, now: t0)
        localCopy.setFocused(false, allowGrace: true, pasteboardChangeCount: 1, now: t0)
        #expect(!apply(&localCopy, .text("stale remote"), focused: false, changeCount: 2, now: t0.advanced(by: .milliseconds(100))))

        // 3. Multi-window: another voxl window became key (e.g. expanded machine or sheet).
        var multiWindow = RemoteClipboardGate(grace: .seconds(1))
        multiWindow.setFocused(true, allowGrace: false, pasteboardChangeCount: 1, now: t0)
        multiWindow.setFocused(false, allowGrace: true, pasteboardChangeCount: 1, now: t0)
        #expect(!apply(&multiWindow, .text("from unfocused window"), focused: false, otherKey: true, changeCount: 1, now: t0.advanced(by: .milliseconds(50))))
        // Even if the other window later resigns, the cancelled grace must stay dead.
        #expect(!apply(&multiWindow, .text("from unfocused window"), focused: false, otherKey: false, changeCount: 1, now: t0.advanced(by: .milliseconds(60))))
    }

    @Test func suppressesEchoesAndDuplicatesWithoutBlockingRecopiesAfterLocalChange() {
        var gate = RemoteClipboardGate()
        let t0 = ContinuousClock.now

        // Echo of an explicit ⌘V paste is ignored while the pasteboard is unchanged.
        gate.noteSent(.text("rich text"), pasteboardChangeCount: 5)
        #expect(!apply(&gate, .text("rich text"), focused: true, changeCount: 5, now: t0))

        // Different remote text still applies.
        #expect(apply(&gate, .text("from remote"), focused: true, changeCount: 5, now: t0))
        gate.noteWritten(.text("from remote"), pasteboardChangeCount: 6)

        // Exact repeat while Mac pasteboard still holds it is skipped.
        #expect(!apply(&gate, .text("from remote"), focused: true, changeCount: 6, now: t0))

        // After user copies something else locally (changeCount advances), copying the same
        // remote text again MUST update the Mac pasteboard.
        #expect(apply(&gate, .text("from remote"), focused: true, changeCount: 7, now: t0))
        gate.noteWritten(.text("from remote"), pasteboardChangeCount: 8)

        // Same invariant holds for PNG images and non-zero-start Data slices.
        let slice = (Data([0x04]) + Self.onePixelPNG).dropFirst()
        gate.noteSent(.png(Self.onePixelPNG), pasteboardChangeCount: 8)
        #expect(!apply(&gate, .png(slice), focused: true, changeCount: 8, now: t0))
        #expect(apply(&gate, .png(Self.otherPNG), focused: true, changeCount: 8, now: t0))
    }

    @Test func resetClearsGraceAndDedupState() {
        var gate = RemoteClipboardGate()
        let t0 = ContinuousClock.now

        gate.setFocused(true, allowGrace: false, pasteboardChangeCount: 3, now: t0)
        gate.noteSent(.text("hello"), pasteboardChangeCount: 3)
        gate.setFocused(false, allowGrace: true, pasteboardChangeCount: 3, now: t0)

        gate.reset()

        #expect(!apply(&gate, .text("hello"), focused: false, changeCount: 3, now: t0))
        #expect(apply(&gate, .text("hello"), focused: true, changeCount: 3, now: t0))
    }
}

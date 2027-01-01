import Foundation

/// Text or a PNG image moving between the remote desktop and the Mac clipboard.
public enum ClipboardItem: Equatable, Sendable {
    case text(String)
    case png(Data)

    /// Upper bound on clipboard payloads accepted from a server, matching `src/desktop.rs`
    /// `MAX_IMAGE` (15 MiB) with a small margin.
    public static let maxBytes = 16 << 20

    /// Every valid PNG starts with the 8-byte signature followed by a 13-byte IHDR chunk.
    private static let pngHeader: [UInt8] = [
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    ]
    /// Minimum size of any structurally valid PNG: 8-byte signature + 25-byte IHDR + 12-byte IEND.
    private static let minPNGBytes = 45

    /// Rejects empty, oversized or malformed payloads so a broken message never wipes the Mac
    /// pasteboard.
    public var isValid: Bool {
        switch self {
        case .text(let s):
            !s.isEmpty && s.utf8.count <= Self.maxBytes
        case .png(let data):
            data.count >= Self.minPNGBytes
                && data.count <= Self.maxBytes
                && data.starts(with: Self.pngHeader)
        }
    }
}

/// Decides whether a clipboard update from one remote machine may be written to the Mac's
/// pasteboard.
///
/// Only the machine the user is actively using may write to the pasteboard. When the user
/// switches to another Mac app right after copying remotely, a short grace window covers the
/// server's clipboard polling delay, as long as the Mac's pasteboard has not changed in the
/// meantime. Updates that echo what was just pasted to the remote, or repeat what is still on
/// the Mac's pasteboard, are skipped so rich local formats and clipboard history stay intact.
public struct RemoteClipboardGate: Sendable {
    /// Covers server clipboard poll intervals (up to 250 ms) plus network RTT when the user
    /// presses Copy and switches apps right away.
    public static let defaultGrace: Duration = .seconds(1)

    /// Compact fingerprint so multi-megabyte PNGs are never retained just for deduplication.
    private struct Fingerprint: Equatable, Sendable {
        enum Kind: UInt8, Equatable, Sendable { case text, png }
        let kind: Kind
        let count: Int
        let hash1: UInt64
        let hash2: UInt64

        init(_ item: ClipboardItem) {
            switch item {
            case .text(let s):
                kind = .text
                var copy = s
                (count, hash1, hash2) = copy.withUTF8 { Self.hash(UnsafeRawBufferPointer($0)) }
            case .png(let data):
                kind = .png
                (count, hash1, hash2) = data.withUnsafeBytes { Self.hash($0) }
            }
        }

        /// Two independent 64-bit hashes over raw bytes, reading 8 bytes per step so multi-MB
        /// screenshots hash in sub-millisecond time with zero allocations.
        private static func hash(_ raw: UnsafeRawBufferPointer) -> (Int, UInt64, UInt64) {
            var h1: UInt64 = 0xcbf2_9ce4_8422_2325
            var h2: UInt64 = 0x9e37_79b9_7f4a_7c15
            let count = raw.count
            var i = 0
            while i + 8 <= count {
                let word = raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                h1 = (h1 ^ word) &* 0x0000_0100_0000_01b3
                h2 = (h2 ^ word) &* 0xbf58_476d_1ce4_e5b9
                h2 ^= h2 >> 31
                i += 8
            }
            while i < count {
                let byte = UInt64(raw[i])
                h1 = (h1 ^ byte) &* 0x0000_0100_0000_01b3
                h2 = (h2 ^ byte) &* 0x94d0_49bb_1331_11eb
                i += 1
            }
            h2 ^= h2 >> 27
            return (count, h1, h2)
        }
    }

    private struct Grace: Sendable {
        let until: ContinuousClock.Instant
        let changeCount: Int
    }

    private struct Synced: Sendable {
        let fingerprint: Fingerprint
        let changeCount: Int
    }

    private let graceDuration: Duration
    private var isFocused = false
    private var grace: Grace?
    private var lastSynced: Synced?

    public init(grace: Duration = defaultGrace) {
        self.graceDuration = grace
    }

    /// Updates whether this machine currently has focus.
    ///
    /// Pass `allowGrace: true` only when focus left voxl for another app (not when switching
    /// tabs, opening the overview or focusing another voxl window), so an in-flight remote copy
    /// followed by ⌘Tab still arrives.
    public mutating func setFocused(
        _ focused: Bool, allowGrace: Bool, pasteboardChangeCount: Int, now: ContinuousClock.Instant
    ) {
        if focused {
            isFocused = true
            grace = nil
        } else {
            if isFocused && allowGrace {
                grace = Grace(until: now.advanced(by: graceDuration), changeCount: pasteboardChangeCount)
            } else if !allowGrace {
                grace = nil
            }
            isFocused = false
        }
    }

    /// Records what was just sent to the remote on an explicit paste so an echo back doesn't
    /// rewrite the Mac pasteboard and discard richer local representations.
    public mutating func noteSent(_ item: ClipboardItem, pasteboardChangeCount: Int) {
        guard item.isValid else { return }
        lastSynced = Synced(fingerprint: Fingerprint(item), changeCount: pasteboardChangeCount)
    }

    /// Records what was just written to the Mac pasteboard from the remote.
    public mutating func noteWritten(_ item: ClipboardItem, pasteboardChangeCount: Int) {
        lastSynced = Synced(fingerprint: Fingerprint(item), changeCount: pasteboardChangeCount)
        if !isFocused { grace = nil }
    }

    /// Clears focus, grace and deduplication state (e.g. when a connection drops or stops).
    public mutating func reset() {
        isFocused = false
        grace = nil
        lastSynced = nil
    }

    /// Returns true when `item` is valid, this machine is allowed to update the Mac pasteboard,
    /// and the update isn't a redundant echo of what is already on it.
    public mutating func shouldApply(
        _ item: ClipboardItem, isFocused focused: Bool, otherWindowIsKey: Bool,
        pasteboardChangeCount: Int, now: ContinuousClock.Instant
    ) -> Bool {
        guard item.isValid else { return false }

        if focused {
            isFocused = true
            grace = nil
        } else if otherWindowIsKey {
            isFocused = false
            grace = nil
            return false
        } else if let pending = grace {
            guard now <= pending.until && pasteboardChangeCount == pending.changeCount else {
                grace = nil
                return false
            }
        } else {
            return false
        }

        if let lastSynced, lastSynced.changeCount == pasteboardChangeCount,
           lastSynced.fingerprint == Fingerprint(item) {
            return false
        }
        return true
    }
}

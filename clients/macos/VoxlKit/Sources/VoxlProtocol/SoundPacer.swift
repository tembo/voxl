/// Keeps the sound a little behind the network, so that a late packet doesn't make a hole in
/// it, and never far behind. Counts in packets, of 10 ms each. voxl sends none during silence.
public struct SoundPacer: Sendable {
    /// What's in hand when sound starts. Wi-Fi often holds packets up for more than the 50 ms
    /// of web/src/worklets/audio.ts.
    public static let cushion = 8
    /// More than this is delay. It doesn't go away by itself: sound comes in as fast as it plays.
    public static let limit = 15

    private var isSkipping = false

    public init() {}

    /// How much silence goes before the next packet, or nil to leave that out. `queued` is
    /// what hasn't been heard yet, and `waiting` what has arrived after this packet.
    public mutating func next(queued: Int, waiting: Int) -> Int? {
        if queued >= Self.limit { isSkipping = true }
        if queued <= Self.cushion { isSkipping = false }
        // Packets pile up while the device starts.
        if isSkipping || queued == 0 && waiting > Self.cushion { return nil }
        return queued == 0 ? Self.cushion - waiting : 0
    }
}

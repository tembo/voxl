/// Decides when the video of a machine in the overview takes a rest. A still desktop sends
/// nothing, so its video can stay on and shows the next change at once. One that moves would
/// cost as much as on the whole screen, so its video goes off after a moment and on again after
/// `rest`, with one keyframe.
public struct PreviewPacer: Sendable {
    public typealias Instant = ContinuousClock.Instant
    public static let rest: Duration = .seconds(2)
    /// More than the four of a still desktop: the first, and three that sharpen it from 150 ms
    /// on (the server's `--paintover-burst`).
    static let perSecond = 5
    /// The server squeezes the first picture of a stream, and may leave out its lower part.
    /// The rest of it comes within this time, also while something moves.
    static let settling: Duration = .milliseconds(200)

    private var first: Instant?
    private var recent: [Instant] = []
    private var partial: (frame: UInt32, parts: Int)?

    public init() {}

    /// Takes a part of a frame. True once that's whole and it's time to rest.
    public mutating func received(frame: UInt32, parts: Int, at now: Instant = .now) -> Bool {
        let have = (partial?.frame == frame ? partial!.parts : 0) + 1
        partial = (frame, have)
        guard have >= parts else { return false }
        partial = nil
        recent.removeAll { $0.duration(to: now) >= .seconds(1) }
        recent.append(now)
        guard let first else {
            first = now
            return false
        }
        return recent.count >= Self.perSecond && first.duration(to: now) >= Self.settling
    }
}

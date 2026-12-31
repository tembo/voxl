/// Decides when the video of a machine in the overview takes a rest. A still desktop sends
/// nothing, so its video can stay on and shows the next change at once. One that moves would
/// cost as much as on the whole screen, so its video goes off after a couple of pictures and
/// on again after `rest`, with one keyframe.
public struct PreviewPacer: Sendable {
    public typealias Instant = ContinuousClock.Instant
    public static let rest: Duration = .seconds(1)
    /// The server sharpens a still picture with three more (`--paintover-burst`), from 150 ms
    /// after it. A second one before that is movement.
    static let motion: Duration = .milliseconds(100)
    static let perSecond = 5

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
        return first.duration(to: now) < Self.motion || recent.count >= Self.perSecond
    }
}

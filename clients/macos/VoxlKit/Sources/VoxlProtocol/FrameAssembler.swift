/// Puts a frame's stripes back together. A frame is a set of stripe updates sharing an id;
/// frames come out whole and in the order they were sent.
public struct FrameAssembler<Part> {
    public struct Frame {
        public let id: UInt32
        public let parts: [Part]
    }

    private struct Pending {
        var missing: Int
        var parts: [Part] = []
    }

    private var pending: [UInt32: Pending] = [:]
    /// Ids not handed out yet, oldest first. Kept in arrival order: ids wrap around.
    private var order: [UInt32] = []

    public init() {}

    /// A stripe update for `frame` arrived and is on its way through the decoder.
    public mutating func expect(frame: UInt32, parts: Int) {
        guard pending[frame] == nil else { return }
        pending[frame] = Pending(missing: parts)
        order.append(frame)
    }

    /// A stripe update is decoded, or (`nil`) won't be. Returns the frames that are now
    /// complete; one whose every part was dropped comes out empty, so it's still acked.
    public mutating func finish(frame: UInt32, part: Part?) -> [Frame] {
        guard pending[frame] != nil else { return [] }
        pending[frame]!.missing -= 1
        if let part { pending[frame]!.parts.append(part) }
        var done: [Frame] = []
        while let id = order.first, let f = pending[id], f.missing <= 0 {
            order.removeFirst()
            pending[id] = nil
            done.append(Frame(id: id, parts: f.parts))
        }
        return done
    }

    public mutating func reset() {
        pending.removeAll()
        order.removeAll()
    }
}

import CoreVideo
import Foundation
import Synchronization
import Testing
import VoxlProtocol
@testable import VoxlKit

/// Decodes a session recorded from voxl 0.4.1 showing four solid quarters (red, green,
/// blue, white) of a 640x480 desktop, one of which changes to yellow.
@Suite struct VideoDecoderTests {
    /// Length-prefixed (u32 big-endian) binary messages, as they came over the socket.
    private func recording(_ name: String) throws -> [VideoPacket] {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/" + name, withExtension: "bin"))
        var data = try Data(contentsOf: url)
        var out: [VideoPacket] = []
        while data.count > 4 {
            let n = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            if case .video(let p)? = ServerMessage.parse(binary: data.dropFirst(4).prefix(n)) { out.append(p) }
            data = data.dropFirst(4 + n)
        }
        return out
    }

    private final class Sink: Sendable {
        let frames = Mutex<[[DecodedStripe]]>([])
        let commands = Mutex<[Command]>([])
        func attach(to d: VideoDecoder) {
            d.onFrame = { _, f in self.frames.withLock { $0.append(f) } }
            d.onCommand = { c in self.commands.withLock { $0.append(c) } }
        }
        func waitForAcks(_ n: Int) async throws {
            for _ in 0..<500 {
                if commands.withLock({ $0.count { if case .ack = $0 { true } else { false } } }) >= n { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("only \(commands.withLock { $0.count }) commands")
        }
    }

    private func luma(_ b: CVPixelBuffer, x: Int, y: Int) -> Int {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let p = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
        return Int(p[y * CVPixelBufferGetBytesPerRowOfPlane(b, 0) + x])
    }

    @Test(arguments: [("one-stripe", 1), ("two-stripes", 2)])
    func decodesARecordedSession(name: String, stripes: Int) async throws {
        let packets = try recording(name)
        let ids = packets.map(\.frame).reduce(into: [UInt32]()) { if $0.last != $1 { $0.append($1) } }
        try #require(ids.count > 2)
        let decoder = VideoDecoder(), sink = Sink()
        sink.attach(to: decoder)
        packets.forEach(decoder.decode)
        try await sink.waitForAcks(ids.count)

        #expect(sink.commands.withLock { $0 } == ids.map(Command.ack), "every frame acked once, in order")
        // The desktop as it ends up: the latest picture of each stripe.
        var screen: [Int: DecodedStripe] = [:]
        for part in sink.frames.withLock({ $0.joined() }) { screen[part.index] = part }
        #expect(screen.count == stripes)
        func at(_ x: Int, _ y: Int) throws -> Int {
            let s = try #require(screen.values.filter { $0.y <= y }.max { $0.y < $1.y })
            return luma(s.pixels, x: x, y: y - s.y)
        }
        // BT.601 limited-range luma of each colour.
        #expect(abs(try at(160, 120) - 210) <= 4, "red turned yellow")
        #expect(abs(try at(480, 120) - 145) <= 4, "green")
        #expect(abs(try at(160, 360) - 41) <= 4, "blue")
        #expect(abs(try at(480, 360) - 235) <= 4, "white")
    }

    @Test func joiningMidStreamAsksForAKeyframeAndStillAcks() async throws {
        let packets = try recording("one-stripe").drop { $0.isKeyframe }
        let first = try #require(packets.first)
        let decoder = VideoDecoder(), sink = Sink()
        sink.attach(to: decoder)
        decoder.decode(first)
        try await sink.waitForAcks(1)
        #expect(sink.commands.withLock { $0 } == [.keyframe, .ack(first.frame)])
        #expect(sink.frames.withLock { $0.isEmpty })
    }

    @Test func framesCarryTheStreamTheyWereDecodedFor() async throws {
        let packets = try recording("two-stripes")
        let count = Set(packets.map(\.frame)).count
        let decoder = VideoDecoder(), sink = Sink(), streams = Mutex<[UInt64]>([])
        sink.attach(to: decoder)
        decoder.onFrame = { stream, _ in streams.withLock { if $0.last != stream { $0.append(stream) } } }
        // The new stream starts while frames of the old one are still being decoded.
        decoder.reset(stream: 7)
        packets.forEach(decoder.decode)
        decoder.reset(stream: 8)
        packets.forEach(decoder.decode)
        try await sink.waitForAcks(2 * count)
        #expect(streams.withLock { $0 } == [7, 8])
    }
}

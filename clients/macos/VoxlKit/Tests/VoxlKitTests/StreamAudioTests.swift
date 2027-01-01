import AVFAudio
import Foundation
import Testing
@testable import VoxlKit

@Suite struct StreamAudioTests {
    @Test func decodesStereoOpus() throws {
        let decoder = try #require(OpusDecoder())
        // Opus fullband, 10 ms, stereo, silence.
        let silence = Data([0xf4, 0xff, 0xfe])
        _ = decoder.decode(silence) // Prime the system codec.
        let pcm = try #require(decoder.decode(silence))
        #expect(pcm.frameLength == 480)
        #expect(pcm.format.channelCount == 2)
        #expect(pcm.format.sampleRate == 48_000)
        #expect(decoder.decode(Data()) == nil)
        #expect(decoder.decode(Data(count: 4001)) == nil)
    }

    /// Building an engine takes longer than the 10 ms until the next packet.
    @Test func anOutputThatDoesNotStartIsNotTriedForEveryPacket() {
        nonisolated(unsafe) var tries = 0
        let audio = StreamAudio(retryDelay: .seconds(3600)) { _ in
            tries += 1
            throw CocoaError(.featureUnsupported)
        }
        func receive() {
            for _ in 0..<20 {
                audio.receive(Data([0xf4, 0xff, 0xfe]))
                audio.settle()
            }
        }
        receive()
        #expect(tries == 1)
        audio.stop()
        receive()
        #expect(tries == 2, "shown again, it's tried at once")
    }
}

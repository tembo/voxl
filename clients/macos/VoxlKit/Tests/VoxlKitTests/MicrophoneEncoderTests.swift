import AVFAudio
import Foundation
import Testing
@testable import VoxlKit

@Suite struct MicrophoneEncoderTests {
    /// Whatever the device's rate, and however it cuts up the sound, a second of a tone is 50
    /// packets of 20 ms with the same tone in them.
    @Test(arguments: [16_000.0, 24_000, 44_100, 48_000])
    func aToneComesBackFromItsPackets(rate: Double) throws {
        let encoder = try #require(MicrophoneEncoder(sampleRate: rate))
        let samples = (0..<Int(rate)).map { Float(0.5 * sin(2 * .pi * 440 * Double($0) / rate)) }
        var packets: [Data] = []
        for start in stride(from: 0, to: samples.count, by: 471) {
            packets += encoder.encode(Array(samples[start..<min(start + 471, samples.count)]))
        }
        // The encoder and the resampler hold on to the last few milliseconds.
        #expect((47...50).contains(packets.count), "\(packets.count) packets")
        #expect(packets.reduce(0) { $0 + $1.count } < 6000, "32 kbit/s is 4000 bytes")

        let heard = try decode(packets).dropFirst(4800)
        var crossings = 0
        for (a, b) in zip(heard, heard.dropFirst()) where a < 0 && b >= 0 { crossings += 1 }
        let pitch = Double(crossings) * 48_000 / Double(heard.count)
        #expect(abs(pitch - 440) < 5, "\(pitch) Hz")
        let level = (heard.reduce(0) { $0 + $1 * $1 } / Float(heard.count)).squareRoot()
        #expect(level > 0.25 && level < 0.45, "\(level)")
    }

    private func decode(_ packets: [Data]) throws -> [Float] {
        let input = try #require(AVAudioFormat(settings: [
            AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
        ]))
        let output = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let converter = try #require(AVAudioConverter(from: input, to: output))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 96_000))
        nonisolated(unsafe) var rest = packets[...]
        let status = converter.convert(to: pcm, error: nil) { _, status in
            guard let packet = rest.popFirst() else {
                status.pointee = .endOfStream
                return nil
            }
            let buffer = AVAudioCompressedBuffer(format: input, packetCapacity: 1, maximumPacketSize: packet.count)
            packet.copyBytes(to: buffer.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
            buffer.packetCount = 1
            buffer.byteLength = UInt32(packet.count)
            buffer.packetDescriptions?.pointee = AudioStreamPacketDescription(
                mStartOffset: 0, mVariableFramesInPacket: 960, mDataByteSize: UInt32(packet.count))
            status.pointee = .haveData
            return buffer
        }
        try #require(status != .error)
        return Array(UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength)))
    }
}

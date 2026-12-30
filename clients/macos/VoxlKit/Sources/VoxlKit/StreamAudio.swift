import AVFAudio
import AudioToolbox
import Foundation
import Synchronization

/// Voxl sends one raw stereo Opus packet per 10 ms, without a container.
final class OpusDecoder {
    private let converter: AVAudioConverter

    init?() {
        guard let input = AVAudioFormat(settings: [
            AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
        ]), let output = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
            let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.converter = converter
    }

    func decode(_ bytes: Data) -> AVAudioPCMBuffer? {
        guard !bytes.isEmpty, bytes.count <= 4000,
              let pcm = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 960) else { return nil }
        // The converter can ask for more input while filling a single PCM buffer.
        let supplied = Mutex(false)
        let status = converter.convert(to: pcm, error: nil) { [input = converter.inputFormat] _, status in
            let first = supplied.withLock { sent in
                defer { sent = true }
                return !sent
            }
            guard first else {
                status.pointee = .noDataNow
                return nil
            }
            let packet = AVAudioCompressedBuffer(
                format: input, packetCapacity: 1, maximumPacketSize: bytes.count)
            bytes.copyBytes(to: packet.data.assumingMemoryBound(to: UInt8.self), count: bytes.count)
            packet.packetCount = 1
            packet.byteLength = UInt32(bytes.count)
            packet.packetDescriptions?.pointee = AudioStreamPacketDescription(
                mStartOffset: 0, mVariableFramesInPacket: 480, mDataByteSize: packet.byteLength)
            status.pointee = .haveData
            return packet
        }
        guard status != .error, pcm.frameLength > 0 else { return nil }
        return pcm
    }
}

/// The serial queue owns the decoder, engine and player. Device startup must never
/// block the connection queue or delay the video and keyboard.
final class StreamAudio: @unchecked Sendable {
    private let queue = DispatchQueue(label: "voxl.audio", qos: .userInitiated)
    private let slots = DispatchSemaphore(value: 12)
    private var decoder: OpusDecoder?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?

    func receive(_ data: Data) {
        // Bound both pending work and scheduled audio to about 120 ms.
        guard slots.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            if decoder == nil { decoder = OpusDecoder() }
            guard let pcm = decoder?.decode(data) else { slots.signal(); return }
            if engine?.isRunning != true || player?.isPlaying != true {
                let engine = AVAudioEngine()
                let player = AVAudioPlayerNode()
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: pcm.format)
                do { try engine.start() } catch { slots.signal(); return }
                self.engine = engine
                self.player = player
                player.play()
            }
            player?.scheduleBuffer(pcm, completionCallbackType: .dataRendered) { [slots] _ in
                slots.signal()
            }
        }
    }

    func stop() {
        queue.async { [self] in
            player?.stop()
            engine?.stop()
            player = nil
            engine = nil
            decoder = nil
        }
    }
}

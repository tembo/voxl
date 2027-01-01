import AVFAudio
import AudioToolbox
import Foundation
import Synchronization
import VoxlProtocol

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
        nonisolated(unsafe) var isSupplied = false
        let status = converter.convert(to: pcm, error: nil) { [input = converter.inputFormat] _, status in
            guard !isSupplied else {
                status.pointee = .noDataNow
                return nil
            }
            isSupplied = true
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

/// The Mac's sound output, from when it starts until it's stopped or stops by itself: the
/// device went away or changed, or the Mac slept.
final class SoundOutput {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let unheard = Counter()

    init(_ format: AVAudioFormat) throws {
        // Without a device the rate is 0, and connecting to that raises an exception.
        guard engine.outputNode.outputFormat(forBus: 0).sampleRate > 0 else {
            throw CocoaError(.featureUnsupported)
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        player.play()
    }

    deinit {
        player.stop()
        engine.stop()
    }

    var isRunning: Bool { engine.isRunning && player.isPlaying }
    /// How many packets haven't been heard yet.
    var queued: Int { unheard.value }

    func play(_ pcm: AVAudioPCMBuffer, packets: Int = 1) {
        unheard.add(packets)
        player.scheduleBuffer(pcm, completionCallbackType: .dataRendered) { [unheard] _ in unheard.add(-packets) }
    }
}

private final class Counter: Sendable {
    private let count = Atomic(0)
    var value: Int { count.load(ordering: .relaxed) }
    func add(_ n: Int) { count.add(n, ordering: .relaxed) }
}

/// Plays one machine's sound. The serial queue owns the decoder and the output. Device startup
/// must never block the connection queue or delay the video and keyboard.
final class StreamAudio: @unchecked Sendable {
    private let queue = DispatchQueue(label: "voxl.audio", qos: .userInitiated)
    private let waiting = Counter()
    private let open: (AVAudioFormat) throws -> SoundOutput
    private let retryDelay: Duration
    private let idleDelay: Duration
    private var decoder: OpusDecoder?
    private var output: SoundOutput?
    private var pacer = SoundPacer()
    /// The output didn't start: it isn't tried again before this.
    private var retry: ContinuousClock.Instant?

    init(
        retryDelay: Duration = .seconds(1), idleDelay: Duration = .seconds(60),
        open: @escaping (AVAudioFormat) throws -> SoundOutput = { try SoundOutput($0) }
    ) {
        self.retryDelay = retryDelay
        self.idleDelay = idleDelay
        self.open = open
    }

    func receive(_ data: Data) {
        // While the device starts, the rest waits here.
        guard waiting.value < SoundPacer.limit else { return }
        waiting.add(1)
        queue.async { [self] in
            waiting.add(-1)
            play(data)
        }
    }

    func stop() {
        queue.async { [self] in
            output = nil
            decoder = nil
            retry = nil
            pacer = SoundPacer()
        }
    }

    /// Waits until everything received or stopped before is dealt with.
    func settle() { queue.sync {} }

    private func play(_ data: Data) {
        if let retry, retry > .now { return }
        if decoder == nil { decoder = OpusDecoder() }
        guard let pcm = decoder?.decode(data) else { return }
        if output?.isRunning != true {
            // The old one goes first, and what it still had with it.
            output = nil
            do {
                output = try open(pcm.format)
                retry = nil
                closeWhenSilent()
            } catch {
                retry = .now + retryDelay
                return
            }
        }
        guard let output, let silence = pacer.next(queued: output.queued, waiting: waiting.value) else { return }
        if silence > 0, let cushion = Self.silence(packets: silence, pcm.format) { output.play(cushion, packets: silence) }
        output.play(pcm)
    }

    /// An open output keeps the Mac from going to sleep, also while there's nothing to hear.
    private func closeWhenSilent() {
        let (seconds, attoseconds) = idleDelay.components
        queue.asyncAfter(deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18) { [weak self, weak output] in
            guard let self, let output, output === self.output else { return }
            if output.queued == 0 { self.output = nil } else { closeWhenSilent() }
        }
    }

    private static func silence(packets: Int, _ format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(packets * 480)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let channels = pcm.floatChannelData
        else { return nil }
        pcm.frameLength = frames
        for channel in 0..<Int(format.channelCount) { channels[channel].update(repeating: 0, count: Int(frames)) }
        return pcm
    }
}

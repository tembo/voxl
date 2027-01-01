import AVFoundation
import CoreAudio
import Foundation

public enum MicrophoneProblem: Error, Equatable, Sendable {
    /// The user, or whoever manages this Mac, doesn't let voxl use it.
    case denied
    case noInput
    case failed(String)
}

/// Where the microphone's sound comes from. It's used once: after `stop` it stays off.
public protocol MicrophoneInput: AnyObject, Sendable {
    /// Whether voxl may listen. macOS asks the user the first time.
    func isAllowed() async -> Bool
    /// `onPacket` gets 20 ms mono Opus packets, `onEnd` why it stopped by itself. Neither is
    /// called on the main thread.
    func start(
        onPacket: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable (MicrophoneProblem) -> Void
    ) async throws(MicrophoneProblem)
    func stop()
}

/// The Mac's input device as it is, without Apple's voice processing: that cancels echo, but
/// turns all other sound on the Mac down by 8 dB at the least. Everything happens on one
/// queue, as starting a device takes a moment.
public final class MicrophoneCapture: MicrophoneInput, @unchecked Sendable {
    /// Shared, so the last capture has let go of the device before the next one takes it.
    private static let queue = DispatchQueue(label: "voxl.microphone", qos: .userInteractive)

    private var engine: AVAudioEngine?
    private var encoder: MicrophoneEncoder?
    /// Counts engines, as sound from the last one may still be on its way.
    private var run = 0
    private var isStopped = false
    /// The input device the engine was started with.
    private var used = AudioObjectID(kAudioObjectUnknown)
    private var onPacket: (@Sendable (Data) -> Void)?
    private var onEnd: (@Sendable (MicrophoneProblem) -> Void)?
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var engineObserver: (any NSObjectProtocol)?
    private var check: DispatchWorkItem?

    public init() {}

    public func isAllowed() async -> Bool { await AVCaptureDevice.requestAccess(for: .audio) }

    public func start(
        onPacket: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable (MicrophoneProblem) -> Void
    ) async throws(MicrophoneProblem) {
        let result: Result<Void, MicrophoneProblem> = await withCheckedContinuation { done in
            Self.queue.async { [self] in
                guard !isStopped else { return done.resume(returning: .success(())) }
                self.onPacket = onPacket
                self.onEnd = onEnd
                do throws(MicrophoneProblem) {
                    try open()
                    watchDevices()
                    done.resume(returning: .success(()))
                } catch {
                    tearDown()
                    done.resume(returning: .failure(error))
                }
            }
        }
        try result.get()
    }

    public func stop() { Self.queue.async { [self] in tearDown() } }

    private func tearDown() {
        isStopped = true
        check?.cancel()
        if let deviceListener {
            var address = Self.defaultInput
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, Self.queue, deviceListener)
        }
        deviceListener = nil
        close()
        onPacket = nil
        onEnd = nil
    }

    // MARK: The engine

    private func open() throws(MicrophoneProblem) {
        used = Self.inputDevice()
        guard used != kAudioObjectUnknown else { throw .noInput }
        let engine = AVAudioEngine(), input = engine.inputNode
        self.engine = engine
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, let encoder = MicrophoneEncoder(sampleRate: format.sampleRate)
        else { throw .failed("The input device has no usable format.") }
        self.encoder = encoder
        run += 1
        let run = run
        // A tap only gets sound every 100 ms, which is most of what voxl buffers. This gets it
        // as the device delivers it, mixed down from the first two channels.
        let sink = AVAudioSinkNode { [weak self] _, frames, buffers in
            let all = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffers)).prefix(2)
                .compactMap { $0.mData?.assumingMemoryBound(to: Float.self) }
            guard !all.isEmpty else { return noErr }
            let samples = (0..<Int(frames)).map { i in all.reduce(0) { $0 + $1[i] } / Float(all.count) }
            Self.queue.async { [weak self] in self?.captured(samples, run: run) }
            return noErr
        }
        engine.attach(sink)
        engine.connect(input, to: sink, format: format)
        engineObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            Self.queue.async { [weak self] in self?.devicesChanged() }
        }
        do { try engine.start() } catch { throw .failed(error.localizedDescription) }
    }

    private func close() {
        engineObserver.map(NotificationCenter.default.removeObserver)
        engineObserver = nil
        engine?.stop()
        // The device is only let go of once the engine is gone.
        engine = nil
        encoder = nil
    }

    private func captured(_ samples: [Float], run: Int) {
        guard run == self.run, let encoder, let onPacket else { return }
        encoder.encode(samples).forEach(onPacket)
    }

    // MARK: Devices that come and go

    private func watchDevices() {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.devicesChanged() }
        deviceListener = listener
        var address = Self.defaultInput
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, Self.queue, listener)
    }

    /// Changes come several at a time, and a headset takes a moment to be ready.
    private func devicesChanged(attempt: Int = 0) {
        check?.cancel()
        guard !isStopped else { return }
        let check = DispatchWorkItem { [weak self] in self?.followDevices(attempt: attempt) }
        self.check = check
        Self.queue.asyncAfter(deadline: .now() + 0.3, execute: check)
    }

    /// Starts over with the input there is now, unless nothing that matters changed.
    private func followDevices(attempt: Int) {
        guard !isStopped, engine?.isRunning != true || used != Self.inputDevice() else { return }
        close()
        do throws(MicrophoneProblem) { try open() } catch {
            close()
            guard attempt == 5 else { return devicesChanged(attempt: attempt + 1) }
            let onEnd = onEnd
            tearDown()
            onEnd?(error)
        }
    }

    private static let defaultInput = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private static func inputDevice() -> AudioObjectID {
        var address = defaultInput, id = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return id
    }
}

/// Mono samples at any rate to 20 ms Opus packets at 48 kHz and 32 kbit/s, like the web client.
final class MicrophoneEncoder {
    private let converter: AVAudioConverter
    /// Asking the converter for it from its own callback is a deadlock.
    private let format: AVAudioFormat
    private var waiting: [Float] = []

    init?(sampleRate: Double) {
        var opus = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 960,
            mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let input = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let output = AVAudioFormat(streamDescription: &opus),
              let converter = AVAudioConverter(from: input, to: output)
        else { return nil }
        converter.bitRate = 32_000
        format = input
        self.converter = converter
    }

    /// The packets these samples complete. What's left over is for the next call.
    func encode(_ samples: [Float]) -> [Data] {
        waiting += samples
        let out = AVAudioCompressedBuffer(
            format: converter.outputFormat, packetCapacity: 8, maximumPacketSize: max(converter.maximumOutputPacketSize, 1500))
        var packets: [Data] = []
        var status = AVAudioConverterOutputStatus.haveData
        while status == .haveData {
            status = converter.convert(to: out, error: nil) { [self] wanted, status in
                guard !waiting.isEmpty,
                      let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(waiting.count))
                else {
                    status.pointee = .noDataNow
                    return nil
                }
                pcm.frameLength = pcm.frameCapacity
                waiting.withUnsafeBufferPointer { pcm.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
                waiting.removeAll(keepingCapacity: true)
                status.pointee = .haveData
                return pcm
            }
            guard status != .error, let descriptions = out.packetDescriptions else { break }
            for packet in UnsafeBufferPointer(start: descriptions, count: Int(out.packetCount)) where packet.mDataByteSize > 0 {
                packets.append(Data(bytes: out.data + Int(packet.mStartOffset), count: Int(packet.mDataByteSize)))
            }
            if out.packetCount == 0 { break }
        }
        return packets
    }
}

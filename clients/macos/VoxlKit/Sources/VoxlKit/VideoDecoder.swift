import CoreMedia
import Foundation
import VideoToolbox
import VoxlProtocol

/// A decoded stripe and where it goes on the desktop.
public struct DecodedStripe: @unchecked Sendable {
    public let index: Int
    public let y: Int
    /// NV12, backed by an IOSurface. Never written to after decoding.
    public let pixels: CVPixelBuffer
}

/// Turns video messages into whole decoded frames. Runs on its own queue, so a slow frame
/// doesn't hold up input or pings on the connection.
final class VideoDecoder: @unchecked Sendable {
    /// A frame's stripes, ready to show, and the stream they belong to.
    var onFrame: (@Sendable (_ stream: UInt64, [DecodedStripe]) -> Void)?
    /// Acks, and requests for a keyframe.
    var onCommand: (@Sendable (Command) -> Void)?

    private struct Stripe {
        var format: CMVideoFormatDescription?
        var session: VTDecompressionSession?
        var sps: Data?
        var pps: Data?
        /// Nothing decodes until a keyframe arrives.
        var waiting = true
    }

    // Everything below is only touched on `queue`.
    private let queue = DispatchQueue(label: "voxl.decode", qos: .userInteractive)
    private var stream: UInt64 = 0
    private var stripes: [Int: Stripe] = [:]
    private var assembler = FrameAssembler<DecodedStripe>()
    private var askedForKeyframe = ContinuousClock.now - .seconds(1)

    deinit { for s in stripes.values { s.session.map(VTDecompressionSessionInvalidate) } }

    /// Starts over for a new stream.
    func reset(stream: UInt64) {
        queue.async { [self] in
            self.stream = stream
            for s in stripes.values { s.session.map(VTDecompressionSessionInvalidate) }
            stripes.removeAll()
            assembler.reset()
        }
    }

    func decode(_ packet: VideoPacket) {
        queue.async { [self] in
            assembler.expect(frame: packet.frame, parts: packet.parts)
            let pixels = pixels(of: packet)
            if pixels == nil { requestKeyframe() }
            let part = pixels.map { DecodedStripe(index: packet.stripe, y: packet.y, pixels: $0) }
            for frame in assembler.finish(frame: packet.frame, part: part) {
                if !frame.parts.isEmpty { onFrame?(stream, frame.parts) }
                // Sent once decoded, shown or not: the server measures this Mac's pace by it.
                onCommand?(.ack(frame.id))
            }
        }
    }

    private func requestKeyframe() {
        guard askedForKeyframe.duration(to: .now) > .milliseconds(500) else { return }
        askedForKeyframe = .now
        onCommand?(.keyframe)
    }

    private func pixels(of packet: VideoPacket) -> CVPixelBuffer? {
        var stripe = stripes[packet.stripe] ?? Stripe()
        defer { stripes[packet.stripe] = stripe }
        if stripe.waiting && !packet.isKeyframe { return nil }
        let unit = AnnexB(packet.payload)
        if packet.isKeyframe, let sps = unit.sps, let pps = unit.pps, sps != stripe.sps || pps != stripe.pps {
            stripe.session.map(VTDecompressionSessionInvalidate)
            stripe = Stripe()
            guard let format = Self.format(sps: sps, pps: pps), let session = Self.session(format) else { return nil }
            stripe.format = format
            stripe.session = session
            stripe.sps = sps
            stripe.pps = pps
        }
        guard let session = stripe.session, let format = stripe.format, let sample = Self.sample(unit.avcc, format)
        else { return nil }

        // Without the asynchronous flag the handler has run by the time this returns.
        nonisolated(unsafe) var output: CVPixelBuffer?
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, image, _, _ in
            if status == noErr { output = image }
        }
        stripe.waiting = status != noErr || output == nil
        if status == kVTInvalidSessionErr {
            // The Mac slept, or the decoder was taken away: make a new one at the next keyframe.
            stripe = Stripe()
        }
        return output
    }

    private static func format(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var format: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { s in
            pps.withUnsafeBytes { p in
                let sets = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: sets,
                    parameterSetSizes: [s.count, p.count], nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            }
        }
        return status == noErr ? format : nil
    }

    private static func session(_ format: CMVideoFormatDescription) -> VTDecompressionSession? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]
        var session: VTDecompressionSession?
        VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
        if let session {
            VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
        return session
    }

    private static func sample(_ avcc: Data, _ format: CMVideoFormatDescription) -> CMSampleBuffer? {
        guard !avcc.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: avcc.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr, let block,
            avcc.withUnsafeBytes({
                CMBlockBufferReplaceDataBytes(
                    with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
            }) == noErr
        else { return nil }
        var sample: CMSampleBuffer?
        var size = avcc.count
        CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        return sample
    }
}

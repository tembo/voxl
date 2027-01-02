// rec <window number> <seconds> <out.mov>: films one window with ScreenCaptureKit at up to 60 fps.
import AppKit
import AVFoundation
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)
final class Recorder: NSObject, SCStreamOutput {
  let writer: AVAssetWriter, input: AVAssetWriterInput
  var frames = 0, first: CMTime?
  init(_ url: URL, _ size: CGSize) throws {
    writer = try AVAssetWriter(url: url, fileType: .mov)
    input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
      AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 60_000_000],
    ])
    input.expectsMediaDataInRealTime = true
    writer.add(input)
    writer.startWriting()
    super.init()
  }
  func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
    guard let info = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
          info.first?[.status] as? Int == SCFrameStatus.complete.rawValue else { return }
    if first == nil {
      first = buffer.presentationTimeStamp
      writer.startSession(atSourceTime: first!)
      print("start", first!.seconds)
    }
    if input.isReadyForMoreMediaData { input.append(buffer); frames += 1 }
  }
}
_ = NSApplication.shared
let arguments = CommandLine.arguments
// rec <x> <y> <width> <height> <seconds> <out.mov>: films a part of the main display, pointer and all.
let n = arguments.dropFirst().prefix(5).map { Double($0)! }
let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
let display = content.displays.first { $0.displayID == CGMainDisplayID() }!
let size = CGSize(width: n[2] * 1.6, height: n[3] * 1.6)
let setup = SCStreamConfiguration()
setup.sourceRect = CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
setup.width = Int(size.width)
setup.height = Int(size.height)
setup.minimumFrameInterval = CMTime(value: 1, timescale: 60)
setup.queueDepth = 8
setup.showsCursor = true
let recorder = try Recorder(URL(fileURLWithPath: arguments[6]), size)
let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: setup, delegate: nil)
try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: DispatchQueue(label: "frames"))
try await stream.startCapture()
try await Task.sleep(for: .seconds(n[4]))
try await stream.stopCapture()
recorder.input.markAsFinished()
await recorder.writer.finishWriting()
print("frames", recorder.frames)

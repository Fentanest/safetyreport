import AVFoundation
import CoreVideo
import Foundation

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
  AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
  AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 700000]
])
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
  sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180])
writer.add(input)
guard writer.startWriting() else { fatalError("fixture_writer_start") }
writer.startSession(atSourceTime: .zero)
for frame in 0..<60 {
  while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.001) }
  var pixel: CVPixelBuffer?
  guard CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pixel) == kCVReturnSuccess,
    let pixel else { fatalError("fixture_pixel_buffer") }
  CVPixelBufferLockBaseAddress(pixel, [])
  let bytes = CVPixelBufferGetBaseAddress(pixel)!.assumingMemoryBound(to: UInt8.self)
  let stride = CVPixelBufferGetBytesPerRow(pixel)
  for y in 0..<180 { for x in 0..<320 {
    let at = y * stride + x * 4
    bytes[at] = UInt8((x * 7 + y * 13 + frame * 17) % 256)
    bytes[at+1] = UInt8((x + frame * 3) % 256)
    bytes[at+2] = UInt8((y * 2 + frame) % 256)
    bytes[at+3] = 255
  } }
  CVPixelBufferUnlockBaseAddress(pixel, [])
  guard adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else { fatalError("fixture_append") }
}
input.markAsFinished()
let finished = DispatchSemaphore(value: 0)
writer.finishWriting { finished.signal() }
finished.wait()
guard writer.status == .completed else { fatalError("fixture_writer_complete") }
print("PASS generated synthetic H264 local movie")

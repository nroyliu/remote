import Flutter
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

final class AvcTextureIOS: NSObject, FlutterTexture {
  private let registry: FlutterTextureRegistry
  private let channel: FlutterMethodChannel
  private(set) var id: Int64 = 0
  private let queue = DispatchQueue(label: "RemoteDesk iOS AVC")
  private var session: VTDecompressionSession?
  private var format: CMVideoFormatDescription?
  private var pixelBuffer: CVPixelBuffer?
  private var width = 0
  private var height = 0
  private var queued = 0
  private var closed = false

  init(registry: FlutterTextureRegistry, channel: FlutterMethodChannel) {
    self.registry = registry
    self.channel = channel
    super.init()
    self.id = registry.register(self)
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    guard let pixelBuffer else { return nil }
    return Unmanaged.passRetained(pixelBuffer)
  }

  func submit(_ packet: Data) {
    queue.async { [weak self] in
      guard let self, !self.closed else { return }
      if self.queued >= 6 {
        self.fail()
        return
      }
      self.queued += 1
      defer { self.queued -= 1 }
      do {
        try self.decode(packet)
      } catch {
        self.fail()
      }
    }
  }

  func close() {
    queue.sync {
      closed = true
      if let session { VTDecompressionSessionInvalidate(session) }
      session = nil
      format = nil
      pixelBuffer = nil
    }
    registry.unregisterTexture(id)
  }

  private func fail() {
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.closed else { return }
      self.channel.invokeMethod("error", arguments: self.id)
    }
  }

  private func decode(_ packet: Data) throws {
    guard packet.count > 9 else { throw AvcError.invalidPacket }
    let bytes = [UInt8](packet)
    let codec = bytes[0]
    let packetWidth = Int(UInt32(bytes[1]) << 24 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 8 | UInt32(bytes[4]))
    let packetHeight = Int(UInt32(bytes[5]) << 24 | UInt32(bytes[6]) << 16 | UInt32(bytes[7]) << 8 | UInt32(bytes[8]))
    guard packetWidth > 0, packetHeight > 0, packetWidth <= 8192, packetHeight <= 8192 else {
      throw AvcError.invalidPacket
    }
    let nalUnits = parseAnnexB(Array(bytes.dropFirst(9)))
    guard !nalUnits.isEmpty else { throw AvcError.invalidPacket }
    let key = codec == 2

    if session == nil || width != packetWidth || height != packetHeight {
      guard key else { return }
      guard let sps = nalUnits.first(where: { ($0.first ?? 0) & 0x1f == 7 }),
            let pps = nalUnits.first(where: { ($0.first ?? 0) & 0x1f == 8 }) else {
        throw AvcError.invalidPacket
      }
      try createDecoder(width: packetWidth, height: packetHeight, sps: sps, pps: pps)
    }

    var avcc = Data()
    for nal in nalUnits where !nal.isEmpty {
      var length = UInt32(nal.count).bigEndian
      withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
      avcc.append(contentsOf: nal)
    }
    var block: CMBlockBuffer?
    let status = CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault,
      memoryBlock: nil,
      blockLength: avcc.count,
      blockAllocator: kCFAllocatorDefault,
      customBlockSource: nil,
      offsetToData: 0,
      dataLength: avcc.count,
      flags: 0,
      blockBufferOut: &block
    )
    if status == noErr, let block {
      let copied = [UInt8](avcc)
      copied.withUnsafeBytes { raw in
        if let base = raw.baseAddress {
          CMBlockBufferReplaceDataBytes(
            with: base,
            blockBuffer: block,
            offsetIntoDestination: 0,
            dataLength: copied.count
          )
        }
      }
    }
    guard status == noErr, let block, let format else { throw AvcError.decodeFailed }
    var timing = CMSampleTimingInfo(
      duration: CMTime.invalid,
      presentationTimeStamp: CMTime(value: Int64(DispatchTime.now().uptimeNanoseconds), timescale: 1_000_000_000),
      decodeTimeStamp: CMTime.invalid
    )
    var sample: CMSampleBuffer?
    let sampleStatus = CMSampleBufferCreateReady(
      allocator: kCFAllocatorDefault,
      dataBuffer: block,
      formatDescription: format,
      sampleCount: 1,
      sampleTimingEntryCount: 1,
      sampleTimingArray: &timing,
      sampleSizeEntryCount: 1,
      sampleSizeArray: [avcc.count],
      sampleBufferOut: &sample
    )
    guard sampleStatus == noErr, let sample, let session else { throw AvcError.decodeFailed }
    var flags = VTDecodeInfoFlags()
    let decodeStatus = VTDecompressionSessionDecodeFrame(
      session,
      sampleBuffer: sample,
      flags: [._EnableAsynchronousDecompression],
      frameRefcon: nil,
      infoFlagsOut: &flags
    )
    guard decodeStatus == noErr else { throw AvcError.decodeFailed }
  }

  private func createDecoder(width: Int, height: Int, sps: [UInt8], pps: [UInt8]) throws {
    if let session { VTDecompressionSessionInvalidate(session) }
    session = nil
    format = nil
    var description: CMVideoFormatDescription?
    let parameterSets: [UnsafePointer<UInt8>] = [
      sps.withUnsafeBufferPointer { $0.baseAddress! },
      pps.withUnsafeBufferPointer { $0.baseAddress! },
    ]
    let sizes = [sps.count, pps.count]
    let status = parameterSets.withUnsafeBufferPointer { pointers in
      sizes.withUnsafeBufferPointer { lengths in
        CMVideoFormatDescriptionCreateFromH264ParameterSets(
          allocator: kCFAllocatorDefault,
          parameterSetCount: 2,
          parameterSetPointers: pointers.baseAddress!,
          parameterSetSizes: lengths.baseAddress!,
          nalUnitHeaderLength: 4,
          formatDescriptionOut: &description
        )
      }
    }
    guard status == noErr, let description else { throw AvcError.decodeFailed }
    var callback = VTDecompressionOutputCallbackRecord(
      decompressionOutputCallback: avcOutputCallback,
      decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
    )
    var created: VTDecompressionSession?
    let decoderStatus = VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      formatDescription: description,
      decoderSpecification: nil,
      imageBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferIOSurfacePropertiesKey: [:],
      ] as CFDictionary,
      outputCallback: &callback,
      decompressionSessionOut: &created
    )
    guard decoderStatus == noErr, let created else { throw AvcError.decodeFailed }
    format = description
    session = created
    self.width = width
    self.height = height
  }

  fileprivate func receive(_ buffer: CVPixelBuffer) {
    pixelBuffer = buffer
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.closed else { return }
      self.registry.textureFrameAvailable(self.id)
      self.channel.invokeMethod("rendered", arguments: self.id)
    }
  }

  private func parseAnnexB(_ bytes: [UInt8]) -> [[UInt8]] {
    var starts: [Int] = []
    var index = 0
    while index + 3 < bytes.count {
      if bytes[index] == 0 && bytes[index + 1] == 0 && bytes[index + 2] == 1 {
        starts.append(index); index += 3
      } else if index + 4 < bytes.count && bytes[index] == 0 && bytes[index + 1] == 0 && bytes[index + 2] == 0 && bytes[index + 3] == 1 {
        starts.append(index); index += 4
      } else { index += 1 }
    }
    guard !starts.isEmpty else { return [] }
    return starts.enumerated().compactMap { offset, start in
      let prefix = bytes[start + 2] == 1 ? 3 : 4
      let end = offset + 1 < starts.count ? starts[offset + 1] : bytes.count
      let nal = Array(bytes[(start + prefix)..<end])
      return nal.isEmpty ? nil : nal
    }
  }
}

private enum AvcError: Error { case invalidPacket, decodeFailed }

private let avcOutputCallback: VTDecompressionOutputCallback = { refcon, _, status, _, imageBuffer, _, _ in
  guard status == noErr, let refcon, let imageBuffer else { return }
  let texture = Unmanaged<AvcTextureIOS>.fromOpaque(refcon).takeUnretainedValue()
  texture.receive(imageBuffer)
}

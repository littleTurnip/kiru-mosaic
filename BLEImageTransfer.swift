import CoreBluetooth
import Foundation

/// Owns PixelCam image-stage framing and byte reassembly, independent of UI/game state.
final class BLEImageTransfer {
  enum AppendResult {
    case accepted(byteCount: Int, expectedByteCount: Int)
    case outOfOrder
    case exceedsDeclaredLength
    case noActiveStage
  }

  private(set) var receiveBuffer = Data()
  private(set) var expectedByteCount: Int?
  private var expectedSequence: UInt16 = 0
  private var outgoingPackets: [Data] = []
  private var outgoingIndex = 0
  private(set) var outgoingStage = 0
  private(set) var outgoingStageCount = 1
  private(set) var awaitingAcknowledgement = false
  private var acknowledgementTimer: Timer?

  var outgoingPacketCount: Int { outgoingPackets.count }
  var outgoingProgress: Double {
    guard !outgoingPackets.isEmpty else { return 0 }
    return Double(outgoingIndex) / Double(outgoingPackets.count)
  }

  func beginOutgoing(_ packets: [Data], stage: Int, stageCount: Int) {
    outgoingPackets = packets
    outgoingIndex = 0
    outgoingStage = stage
    outgoingStageCount = stageCount
    awaitingAcknowledgement = true
  }

  func nextOutgoingPacket() -> Data? {
    guard outgoingIndex < outgoingPackets.count else { return nil }
    return outgoingPackets[outgoingIndex]
  }

  func advanceOutgoing() {
    guard outgoingIndex < outgoingPackets.count else { return }
    outgoingIndex += 1
  }

  func startAcknowledgementTimeout(_ onTimeout: @escaping () -> Void) {
    guard acknowledgementTimer == nil, awaitingAcknowledgement else { return }
    acknowledgementTimer = Timer.scheduledTimer(withTimeInterval: PixelCamProtocol.ackTimeout, repeats: false) { [weak self] _ in
      guard let self else { return }
      self.acknowledgementTimer = nil
      self.awaitingAcknowledgement = false
      onTimeout()
    }
  }

  func acknowledge(stage: Int) -> Bool {
    guard awaitingAcknowledgement, stage == outgoingStage else { return false }
    acknowledgementTimer?.invalidate()
    acknowledgementTimer = nil
    awaitingAcknowledgement = false
    return true
  }

  func rejectAcknowledgement() {
    acknowledgementTimer?.invalidate()
    acknowledgementTimer = nil
    awaitingAcknowledgement = false
  }

  func packets(
    for payload: Data,
    stage: Int,
    stageCount: Int,
    columns: Int,
    rows: Int,
    aspect: CGFloat,
    direction: Direction,
    maximumPacketLength: Int
  ) -> [Data]? {
    let chunkSize = maximumPacketLength
    guard chunkSize > 0 else { return nil }
    var packets: [Data] = [PixelCamProtocol.StageHeader(
      payloadLength: payload.count, stage: stage, stageCount: stageCount,
      columns: columns, rows: rows, aspect: Float(aspect)
    ).encoded(reverse: direction == .reverse)]
    var offset = 0
    var sequence: UInt16 = 0
    while offset < payload.count {
      let end = min(offset + chunkSize, payload.count)
      var packet = Data()
      switch direction {
      case .forward:
        packet.append(le: sequence)
      case .reverse:
        packet.append(PixelCamProtocol.Event.stageData)
        packet.append(le: sequence)
      }
      packet.append(payload.subdata(in: offset..<end))
      packets.append(packet)
      offset = end
      sequence &+= 1
    }
    let checksum = Checksum.crc8(payload)
    switch direction {
    case .forward:
      var end = Data()
      end.append(le: PixelCamProtocol.Command.end)
      end.append(checksum)
      packets.append(end)
    case .reverse:
      packets.append(Data([PixelCamProtocol.Event.stageEnd, checksum]))
    }
    return packets
  }

  func begin(_ header: PixelCamProtocol.StageHeader) {
    reset()
    expectedByteCount = header.payloadLength
  }

  func append(sequence: UInt16, payload: Data) -> AppendResult {
    guard let expectedByteCount else { return .noActiveStage }
    guard sequence == expectedSequence else { return .outOfOrder }
    guard receiveBuffer.count + payload.count <= expectedByteCount else { return .exceedsDeclaredLength }
    receiveBuffer.append(payload)
    expectedSequence &+= 1
    return .accepted(byteCount: receiveBuffer.count, expectedByteCount: expectedByteCount)
  }

  func finish(checksum: UInt8) -> Data? {
    guard let expectedByteCount, receiveBuffer.count == expectedByteCount,
      Checksum.crc8(receiveBuffer) == checksum
    else { return nil }
    return receiveBuffer
  }

  func reset() {
    receiveBuffer.removeAll(keepingCapacity: true)
    expectedSequence = 0
    expectedByteCount = nil
    outgoingPackets.removeAll(keepingCapacity: true)
    outgoingIndex = 0
    rejectAcknowledgement()
  }

  enum Direction { case forward, reverse }
}

import Foundation

/// Decodes and builds PixelCam session messages. Game/UI state stays in BLEManager.
final class PixelCamSession {
  private(set) var isVerified = false
  private(set) var isGameSender = false
  private(set) var isCameraPeer = false
  private(set) var isNegotiated = false
  private(set) var didSendHello = false

  func reset() {
    isVerified = false
    isGameSender = false
    isCameraPeer = false
    isNegotiated = false
    didSendHello = false
  }

  func acceptReceiver(cameraMode: Bool) {
    isVerified = true
    isGameSender = cameraMode
    isNegotiated = true
  }

  func acceptPeer() {
    isVerified = true
    isGameSender = true
  }

  func negotiate(cameraPeer: Bool) {
    isCameraPeer = cameraPeer
    isGameSender = !cameraPeer
    isNegotiated = true
  }

  func markVerified() { isVerified = true }
  func markHelloSent() { didSendHello = true }
  func toggleRoles() { isGameSender.toggle() }

  struct WriteEnvelope {
    let command: UInt16
    let packet: Data
  }

  enum Event {
    case heartbeat
    case disconnected
    case accepted(name: String?)
    case answer(String)
    case clear
    case stageAck(UInt8?)
    case invalidStage
    case swapRoles
    case result(Bool?)
    case concede
    case stageHeader(Data)
    case stageData(Data)
    case stageEnd(UInt8?)
    case capabilities(camera: Bool?)
    case unknown(UInt8)
  }

  func decodeWrite(_ packet: Data) -> WriteEnvelope? {
    guard packet.count >= 2, let command = packet.read(le: UInt16.self, at: 0) else { return nil }
    return WriteEnvelope(command: command, packet: packet)
  }

  func decodeEvent(_ data: Data) -> Event? {
    guard let signal = data.first else { return nil }
    switch signal {
    case PixelCamProtocol.Event.heartbeat: return .heartbeat
    case PixelCamProtocol.Event.disconnected: return .disconnected
    case PixelCamProtocol.Event.accepted:
      let name = String(data: data.dropFirst(), encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 }
      return .accepted(name: name)
    case PixelCamProtocol.Event.answer:
      return .answer(String(data: data.dropFirst(), encoding: .utf8) ?? "")
    case PixelCamProtocol.Event.clear: return .clear
    case PixelCamProtocol.Event.stageAck:
      return .stageAck(data.count == 2 ? data[1] : nil)
    case PixelCamProtocol.Event.invalidStage: return .invalidStage
    case PixelCamProtocol.Event.swapRoles: return .swapRoles
    case PixelCamProtocol.Event.result:
      return .result(data.count == 2 && data[1] <= 1 ? data[1] == 1 : nil)
    case PixelCamProtocol.Event.concede: return .concede
    case PixelCamProtocol.Event.stageHeader: return .stageHeader(data)
    case PixelCamProtocol.Event.stageData: return .stageData(Data(data.dropFirst()))
    case PixelCamProtocol.Event.stageEnd:
      return .stageEnd(data.count == 2 ? data[1] : nil)
    case PixelCamProtocol.Event.capabilities:
      return .capabilities(camera: PixelCamProtocol.decodeCameraCapability(data))
    default: return .unknown(signal)
    }
  }

  func command(_ code: UInt16, payload: Data = Data()) -> Data {
    var packet = Data()
    packet.append(le: code)
    packet.append(payload)
    return packet
  }

  func event(_ code: UInt8, payload: Data = Data()) -> Data {
    var packet = Data([code])
    packet.append(payload)
    return packet
  }

  func hello(name: Data) -> Data { command(PixelCamProtocol.Command.hello, payload: name) }

  func accepted(name: Data) -> Data { event(PixelCamProtocol.Event.accepted, payload: name) }

  func capabilityPacket(camera: Bool) -> Data {
    PixelCamProtocol.capabilityPacket(camera: camera)
  }
}

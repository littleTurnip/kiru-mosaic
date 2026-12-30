import Combine
import CoreBluetooth
import Foundation
import UIKit

struct DiscoveredDevice: Identifiable {
  let id: UUID
  let peripheral: CBPeripheral
  var name: String
  var rssi: Int
  var canMatch: Bool
}

final class BLEManager: NSObject, ObservableObject {
  static let serviceID = PixelCamProtocol.serviceID
  static let transferID = PixelCamProtocol.transferID
  static let responseID = PixelCamProtocol.responseID

  @Published var state: CBManagerState = .unknown
  @Published var devices: [UUID: DiscoveredDevice] = [:]
  @Published var connected: CBPeripheral?
  @Published var connectedDeviceName: String?
  @Published var pendingSenderName: String?
  @Published var isPeerVerified = false
  @Published var isGameSender = false
  @Published var isCameraMode = false
  @Published var peerIsCamera = false
  @Published var protocolNegotiated = false
  @Published var cameraCaptureSerial = 0
  @Published var characteristics: [CBCharacteristic] = []
  @Published var log: [String] = []
  @Published var receivedOriginal: UIImage?
  @Published var originalReceiveProgress = 0.0
  @Published var originalSendProgress = 0.0
  @Published var transferFailure: String?
  private var originalToSend = Data()
  private var originalReceived = Data()
  private var originalTotal = 0
  private var pendingNotifications: [(Data, CBCentral)] = []
  @Published var receivedImage: UIImage?
  @Published var receivedStage = 0
  @Published var receivedStageCount = 1
  @Published var latestAnswer: String?
  @Published var opponentConceded = false
  @Published var receivedGameOutcome: Bool?
  @Published var didSendGameOutcome = false
  @Published var transferProgress = 0.0
  @Published var completedStageSerial = 0
  @Published var clearedImageSerial = 0
  @Published var sentGrid: UIImage?
  @Published var sentAspectRatio: CGFloat = 1
  @Published var receivedAspectRatio: CGFloat = 1
  @Published var isTransferring = false
  @Published var isAdvertising = false
  @Published var isScanning = false

  private var centralTransport: BLECentralTransport!
  private var peripheralTransport: BLEPeripheralTransport!
  private var transferCharacteristic: CBMutableCharacteristic {
    peripheralTransport.transferCharacteristic!
  }
  private var responseCharacteristic: CBMutableCharacteristic {
    peripheralTransport.responseCharacteristic!
  }
  private var activeCentral: CBCentral?
  private var pendingCentral: CBCentral?
  private var heartbeatTimer: Timer?
  private var lastHeartbeat = Date.distantPast
  private var awaitingImageWriteResponse = false
  private let imageTransfer = BLEImageTransfer()
  private let session = PixelCamSession()
  private var previewedStage = false
  private var incomingStage = 0
  private var incomingStageCount = 1
  private var incomingPixelSize = CGSize.zero
  private var lastLoggedProgress = 0
  private var outgoingPeripheral: CBPeripheral?
  private var outgoingCharacteristic: CBCharacteristic?
  private var sendingReverseTransfer = false

  override init() {
    super.init()
    centralTransport = BLECentralTransport(delegate: self)
    peripheralTransport = BLEPeripheralTransport(delegate: self)
  }

  private static let logTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    return formatter
  }()

  private func appendLog(_ message: String) {
    log.append("\(Self.logTimeFormatter.string(from: Date()))  \(message)")
    if log.count > 300 { log.removeFirst(log.count - 300) }
  }

  private func syncSessionState() {
    isPeerVerified = session.isVerified
    isGameSender = session.isGameSender
    peerIsCamera = session.isCameraPeer
    protocolNegotiated = session.isNegotiated
  }

  private var detailedDeviceNameData: Data {
    Data(UIDevice.current.name.prefix(32).utf8)
  }

  private func logProgressIfNeeded(direction: String) {
    let percent = Int(transferProgress * 100)
    let milestone = percent / 25 * 25
    if milestone >= lastLoggedProgress + 25 && milestone < 100 {
      lastLoggedProgress = milestone
      let progress = (Double(milestone) / 100).formatted(.percent.precision(.fractionLength(0)))
      appendLog(String(localized: "Image \(direction) progress: \(progress)"))
    }
  }

  func startScan() {
    guard centralTransport.state == .poweredOn else { return }
    devices.removeAll()
    isScanning = true
    appendLog(String(localized: "Searching for nearby receivers"))
    centralTransport.scan()
  }
  func stopScan() {
    centralTransport.stopScan()
    isScanning = false
  }
  func clearLog() { log.removeAll() }
  func connect(_ device: DiscoveredDevice) {
    guard device.canMatch else { return }
    stopScan()
    appendLog(String(localized: "Connecting to \(device.name)"))
    centralTransport.connect(device.peripheral)
  }
  func disconnect() {
    if let connected { centralTransport.cancelConnection(to: connected) }
  }

  func confirmSender(accept: Bool) {
    guard let pendingCentral else { return }
    if accept {
      clearImages(notifyPeer: false)
      activeCentral = pendingCentral
      connectedDeviceName = pendingSenderName
      session.acceptReceiver(cameraMode: isCameraMode)
      syncSessionState()
      lastHeartbeat = Date()
      startHeartbeat()
      notify(session.accepted(name: detailedDeviceNameData), central: pendingCentral)
      notify(session.capabilityPacket(camera: isCameraMode), central: pendingCentral)
      appendLog(String(localized: "PixelCam/1 → CAPABILITIES: \(isCameraMode ? String(localized: "Camera") : String(localized: "Photo Library")) mode; RGB stages, image chunks, answers, and results"))
      appendLog(String(localized: "Accepted sender: \(pendingSenderName ?? String(localized: "Device")). Notifying peer."))
    } else {
      _ = peripheralTransport.updateValue(
        session.event(PixelCamProtocol.Event.disconnected),
        for: responseCharacteristic,
        onSubscribedCentrals: [pendingCentral]
      )
      appendLog(String(localized: "Rejected sender: \(pendingSenderName ?? String(localized: "Device"))"))
    }
    self.pendingCentral = nil
    pendingSenderName = nil
  }

  func disconnectReceiver() {
    if let activeCentral {
      _ = peripheralTransport.updateValue(
        session.event(PixelCamProtocol.Event.disconnected),
        for: responseCharacteristic,
        onSubscribedCentrals: [activeCentral]
      )
    }
    clearReceiverConnection()
  }

  var canSendGameData: Bool {
    guard isPeerVerified, protocolNegotiated else { return false }
    if connected != nil { return characteristics.contains { $0.uuid == Self.transferID } }
    return activeCentral != nil
  }

  func setCameraMode(_ enabled: Bool) {
    guard !isPeerVerified, connected == nil else { return }
    isCameraMode = enabled
    peripheralTransport.stopAdvertising()
    isAdvertising = false
    if peripheralTransport.state == .poweredOn {
      peripheralTransport.startAdvertising(
        service: Self.serviceID,
        localName: enabled ? "Kiru Pixel Camera" : String(localized: "Kiru Pixel Receiver")
      )
    }
    appendLog(enabled ? String(localized: "PixelCam/1: Camera mode; waiting for a sender") : String(localized: "Returned to standard mode"))
  }

  func requestCameraCapture() {
    guard peerIsCamera, isPeerVerified, !isTransferring,
      let connected, let transfer = characteristics.first(where: { $0.uuid == Self.transferID })
    else { return }
    let packet = session.command(PixelCamProtocol.Command.capture, payload: Data([1]))
    centralTransport.write(packet, to: transfer, on: connected, type: .withResponse)
    appendLog(String(localized: "PixelCam/1 → CAPTURE: Request a photo"))
  }

  func swapGameRoles() {
    guard isPeerVerified else { return }
    if let connected, let transfer = characteristics.first(where: { $0.uuid == Self.transferID }) {
      let packet = session.command(PixelCamProtocol.Command.swapRoles)
      centralTransport.write(packet, to: transfer, on: connected, type: .withResponse)
    } else if let activeCentral {
      notify(session.event(PixelCamProtocol.Event.swapRoles), central: activeCentral)
    } else {
      return
    }
    session.toggleRoles()
    syncSessionState()
    clearImages(notifyPeer: false)
    appendLog(isGameSender ? String(localized: "Switched to sender") : String(localized: "Switched to receiver"))
  }

  private func clearReceiverConnection() {
    pendingNotifications.removeAll()
    heartbeatTimer?.invalidate()
    heartbeatTimer = nil
    activeCentral = nil
    pendingCentral = nil
    pendingSenderName = nil
    connectedDeviceName = nil
    session.reset()
    syncSessionState()
    isTransferring = false
    resetReceive()
  }

  private func startHeartbeat() {
    heartbeatTimer?.invalidate()
    lastHeartbeat = Date()
    heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
      guard let self, self.activeCentral != nil else { return }
      if Date().timeIntervalSince(self.lastHeartbeat) > 10 {
        self.appendLog(String(localized: "Receiver disconnected"))
        self.clearReceiverConnection()
        return
      }
      _ = self.peripheralTransport.updateValue(
        session.event(PixelCamProtocol.Event.heartbeat),
        for: self.responseCharacteristic,
        onSubscribedCentrals: [self.activeCentral!]
      )
    }
  }

  func startAdvertising() {
    guard peripheralTransport.state == .poweredOn else { return }
    peripheralTransport.install(
      serviceID: Self.serviceID,
      transferID: Self.transferID,
      responseID: Self.responseID
    )
  }

  @discardableResult
  func prepareOriginal(_ data: Data) -> Bool {
    guard !data.isEmpty, data.count <= PixelCamProtocol.maxOriginalSize else {
      appendLog(String(localized: "Image exceeds 16 MB. Choose a smaller image."))
      return false
    }
    originalToSend = data
    transferFailure = nil
    originalSendProgress = 0
    latestAnswer = nil
    opponentConceded = false
    didSendGameOutcome = false
    receivedGameOutcome = nil
    return true
  }

  private func notify(_ data: Data, central: CBCentral) {
    pendingNotifications.append((data, central))
    flushNotifications()
  }

  private func flushNotifications() {
    while let item = pendingNotifications.first {
      guard
        peripheralTransport.updateValue(
          item.0,
          for: responseCharacteristic,
          onSubscribedCentrals: [item.1]
        )
      else { return }
      pendingNotifications.removeFirst()
    }
    if sendingReverseTransfer {
      sendingReverseTransfer = false
      startStageAckTimeout()
    }
  }

  func sendImage(_ image: UIImage) {
    sendMosaicStage(image, stage: 0, stageCount: 1, gridColumns: 1, gridRows: 1)
  }

  func sendMosaicSource(_ image: UIImage) {
    sendMosaicStage(image, stage: 0, stageCount: 1, gridColumns: 1, gridRows: 1)
  }

  func sendMosaicStage(
    _ image: UIImage,
    stage: Int,
    stageCount: Int,
    gridColumns: Int,
    gridRows: Int
  ) {
    guard stageCount > 0, stageCount <= 255, stage >= 0, stage < stageCount,
      !originalToSend.isEmpty, isGameSender, canSendGameData, !opponentConceded, !didSendGameOutcome
    else {
      appendLog(String(localized: "Cannot send mosaic: Pairing is not confirmed"))
      return
    }
    guard let sourceCG = image.cgImage else {
      appendLog(String(localized: "Could not create mosaic"))
      return
    }
    let width = max(1, gridColumns)
    let height = max(1, gridRows)
    var rgba = Data(count: width * height * 4)
    let rendered = rgba.withUnsafeMutableBytes { bytes -> Bool in
      guard let base = bytes.baseAddress,
        let context = CGContext(
          data: base,
          width: width,
          height: height,
          bitsPerComponent: 8,
          bytesPerRow: width * 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
      else { return false }
      context.interpolationQuality = .high
      context.draw(sourceCG, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard rendered else {
      appendLog(String(localized: "Could not create mosaic"))
      return
    }
    var rgb = Data(count: width * height * 3)
    rgba.withUnsafeBytes { source in
      rgb.withUnsafeMutableBytes { destination in
        guard let src = source.bindMemory(to: UInt8.self).baseAddress,
          let dst = destination.bindMemory(to: UInt8.self).baseAddress
        else { return }
        for pixel in 0..<(width * height) {
          dst[pixel * 3] = src[pixel * 4]
          dst[pixel * 3 + 1] = src[pixel * 4 + 1]
          dst[pixel * 3 + 2] = src[pixel * 4 + 2]
        }
      }
    }
    sentGrid = imageFromRGB(rgb, size: CGSize(width: width, height: height))
    let blockRatio: UInt8 = stage.isMultiple(of: 2) ? 1 : 2
    sentAspectRatio = image.size.width / image.size.height
    let start = originalToSend.count * stage / stageCount
    let end = originalToSend.count * (stage + 1) / stageCount
    // The source canvas ratio is part of every logical stage. The receiver can
    // render the preview with the original composition before the RGB grid ends.
    let payload = PixelCamProtocol.StagePayload.encode(
      aspect: Float(sentAspectRatio),
      splitRatio: blockRatio,
      columns: width,
      rows: height,
      rgb: rgb,
      originalTotal: originalToSend.count,
      offset: start,
      chunk: originalToSend.subdata(in: start..<end)
    )
    if let peripheral = connected,
      let characteristic = characteristics.first(where: { $0.uuid == Self.transferID })
    {
      sendTransfer(
        payload,
        stage: stage,
        stageCount: stageCount,
        pixelWidth: width,
        pixelHeight: height,
        aspectRatio: sentAspectRatio,
        peripheral: peripheral,
        characteristic: characteristic
      )
    } else {
      sendReverseTransfer(
        payload,
        stage: stage,
        stageCount: stageCount,
        pixelWidth: width,
        pixelHeight: height,
        aspectRatio: sentAspectRatio
      )
    }
  }

  private func sendTransfer(
    _ data: Data,
    stage: Int,
    stageCount: Int,
    pixelWidth: Int,
    pixelHeight: Int,
    aspectRatio: CGFloat,
    peripheral: CBPeripheral,
    characteristic: CBCharacteristic
  ) {
    let writeType: CBCharacteristicWriteType =
      characteristic.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
    let chunkSize = min(512, peripheral.maximumWriteValueLength(for: writeType)) - 2
    guard chunkSize >= 15 else {
      appendLog(String(localized: "Bluetooth write length is too small"))
      return
    }
    guard Int(ceil(Double(data.count) / Double(chunkSize))) < Int(PixelCamProtocol.Command.clear)
    else {
      appendLog(String(localized: "Too many mosaic packets"))
      return
    }
    guard
      let packets = imageTransfer.packets(
        for: data,
        stage: stage,
        stageCount: stageCount,
        columns: pixelWidth,
        rows: pixelHeight,
        aspect: aspectRatio,
        direction: .forward,
        maximumPacketLength: chunkSize
      ), packets.count - 2 < Int(PixelCamProtocol.Command.clear)
    else {
      appendLog(String(localized: "Too many mosaic packets"))
      return
    }
    imageTransfer.beginOutgoing(packets, stage: stage, stageCount: stageCount)
    outgoingPeripheral = peripheral
    outgoingCharacteristic = characteristic
    isTransferring = true
    transferProgress = 0
    lastLoggedProgress = 0
    appendLog(
      String(localized: "Sending mosaic stage \(stage + 1)/\(stageCount), \(pixelWidth) × \(pixelHeight), \(data.count) bytes")
    )
    pumpPackets()
  }

  private func sendReverseTransfer(
    _ data: Data,
    stage: Int,
    stageCount: Int,
    pixelWidth: Int,
    pixelHeight: Int,
    aspectRatio: CGFloat
  ) {
    guard let central = activeCentral else { return }
    let chunkSize = central.maximumUpdateValueLength - 3
    guard chunkSize >= 16,
      Int(ceil(Double(data.count) / Double(chunkSize))) < Int(PixelCamProtocol.Command.concede)
    else {
      transferFailure = String(localized: "Bluetooth notification length is too small to send mosaic")
      return
    }
    guard
      let packets = imageTransfer.packets(
        for: data,
        stage: stage,
        stageCount: stageCount,
        columns: pixelWidth,
        rows: pixelHeight,
        aspect: aspectRatio,
        direction: .reverse,
        maximumPacketLength: chunkSize
      ), packets.count - 2 < Int(PixelCamProtocol.Command.concede)
    else {
      transferFailure = String(localized: "Too many mosaic packets")
      return
    }
    imageTransfer.beginOutgoing(packets, stage: stage, stageCount: stageCount)
    pendingNotifications.append(contentsOf: packets.map { ($0, central) })
    sendingReverseTransfer = true
    isTransferring = true
    transferProgress = 0
    lastLoggedProgress = 0
    appendLog(String(localized: "Sending reverse-transfer stage \(stage + 1)/\(stageCount), \(data.count) bytes over the existing connection"))
    flushNotifications()
  }

  private func startStageAckTimeout() {
    imageTransfer.startAcknowledgementTimeout { [weak self] in
      guard let self else { return }
      self.isTransferring = false
      self.transferFailure = String(localized: "Acknowledgment timed out. Select the photo again.")
      self.appendLog(String(localized: "Acknowledgment timed out. Reveal paused."))
    }
  }

  private func pumpPackets() {
    guard isTransferring, let peripheral = outgoingPeripheral,
      let characteristic = outgoingCharacteristic
    else { return }
    let writeType: CBCharacteristicWriteType =
      characteristic.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
    // Drain a bounded burst while CoreBluetooth has capacity, rather than scheduling
    // one main-queue task per packet. Yield between bursts for UI and control traffic.
    if writeType == .withResponse && awaitingImageWriteResponse { return }
    for _ in 0..<16 {
      guard let packet = imageTransfer.nextOutgoingPacket() else {
        transferProgress = 1
        startStageAckTimeout()
        return
      }
      if writeType == .withoutResponse && !peripheral.canSendWriteWithoutResponse { return }
      awaitingImageWriteResponse = writeType == .withResponse
      centralTransport.write(packet, to: characteristic, on: peripheral, type: writeType)
      if writeType == .withResponse { return }
      imageTransfer.advanceOutgoing()
    }
    transferProgress = imageTransfer.outgoingProgress
    logProgressIfNeeded(direction: String(localized: "Sending"))
    DispatchQueue.main.async { [weak self] in self?.pumpPackets() }
  }

  func sendAnswer(_ answer: String) {
    let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.utf8.count <= 128, isPeerVerified, !isGameSender else {
      appendLog(String(localized: "Answer not sent: Pairing is unconfirmed, or text is empty or too long"))
      return
    }
    let encoded = text.data(using: .utf8) ?? Data()
    if let connected, let transfer = characteristics.first(where: { $0.uuid == Self.transferID }) {
      let payload = session.command(PixelCamProtocol.Command.answer, payload: encoded)
      centralTransport.write(payload, to: transfer, on: connected, type: .withResponse)
    } else if let activeCentral {
      let payload = session.event(PixelCamProtocol.Event.answer, payload: encoded)
      guard
        peripheralTransport.updateValue(
          payload,
          for: responseCharacteristic,
          onSubscribedCentrals: [activeCentral]
        )
      else {
        appendLog(String(localized: "Answer queue is unavailable. Try again."))
        return
      }
    } else {
      appendLog(String(localized: "Answer not sent: Pairing is unconfirmed, or text is empty or too long"))
      return
    }
    appendLog(String(localized: "Answer sent to the sender"))
  }

  func finishGame(playerWon: Bool) {
    guard !didSendGameOutcome, isPeerVerified, isGameSender else { return }
    if let connected, let transfer = characteristics.first(where: { $0.uuid == Self.transferID }) {
      let packet = session.command(
        PixelCamProtocol.Command.result,
        payload: Data([playerWon ? 1 : 0])
      )
      centralTransport.write(packet, to: transfer, on: connected, type: .withResponse)
    } else if let activeCentral {
      guard
        peripheralTransport.updateValue(
          session.event(PixelCamProtocol.Event.result, payload: Data([playerWon ? 1 : 0])),
          for: responseCharacteristic,
          onSubscribedCentrals: [activeCentral]
        )
      else { return }
    } else {
      return
    }
    didSendGameOutcome = true
    appendLog(playerWon ? String(localized: "Receiver marked as won") : String(localized: "Receiver marked as lost"))
  }

  /// Stops the current round without clearing its last displayed frame or pairing.
  private func stopRoundTransfer() {
    isTransferring = false
    imageTransfer.reset()
    pendingNotifications.removeAll()
    sendingReverseTransfer = false
    awaitingImageWriteResponse = false
    outgoingPeripheral = nil
    outgoingCharacteristic = nil
  }

  func concedeGame() {
    guard !isGameSender, isPeerVerified, receivedGameOutcome == nil else { return }
    if let connected, let transfer = characteristics.first(where: { $0.uuid == Self.transferID }) {
      let packet = session.command(PixelCamProtocol.Command.concede)
      centralTransport.write(packet, to: transfer, on: connected, type: .withResponse)
    } else if let activeCentral {
      guard
        peripheralTransport.updateValue(
          session.event(PixelCamProtocol.Event.concede),
          for: responseCharacteristic,
          onSubscribedCentrals: [activeCentral]
        )
      else { return }
    } else {
      return
    }
    stopRoundTransfer()
    receivedGameOutcome = false
    didSendGameOutcome = true
    appendLog(String(localized: "Receiver conceded"))
  }

  func clearImages(notifyPeer: Bool = true) {
    guard !isTransferring else { return }
    if notifyPeer {
      if let connected, let transfer = characteristics.first(where: { $0.uuid == Self.transferID })
      {
        let packet = session.command(PixelCamProtocol.Command.clear)
        centralTransport.write(packet, to: transfer, on: connected, type: .withResponse)
      } else if let activeCentral {
        _ = peripheralTransport.updateValue(
          session.event(PixelCamProtocol.Event.clear),
          for: responseCharacteristic,
          onSubscribedCentrals: [activeCentral]
        )
      }
    }
    imageTransfer.rejectAcknowledgement()
    originalToSend.removeAll()
    originalReceived.removeAll()
    originalTotal = 0
    receivedOriginal = nil
    originalReceiveProgress = 0
    originalSendProgress = 0
    transferFailure = nil
    receivedImage = nil
    sentGrid = nil
    latestAnswer = nil
    opponentConceded = false
    receivedGameOutcome = nil
    didSendGameOutcome = false
    receivedStage = 0
    resetReceive()
    clearedImageSerial += 1
    appendLog(String(localized: "Session image cleared"))
  }

  private func resetReceive() {
    imageTransfer.reset()
    previewedStage = false
  }

  private func beginReverseTransfer(_ packet: Data) {
    guard let header = PixelCamProtocol.StageHeader.decode(packet, reverse: true) else {
      appendLog(String(localized: "Invalid reverse-transfer stage header"))
      return
    }
    guard receivedGameOutcome == nil || header.stage == 0 else { return }
    resetReceive()
    imageTransfer.begin(header)
    incomingStage = header.stage
    incomingStageCount = header.stageCount
    incomingPixelSize = CGSize(width: header.columns, height: header.rows)
    receivedAspectRatio = CGFloat(header.aspect)
    if incomingStage == 0 {
      originalReceived.removeAll()
      originalTotal = 0
      receivedOriginal = nil
      receivedGameOutcome = nil
    }
    isTransferring = true
    transferProgress = 0
    lastLoggedProgress = 0
    appendLog(String(localized: "Receiving reverse-transfer stage \(incomingStage + 1)/\(incomingStageCount)"))
  }

  private func receive(_ packet: Data) {
    guard let envelope = session.decodeWrite(packet) else { return }
    let sequence = envelope.command
    if receivedGameOutcome != nil || opponentConceded {
      if sequence == PixelCamProtocol.Command.stageHeader,
         let header = PixelCamProtocol.StageHeader.decode(packet, reverse: false), header.stage == 0 {
        receivedGameOutcome = nil
      } else if sequence < PixelCamProtocol.Command.capture
          || sequence == PixelCamProtocol.Command.end || sequence == PixelCamProtocol.Command.stageHeader {
        return
      }
    }
    if sequence == PixelCamProtocol.Command.capture {
      guard isCameraMode, isGameSender, !isTransferring,
        packet.count == 3, packet[2] == 1
      else { return }
      cameraCaptureSerial += 1
      appendLog(String(localized: "PixelCam/1 ← CAPTURE: Open the camera and wait for confirmation"))
      return
    }
    if sequence == PixelCamProtocol.Command.swapRoles {
      guard isPeerVerified else { return }
      session.toggleRoles()
      syncSessionState()
      clearImages(notifyPeer: false)
      appendLog(isGameSender ? String(localized: "Switched to sender") : String(localized: "Switched to receiver"))
      return
    }
    if sequence == PixelCamProtocol.Command.answer {
      let answer = String(data: packet.dropFirst(2), encoding: .utf8) ?? ""
      latestAnswer = answer
      appendLog(String(localized: "Answer received: \(answer)"))
      return
    }
    if sequence == PixelCamProtocol.Command.stageAck {
      guard packet.count == 3, imageTransfer.acknowledge(stage: Int(packet[2])) else { return }
      isTransferring = false
      originalSendProgress =
        Double(imageTransfer.outgoingStage + 1) / Double(imageTransfer.outgoingStageCount)
      appendLog(String(localized: "Peer acknowledged stage \(imageTransfer.outgoingStage + 1)"))
      completedStageSerial += 1
      return
    }
    if sequence == PixelCamProtocol.Command.concede {
      stopRoundTransfer()
      opponentConceded = true
      didSendGameOutcome = true
      appendLog(String(localized: "Receiver conceded"))
      return
    }
    if sequence == PixelCamProtocol.Command.result {
      guard packet.count == 3, packet[2] <= 1 else { return }
      receivedGameOutcome = packet[2] == 1
      appendLog(receivedGameOutcome == true ? String(localized: "Session complete: Receiver won") : String(localized: "Session complete: Receiver did not guess correctly"))
      return
    }
    if sequence == PixelCamProtocol.Command.clear {
      clearImages(notifyPeer: false)
      return
    }
    if sequence == PixelCamProtocol.Command.hello {
      let nameData = packet.dropFirst(2)
      let name = String(data: nameData, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters)
      if let name, !name.isEmpty, connectedDeviceName == nil {
        pendingSenderName = name
        appendLog(String(localized: "Pairing request from \(name)"))
      }
      return
    }
    if sequence == PixelCamProtocol.Command.heartbeat {
      session.markVerified()
      syncSessionState()
      lastHeartbeat = Date()
      return
    }
    if sequence == PixelCamProtocol.Command.stageHeader {
      guard let header = PixelCamProtocol.StageHeader.decode(packet, reverse: false) else {
        appendLog(String(localized: "Invalid image header"))
        resetReceive()
        return
      }
      resetReceive()
      imageTransfer.begin(header)
      incomingStage = header.stage
      if incomingStage == 0 {
        receivedOriginal = nil
        originalReceiveProgress = 0
        receivedGameOutcome = nil
      }
      incomingStageCount = header.stageCount
      incomingPixelSize = CGSize(width: header.columns, height: header.rows)
      receivedAspectRatio = CGFloat(header.aspect)
      isTransferring = true
      transferProgress = 0
      lastLoggedProgress = 0
      appendLog(String(localized: "Receiving image: \(header.payloadLength / 1024) KB"))
      return
    }
    if sequence == PixelCamProtocol.Command.end {
      guard packet.count == 3, let completedPayload = imageTransfer.finish(checksum: packet[2]),
        consumeStagePayload(completedPayload)
      else {
        appendLog(String(localized: "Receive failed: Incomplete stage or image chunk"))
        if let activeCentral {
          notify(session.event(PixelCamProtocol.Event.invalidStage), central: activeCentral)
        }
        resetReceive()
        isTransferring = false
        return
      }
      receivedStage = incomingStage
      receivedStageCount = incomingStageCount
      if let activeCentral {
        notify(
          session.event(PixelCamProtocol.Event.stageAck, payload: Data([UInt8(incomingStage)])),
          central: activeCentral
        )
      } else if let connected,
        let transfer = characteristics.first(where: { $0.uuid == Self.transferID })
      {
        let ack = session.command(
          PixelCamProtocol.Command.stageAck,
          payload: Data([UInt8(incomingStage)])
        )
        centralTransport.write(ack, to: transfer, on: connected, type: .withResponse)
      }
      appendLog(
        String(localized: "Mosaic stage \(incomingStage + 1)/\(incomingStageCount) acknowledged; image \(originalReceived.count)/\(originalTotal) bytes")
      )
      resetReceive()
      isTransferring = false
      transferProgress = 1
      return
    }
    switch imageTransfer.append(sequence: sequence, payload: Data(packet.dropFirst(2))) {
    case .accepted(let byteCount, let expectedByteCount):
      previewStageIfReady()
      transferProgress = min(0.99, Double(byteCount) / Double(expectedByteCount))
      logProgressIfNeeded(direction: String(localized: "Receiving"))
    case .outOfOrder, .noActiveStage:
      appendLog(String(localized: "Transfer interrupted: Packet sequence mismatch"))
      resetReceive()
      isTransferring = false
    case .exceedsDeclaredLength:
      appendLog(String(localized: "Stage data exceeds the declared length"))
      resetReceive()
      isTransferring = false
    }
  }
}

extension BLEManager {
  private func previewStageIfReady() {
    guard !previewedStage,
      let preview = PixelCamProtocol.GridPreview(data: imageTransfer.receiveBuffer),
      let grid = imageFromRGB(
        preview.rgb,
        size: CGSize(width: preview.columns, height: preview.rows)
      )
    else { return }
    let ratio = CGFloat(preview.aspect)
    previewedStage = true
    receivedImage = grid
    receivedAspectRatio = ratio
    receivedStage = incomingStage
    receivedStageCount = incomingStageCount
    appendLog(String(localized: "Mosaic displayed. Receiving the image chunk."))
  }

  private func consumeStagePayload(_ data: Data) -> Bool {
    guard let payload = PixelCamProtocol.StagePayload(data: data),
      let grid = imageFromRGB(
        payload.grid.rgb,
        size: CGSize(width: payload.grid.columns, height: payload.grid.rows)
      )
    else { return false }
    receivedAspectRatio = CGFloat(payload.grid.aspect)
    let total = payload.originalTotal
    let offset = payload.originalOffset
    if incomingStage == 0 {
      originalReceived.removeAll()
      originalTotal = Int(total)
      receivedOriginal = nil
    }
    guard originalTotal == Int(total), originalReceived.count == Int(offset) else { return false }
    originalReceived.append(payload.originalChunk)
    originalReceiveProgress = Double(originalReceived.count) / Double(total)
    // Preview already published this grid. Publishing a second UIImage here would
    // restart the representable update and cancel its in-flight cut animation.
    if !previewedStage {
      receivedImage = grid
      receivedStage = incomingStage
      receivedStageCount = incomingStageCount
    }
    if incomingStage == incomingStageCount - 1 {
      guard originalReceived.count == originalTotal, let original = UIImage(data: originalReceived)
      else { return false }
      receivedOriginal = original
      appendLog(String(localized: "Full image received"))
    }
    return true
  }
}

private func imageFromRGB(_ data: Data, size: CGSize) -> UIImage? {
  let width = Int(size.width)
  let height = Int(size.height)
  guard width > 0, height > 0, data.count == width * height * 3 else { return nil }
  var rgba = Data(count: width * height * 4)
  data.withUnsafeBytes { source in
    rgba.withUnsafeMutableBytes { destination in
      guard let src = source.bindMemory(to: UInt8.self).baseAddress,
        let dst = destination.bindMemory(to: UInt8.self).baseAddress
      else { return }
      for pixel in 0..<(width * height) {
        dst[pixel * 4] = src[pixel * 3]
        dst[pixel * 4 + 1] = src[pixel * 3 + 1]
        dst[pixel * 4 + 2] = src[pixel * 3 + 2]
        dst[pixel * 4 + 3] = 255
      }
    }
  }
  return imageFromPixels(rgba, size: size)
}

private func imageFromPixels(_ data: Data, size: CGSize) -> UIImage? {
  let width = Int(size.width)
  let height = Int(size.height)
  guard width > 0, height > 0, data.count == width * height * 4,
    let provider = CGDataProvider(data: data as CFData),
    let image = CGImage(
      width: width,
      height: height,
      bitsPerComponent: 8,
      bitsPerPixel: 32,
      bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: provider,
      decode: nil,
      shouldInterpolate: true,
      intent: .defaultIntent
    )
  else { return nil }
  return UIImage(cgImage: image)
}

extension BLEManager: BLECentralTransportDelegate {
  func centralTransportDidUpdateState(_ state: CBManagerState) { self.state = state }

  func centralTransportDidDiscover(
    _ peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi: NSNumber
  ) {
    let name =
      advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? String(localized: "Unknown Device")
    let services =
      (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
      + (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
    devices[peripheral.identifier] = DiscoveredDevice(
      id: peripheral.identifier,
      peripheral: peripheral,
      name: name,
      rssi: rssi.intValue,
      canMatch: services.contains(Self.serviceID)
    )
  }

  func centralTransportDidConnect(_ peripheral: CBPeripheral) {
    session.reset()
    syncSessionState()
    isScanning = false
    connected = peripheral
    connectedDeviceName = peripheral.name ?? String(localized: "Device")
    centralTransport.discoverServices([Self.serviceID], on: peripheral)
    appendLog(String(localized: "Connected to \(connectedDeviceName ?? String(localized: "Device"))"))
  }

  func centralTransportDidFailToConnect(_ peripheral: CBPeripheral, error: Error?) {
    isScanning = false
    appendLog(String(localized: "Connection failed: \(error?.localizedDescription ?? String(localized: "Unknown Error"))"))
  }

  func centralTransportDidDisconnect(_ peripheral: CBPeripheral, error: Error?) {
    isScanning = false
    imageTransfer.rejectAcknowledgement()
    characteristics.removeAll()
    connected = nil
    session.reset()
    syncSessionState()
    connectedDeviceName = nil
    isTransferring = false
    appendLog(String(localized: "Disconnected"))
  }
}

extension BLEManager {
  func centralTransport(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard error == nil else {
      appendLog(String(localized: "Service discovery failed"))
      return
    }
    peripheral.services?.forEach {
      centralTransport.discoverCharacteristics([Self.transferID, Self.responseID], on: $0)
    }
  }
  func centralTransport(
    _ peripheral: CBPeripheral,
    didDiscoverCharacteristicsFor service: CBService,
    error: Error?
  ) {
    guard error == nil else {
      appendLog(String(localized: "Characteristic discovery failed"))
      return
    }
    characteristics = service.characteristics ?? []
    if let response = characteristics.first(where: { $0.uuid == Self.responseID }),
      response.properties.contains(.notify)
    {
      centralTransport.setNotify(true, for: response, on: peripheral)
    }
  }
  func centralTransport(
    _ peripheral: CBPeripheral,
    didUpdateNotificationStateFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    if let error {
      appendLog(String(localized: "Could not subscribe to receiver responses: \(error.localizedDescription)"))
      return
    }
    guard characteristic.uuid == Self.responseID, characteristic.isNotifying, !session.didSendHello,
      let transfer = characteristics.first(where: { $0.uuid == Self.transferID })
    else { return }
    appendLog(String(localized: "Subscribed to receiver responses. Sending pairing request."))
    let hello = session.hello(name: detailedDeviceNameData)
    session.markHelloSent()
    let type: CBCharacteristicWriteType =
      transfer.properties.contains(.write) ? .withResponse : .withoutResponse
    centralTransport.write(hello, to: transfer, on: peripheral, type: type)
  }
  func centralTransport(
    _ peripheral: CBPeripheral,
    didUpdateValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    guard error == nil, characteristic.uuid == Self.responseID,
      let value = characteristic.value, let event = session.decodeEvent(value)
    else {
      if let error { appendLog(String(localized: "Failed to read receiver notification: \(error.localizedDescription)")) }
      return
    }
    switch event {
    case .stageHeader(let packet):
      beginReverseTransfer(packet)
    case .stageData(let packet):
      receive(packet)
    case .stageEnd(let checksum):
      if let checksum { receive(PixelCamProtocol.endPacket(crc: checksum)) }
    case .capabilities(let camera):
      guard let camera else {
        appendLog(String(localized: "PixelCam: Unsupported protocol version or device type"))
        return
      }
      session.negotiate(cameraPeer: camera)
      syncSessionState()
      appendLog(String(localized: "PixelCam/1 ← CAPABILITIES: \(camera ? String(localized: "Camera") : String(localized: "Photo Library")) mode; transfer protocol ready"))
    case .swapRoles:
      session.toggleRoles()
      syncSessionState()
      clearImages(notifyPeer: false)
      appendLog(isGameSender ? String(localized: "Switched to sender") : String(localized: "Switched to receiver"))
    case .result(let won):
      guard let won else { return }
      receivedGameOutcome = won
      appendLog(won ? String(localized: "Session complete: Receiver won") : String(localized: "Session complete: Receiver did not guess correctly"))
    case .concede:
      stopRoundTransfer()
      opponentConceded = true
      didSendGameOutcome = true
      appendLog(String(localized: "Receiver conceded"))
    case .stageAck(let stage):
      guard let stage, imageTransfer.acknowledge(stage: Int(stage)) else { return }
      isTransferring = false
      originalSendProgress =
        Double(imageTransfer.outgoingStage + 1) / Double(imageTransfer.outgoingStageCount)
      appendLog(String(localized: "Peer acknowledged stage \(imageTransfer.outgoingStage + 1)"))
      completedStageSerial += 1
    case .invalidStage:
      imageTransfer.rejectAcknowledgement()
      isTransferring = false
      transferFailure = String(localized: "Receiver validation failed. Select the photo again.")
      appendLog(String(localized: "Receiver validation failed. Reveal paused."))
    case .clear:
      clearImages(notifyPeer: false)
    case .answer(let answer):
      latestAnswer = answer
      appendLog(String(localized: "Answer received: \(answer)"))
    case .heartbeat:
      session.markVerified()
      syncSessionState()
      let ack = session.command(PixelCamProtocol.Command.heartbeat)
      if let transfer = characteristics.first(where: { $0.uuid == Self.transferID }) {
        centralTransport.write(ack, to: transfer, on: peripheral, type: .withoutResponse)
      }
    case .disconnected:
      appendLog(String(localized: "Receiver declined or ended pairing"))
      disconnect()
    case .accepted(let name):
      session.acceptPeer()
      syncSessionState()
      if let name { connectedDeviceName = name }
      clearImages(notifyPeer: false)
      appendLog(String(localized: "Receiver accepted pairing"))
    case .unknown(let signal):
      appendLog(String(localized: "Unknown pairing response: \(signal)"))
    }
  }

  func centralTransport(
    _ peripheral: CBPeripheral,
    didWriteValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    guard error == nil else {
      appendLog(String(localized: "Write failed: \(error!.localizedDescription)"))
      isTransferring = false
      imageTransfer.rejectAcknowledgement()
      awaitingImageWriteResponse = false
      return
    }
    guard awaitingImageWriteResponse else { return }
    awaitingImageWriteResponse = false
    imageTransfer.advanceOutgoing()
    transferProgress = imageTransfer.outgoingProgress
    pumpPackets()
  }
  func centralTransportReadyToSend(_ peripheral: CBPeripheral) { pumpPackets() }
}

extension BLEManager: BLEPeripheralTransportDelegate {
  func peripheralTransportDidUpdateState(_ state: CBManagerState) {
    if state == .poweredOn { startAdvertising() }
  }

  func peripheralTransportDidAddService(_ error: Error?) {
    guard error == nil else {
      appendLog(String(localized: "Could not start the Bluetooth receiver service"))
      return
    }
    peripheralTransport.startAdvertising(
      service: Self.serviceID,
      localName: isCameraMode ? "Kiru Pixel Camera" : String(localized: "Kiru Pixel Receiver")
    )
  }

  func peripheralTransportDidStartAdvertising(_ error: Error?) {
    isAdvertising = error == nil
    if let error { appendLog(String(localized: "Bluetooth advertising failed: \(error.localizedDescription)")) }
  }

  func peripheralTransport(_ central: CBCentral, didReceive value: Data) -> CBATTError.Code {
    let command = value.read(le: UInt16.self, at: 0)
    if command == PixelCamProtocol.Command.hello {
      pendingCentral = central
    } else if !isPeerVerified || activeCentral?.identifier != central.identifier {
      return .insufficientAuthorization
    }
    receive(value)
    return .success
  }

  func peripheralTransport(_ central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
    guard characteristic.uuid == Self.responseID else { return }
    pendingCentral = central
    appendLog(String(localized: "Sender subscribed to pairing responses"))
  }

  func peripheralTransport(
    _ central: CBCentral,
    didUnsubscribeFrom characteristic: CBCharacteristic
  ) {
    guard characteristic.uuid == Self.responseID else { return }
    clearReceiverConnection()
    appendLog(String(localized: "Receiver disconnected"))
  }

  func peripheralTransportReadyToUpdateSubscribers() { flushNotifications() }
}

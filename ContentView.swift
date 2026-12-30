import AVFoundation
import Combine
import CoreBluetooth
import PhotosUI
import Pow
import SwiftUI
import UIKit

struct ContentView: View {
  @StateObject private var ble = BLEManager()
  @StateObject private var selection = ImageSelectionModel()
  @StateObject private var game = MosaicGame()
  @StateObject private var answer = AnswerDraft()
  @StateObject private var ui = MainPageState()
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @FocusState private var answerFieldFocused: Bool

  var body: some View {
    GeometryReader { proxy in
      VStack(spacing: 14) {
        header
        if isGameConnected {
          gamePage(availableHeight: proxy.size.height - 58)
        } else {
          launchPage
        }
      }
      .padding(.horizontal, 20)
      .padding(.top, 8)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .background(Color(uiColor: .systemBackground))
      .background {
        Color.clear.contentShape(Rectangle()).onTapGesture { answerFieldFocused = false }
      }
    }
    .ignoresSafeArea(.keyboard, edges: .bottom)
    .alert("Camera Unavailable", isPresented: Binding(
      get: { ui.cameraError != nil }, set: { if !$0 { ui.cameraError = nil } }
    )) { Button("OK") { ui.cameraError = nil } } message: {
      Text(ui.cameraError ?? "")
    }
    .onAppear { ble.startAdvertising() }
    .onChange(of: ble.cameraCaptureSerial) { _, _ in
      guard ble.isCameraMode, ble.isGameSender else { return }
      openCamera()
    }
    .onChange(of: selection.selectedPhoto) { _, item in
      Task {
        guard let item, let data = try? await item.loadTransferable(type: Data.self),
          let image = UIImage(data: data), let optimized = image.optimizedForTransfer()
        else { return }
        await MainActor.run {
          guard let transferData = optimized.jpegData(compressionQuality: 0.78),
            ble.prepareOriginal(transferData) else { return }
          selection.selectedImage = image
          guard game.start(with: optimized) != nil else { return }
          ble.sendMosaicStage(
            optimized,
            stage: 0,
            stageCount: game.stageCount,
            gridColumns: game.gridColumns,
            gridRows: game.gridRows
          )
        }
      }
    }
    .onChange(of: ble.completedStageSerial) { _, _ in
      guard ble.isGameSender, game.isActive, !ble.isTransferring, !ble.opponentConceded, !ble.didSendGameOutcome else { return }
      if game.stage == game.stageCount - 1 { return }
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        guard ble.isGameSender, ble.canSendGameData, game.isActive, !ble.isTransferring,
          !ble.opponentConceded, !ble.didSendGameOutcome,
          game.stage < game.stageCount - 1,
          game.revealNext() != nil, let source = game.sourceImage
        else { return }
        ble.sendMosaicStage(
          source,
          stage: game.stage,
          stageCount: game.stageCount,
          gridColumns: game.gridColumns,
          gridRows: game.gridRows
        )
      }
    }
    .onChange(of: ble.opponentConceded) { _, conceded in
      if conceded { game.pause() }
    }
    .onChange(of: ble.clearedImageSerial) { _, _ in
      game.stop()
      selection.selectedImage = nil
      selection.selectedPhoto = nil
      answer.text = ""
      ui.isShowingResult = false
    }
    .alert(
      "Allow this device to pair?",
      isPresented: Binding(
        get: { ble.pendingSenderName != nil },
        set: { if !$0 && ble.pendingSenderName != nil { ble.confirmSender(accept: false) } }
      )
    ) {
      Button("Decline", role: .cancel) { ble.confirmSender(accept: false) }
      Button("Allow") { ble.confirmSender(accept: true) }
    } message: {
      Text("\(ble.pendingSenderName ?? String(localized: "Nearby Devices")) invites you to start a photo guessing session.")
    }
    .sheet(item: $ui.activeSheet) { sheet in
      switch sheet {
      case .log: logSheet
      case .devices: nearbyDevicesSheet
      case .camera: cameraSheet
      }
    }
    .fullScreenCover(isPresented: $ui.isShowingResult) { resultCover }
    .onChange(of: ble.receivedGameOutcome) { _, outcome in
      ui.isShowingResult = outcome != nil && !ble.isGameSender
    }
  }

  private var isGameConnected: Bool {
    ble.isPeerVerified && (ble.connected != nil || ble.connectedDeviceName != nil)
  }

  private var header: some View {
    HStack {
      Text("Kiru Pixel")
        .font(.title2.bold())
      Spacer()
      Button {
        ui.activeSheet = .log
      } label: {
        Image(systemName: "list.bullet.rectangle")
          .font(.title3)
          .frame(width: 44, height: 44)
      }
      .accessibilityLabel("Transfer Log")
      Button(action: toggleStatusAction) {
        Label(statusTitle, systemImage: statusSymbol)
          .font(.caption.weight(.semibold))
          .padding(.horizontal, 11)
          .frame(height: 36)
          .background(statusColor.opacity(0.12), in: Capsule())
          .foregroundStyle(statusColor)
      }
      .changeEffect(.pulse(shape: Capsule(), count: 2), value: isGameConnected,
                    isEnabled: isGameConnected && !reduceMotion)
      .accessibilityLabel("Connection status: \(statusTitle)")
      if isGameConnected {
        Button {
          if ble.connected != nil { ble.disconnect() } else { ble.disconnectReceiver() }
        } label: {
          Text("Disconnect")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.red)
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(Color.red.opacity(0.12), in: Capsule())
        }
        .accessibilityLabel("Disconnect Device")
      }
    }
  }

  private var statusTitle: String {
    if isGameConnected { return String(localized: "Paired") }
    if ble.isScanning { return String(localized: "Searching") }
    if ble.isAdvertising { return String(localized: "Waiting") }
    return String(localized: "Stopped")
  }

  private var statusSymbol: String {
    if isGameConnected { return "person.2.fill" }
    if ble.isScanning { return "magnifyingglass" }
    return ble.isAdvertising ? "dot.radiowaves.left.and.right" : "stop.fill"
  }

  private var statusColor: Color {
    if isGameConnected || ble.isAdvertising { return .green }
    if ble.isScanning { return .blue }
    return .secondary
  }

  private func toggleStatusAction() {
    guard !isGameConnected else { return }
    if ble.isScanning {
      ble.stopScan()
    } else if ble.state == .poweredOn {
      ui.activeSheet = .devices
      ble.startScan()
    }
  }

  private var launchPage: some View {
    VStack(spacing: 18) {
      Spacer(minLength: 20)
      Image(systemName: "square.grid.3x3.fill")
        .font(.system(size: 74, weight: .light))
        .foregroundStyle(.tint)
        .changeEffect(.jump(height: 10), value: ble.isScanning,
                      isEnabled: ble.isScanning && !reduceMotion)
      Text("Share a photo guessing session nearby")
        .font(.title3.weight(.semibold))
        .multilineTextAlignment(.center)
      Text(ble.isAdvertising ? String(localized: "Waiting for a nearby device to pair") : bluetoothHint)
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      Button {
        ui.activeSheet = .devices
        ble.startScan()
      } label: {
        Label("Start Session", systemImage: "play.fill")
          .font(.title3.bold())
          .frame(maxWidth: .infinity)
          .frame(height: 64)
      }
      .buttonStyle(KiruPrimaryButtonStyle())
      .disabled(ble.state != .poweredOn)
      Spacer(minLength: 30)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var bluetoothHint: String {
    ble.state == .poweredOn ? String(localized: "Tap Start Session to find nearby receivers") : String(localized: "Turn on Bluetooth to start a session")
  }

  private var nearbyDevicesSheet: some View {
    NavigationStack {
      Group {
        if ble.devices.isEmpty {
          ContentUnavailableView(
            ble.isScanning ? String(localized: "Searching for nearby devices") : String(localized: "No Devices Found"),
            systemImage: "dot.radiowaves.left.and.right",
            description: Text("Kiru Pixel devices appear at the top")
          )
        } else {
          List(orderedDevices) { device in
            Button {
              guard device.canMatch else { return }
              ble.connect(device)
              ui.activeSheet = nil
            } label: {
              HStack(spacing: 12) {
                Image(
                  systemName: device.canMatch
                    ? "iphone.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right"
                )
                .foregroundStyle(device.canMatch ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 3) {
                  Text(device.name)
                    .font(.body.weight(device.canMatch ? .medium : .regular))
                  Text(
                    device.canMatch
                      ? String(localized: "Available to pair · RSSI \(device.rssi) dBm") : String(localized: "Other Bluetooth device · RSSI \(device.rssi) dBm")
                  )
                  .font(.caption)
                }
                .foregroundStyle(device.canMatch ? Color.primary : Color.secondary)
                Spacer()
                if device.canMatch {
                  Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
              }
            }
            .disabled(!device.canMatch)
            .listRowBackground(
              device.canMatch ? Color.clear : Color(uiColor: .secondarySystemBackground)
            )
          }
          .listStyle(.plain)
        }
      }
      .navigationTitle("Nearby Devices")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button("Close") {
            ble.stopScan()
            ui.activeSheet = nil
          }
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button(ble.isScanning ? String(localized: "Stop Searching") : String(localized: "Continue Searching")) {
            if ble.isScanning { ble.stopScan() } else { ble.startScan() }
          }
          .disabled(ble.state != .poweredOn)
        }
      }
    }
    .presentationDetents([.medium, .large])
  }

  private var orderedDevices: [DiscoveredDevice] {
    ble.devices.values.sorted {
      if $0.canMatch != $1.canMatch { return $0.canMatch }
      return $0.rssi > $1.rssi
    }
  }

  private func gamePage(availableHeight: CGFloat) -> some View {
    VStack(spacing: 10) {
      HStack(spacing: 8) {
        Label("Paired with \(ble.connectedDeviceName ?? String(localized: "Participant"))", systemImage: "checkmark.circle.fill")
          .font(.subheadline.weight(.medium)).foregroundStyle(.green).lineLimit(1)
        Spacer(minLength: 2)
      }

      if ble.isGameSender {
        senderGameContent(availableHeight: availableHeight)
      } else {
        receiverGameContent(availableHeight: availableHeight)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }

  @ViewBuilder
  private func senderGameContent(availableHeight: CGFloat) -> some View {
    let pickerTitle = game.isActive ? String(localized: "Select Another Photo") : String(localized: "Select Session Photo")
    if let frame = game.currentFrame {
      MosaicGridView(
        image: ble.originalSendProgress == 1
          ? (selection.selectedImage ?? frame) : (ble.sentGrid ?? frame),
        aspectRatio: ble.sentAspectRatio,
        stage: game.stage,
        isTransferring: ble.isTransferring
      )
      .frame(maxHeight: availableHeight * 0.66)
      .changeEffect(.shine, value: ble.originalSendProgress == 1,
                    isEnabled: ble.originalSendProgress == 1 && !reduceMotion)
      Label(
        game.stage == game.stageCount - 1 && !ble.isTransferring
          ? String(localized: "Full image revealed") : String(localized: "Revealing automatically · \(game.stage + 1)/\(game.stageCount)"),
        systemImage: "sparkles"
      )
      .font(.caption).foregroundStyle(.secondary)
      if let answer = ble.latestAnswer {
        Label("Answer: \(answer)", systemImage: "bubble.left.fill")
          .font(.subheadline).lineLimit(2)
          .changeEffect(.jump(height: 6), value: ble.latestAnswer, isEnabled: !reduceMotion)
      }
      if let error = ble.transferFailure { Text(error).font(.caption).foregroundStyle(.red) }
      if senderGameFinished {
        if ble.opponentConceded {
          Label("Receiver ended the session and conceded", systemImage: "hand.raised.fill")
            .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
        } else {
          HStack(spacing: 10) {
            Button { ble.finishGame(playerWon: true) } label: {
              Label("Correct", systemImage: "checkmark.circle.fill")
                .frame(maxWidth: .infinity).frame(height: 46)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
            Button { ble.finishGame(playerWon: false) } label: {
              Label("Incorrect", systemImage: "xmark.circle.fill")
                .frame(maxWidth: .infinity).frame(height: 46)
            }
            .buttonStyle(.bordered)
            .tint(.red)
          }
          .disabled(ble.didSendGameOutcome)
        }
        HStack(spacing: 10) {
          imageSourceButtons(title: String(localized: "Select Another Photo"))
          Button(role: .destructive) {
            ble.clearImages()
          } label: {
            Image(systemName: "trash")
              .font(.title3)
              .frame(width: 48, height: 44)
          }
          .buttonStyle(.bordered)
          .disabled(ble.isTransferring)
          .accessibilityLabel("Clear Image")
        }
      } else {
        imageSourceButtons(title: pickerTitle)
      }
    } else {
      Spacer(minLength: 12)
      Image(systemName: "photo.badge.plus").font(.system(size: 50)).foregroundStyle(.tint)
      Text("Paired. Select a photo to start.")
        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
      imageSourceButtons(title: String(localized: "Select Photo"))
      Spacer()
    }
  }

  private func imageSourceButtons(title: String) -> some View {
    HStack(spacing: 10) {
      PhotosPicker(selection: $selection.selectedPhoto, matching: .images, photoLibrary: .shared()) {
        Label(title, systemImage: "photo")
          .frame(maxWidth: .infinity).frame(height: 48)
      }
      .buttonStyle(.borderedProminent)
      Button(action: openCamera) {
        Label("Take Photo", systemImage: "camera.fill")
          .frame(maxWidth: .infinity).frame(height: 48)
      }
      .buttonStyle(.bordered)
    }
    .disabled(!canSelectImage)
  }

  private var senderGameFinished: Bool {
    ble.opponentConceded || (game.isActive && game.stage == game.stageCount - 1
      && ble.originalSendProgress == 1 && !ble.isTransferring)
  }

  private var canSelectImage: Bool {
    ble.canSendGameData && !ble.isTransferring
      && !(game.isActive && game.stage < game.stageCount - 1 && ble.transferFailure == nil)
  }

  @ViewBuilder
  private func receiverGameContent(availableHeight: CGFloat) -> some View {
    if ble.peerIsCamera {
      Button { ble.requestCameraCapture() } label: {
        Label("Request Photo", systemImage: "camera.fill")
      }
      .buttonStyle(.bordered)
      .disabled(ble.isTransferring)
    }
    if let image = ble.receivedImage {
      MosaicGridView(
        image: ble.receivedOriginal ?? image,
        aspectRatio: ble.receivedAspectRatio,
        stage: ble.receivedStage,
        isTransferring: ble.isTransferring
      )
      .frame(maxHeight: availableHeight * 0.68)
      .changeEffect(.shine, value: ble.receivedOriginal != nil,
                    isEnabled: ble.receivedOriginal != nil && !reduceMotion)
      Label("Revealing · \(ble.receivedStage + 1)/\(ble.receivedStageCount)", systemImage: "sparkles")
        .font(.caption).foregroundStyle(.secondary)
    } else {
      Spacer(minLength: 16)
      Image(systemName: "hourglass").font(.system(size: 44)).foregroundStyle(.secondary)
      Text("Paired. Waiting for the sender to select a photo.")
        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
      Spacer()
    }
    HStack(spacing: 8) {
      TextField("Enter an answer anytime", text: $answer.text)
        .textFieldStyle(.roundedBorder)
        .textInputAutocapitalization(.never)
        .submitLabel(.send)
        .focused($answerFieldFocused)
        .onSubmit { sendAnswer() }
      Button(action: sendAnswer) {
        Image(systemName: "arrow.up.circle.fill").font(.title2)
      }
      .disabled(answer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      .accessibilityLabel("Send Answer")
    }
    .padding(.top, 4)
      Button("End Session (Concede)", role: .destructive) { ble.concedeGame() }
        .font(.caption.weight(.medium))
        .buttonStyle(.bordered)
  }

  private var logSheet: some View {
    NavigationStack {
      List {
        if ble.log.isEmpty {
          ContentUnavailableView("No Transfer Logs Yet", systemImage: "list.bullet.rectangle")
        } else {
          ForEach(Array(ble.log.enumerated()), id: \.offset) { _, entry in
            Text(entry).font(.caption.monospaced()).textSelection(.enabled)
          }
        }
      }
      .navigationTitle("Transfer Log")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button("Close") { ui.activeSheet = nil }
        }
        ToolbarItem(placement: .topBarTrailing) {
          if !ble.log.isEmpty { Button("Clear") { ble.clearLog() } }
        }
      }
    }
    .presentationDetents([.medium, .large])
  }

  private func sendAnswer() {
    ble.sendAnswer(answer.text)
    answer.text = ""
    answerFieldFocused = false
  }

  private func openCamera() {
    guard ble.isGameSender, canSelectImage else { return }
    guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
      ui.cameraError = String(localized: "No camera is available on this device. Use an iPhone or iPad with a camera.")
      return
    }
    Task { @MainActor in
      let permitted: Bool
      switch AVCaptureDevice.authorizationStatus(for: .video) {
      case .authorized: permitted = true
      case .notDetermined: permitted = await AVCaptureDevice.requestAccess(for: .video)
      default: permitted = false
      }
      guard permitted else {
        ui.cameraError = String(localized: "Allow Kiru Pixel to access the camera in Settings.")
        return
      }
      guard ble.isGameSender, ble.isPeerVerified else { return }
      ui.activeSheet = .camera
    }
  }

  private var cameraSheet: some View {
    CameraCaptureView { image in
      ui.activeSheet = nil
      guard let image, ble.isGameSender, ble.isPeerVerified,
        let optimized = image.optimizedForTransfer(),
        let data = optimized.jpegData(compressionQuality: 0.85),
        ble.prepareOriginal(data) else { return }
      selection.selectedImage = optimized
      guard game.start(with: optimized) != nil else { return }
      ble.sendMosaicStage(optimized, stage: 0, stageCount: game.stageCount,
                         gridColumns: game.gridColumns, gridRows: game.gridRows)
    }
    .ignoresSafeArea()
    .interactiveDismissDisabled()
  }

  private var resultCover: some View {
    let won = ble.receivedGameOutcome == true
    return VStack(spacing: 18) {
      Spacer()
      Image(systemName: won ? "trophy.fill" : "xmark.circle.fill")
        .font(.system(size: 86, weight: .light))
        .foregroundStyle(won ? Color.yellow : Color.secondary)
      Text(won ? String(localized: "You Won!") : String(localized: "Session Complete"))
        .font(.largeTitle.bold())
      Text(won ? String(localized: "You guessed correctly") : String(localized: "No correct answer this time"))
        .font(.title3).foregroundStyle(.secondary)
      Spacer()
      Button("Return to Session") { ui.isShowingResult = false }
        .buttonStyle(.bordered)
        .frame(maxWidth: .infinity)
      Button {
        ui.isShowingResult = false
        ble.swapGameRoles()
      } label: {
        Label("Switch Roles", systemImage: "arrow.left.arrow.right")
          .font(.headline)
          .frame(maxWidth: .infinity).frame(height: 54)
      }
      .buttonStyle(.borderedProminent)
      .padding(.bottom, 28)
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(uiColor: .systemBackground))
  }

}

private final class MainPageState: ObservableObject {
  @Published var activeSheet: MainPageSheet?
  @Published var isShowingResult = false
  @Published var cameraError: String?
}

private enum MainPageSheet: String, Identifiable {
  case log
  case devices
  case camera

  var id: String { rawValue }
}

private final class ImageSelectionModel: ObservableObject {
  @Published var selectedPhoto: PhotosPickerItem?
  @Published var selectedImage: UIImage?
}

extension UIImage {
  fileprivate func optimizedForTransfer(maxDimension: CGFloat = 1024) -> UIImage? {
    let longestSide = max(size.width, size.height)
    guard longestSide > 0 else { return nil }
    let scale = min(1, maxDimension / longestSide)
    let target = CGSize(
      width: (size.width * scale).rounded(.down),
      height: (size.height * scale).rounded(.down)
    )
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
      draw(in: CGRect(origin: .zero, size: target))
    }
    guard let data = resized.jpegData(compressionQuality: 0.78) else { return nil }
    return UIImage(data: data)
  }
}

private struct MosaicGridView: View {
  let image: UIImage
  let aspectRatio: CGFloat
  let stage: Int
  let isTransferring: Bool

  var body: some View {
    Color.clear
      .aspectRatio(aspectRatio, contentMode: .fit)
      .overlay {
        GeometryReader { geometry in
          AnimatedMosaicView(image: image, stage: stage, busy: isTransferring)
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: 12))
  }
}

private struct CameraCaptureView: UIViewControllerRepresentable {
  let completion: (UIImage?) -> Void

  func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }

  func makeUIViewController(context: Context) -> UIImagePickerController {
    let controller = UIImagePickerController()
    controller.sourceType = .camera
    controller.cameraCaptureMode = .photo
    controller.delegate = context.coordinator
    return controller
  }

  func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

  final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    let completion: (UIImage?) -> Void
    init(completion: @escaping (UIImage?) -> Void) { self.completion = completion }
    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { completion(nil) }
    func imagePickerController(_ picker: UIImagePickerController,
                               didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
      completion(info[.originalImage] as? UIImage)
    }
  }
}

/// Preserve the button's identity while animating only its pressed scale.
private struct KiruPrimaryButtonStyle: ButtonStyle {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(.white)
      .background(.tint, in: RoundedRectangle(cornerRadius: 16))
      .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.45)
      .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
      .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.65),
                 value: configuration.isPressed)
  }
}

import CoreBluetooth
import SwiftUI

struct DeviceView: View {
  @ObservedObject var ble: BLEManager

  var body: some View {
    List {
      if let image = ble.receivedImage {
        Section("Received Image") { Image(uiImage: image).resizable().scaledToFit() }
      }
      Section("Transfer Status") {
        if ble.isTransferring { ProgressView(value: ble.transferProgress) }
        ForEach(Array(ble.log.enumerated()), id: \.offset) { _, line in Text(line).font(.caption) }
      }
    }
  }
}

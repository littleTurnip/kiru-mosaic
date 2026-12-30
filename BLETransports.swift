import CoreBluetooth
import Foundation

protocol BLECentralTransportDelegate: AnyObject {
  func centralTransportDidUpdateState(_ state: CBManagerState)
  func centralTransportDidDiscover(_ peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber)
  func centralTransportDidConnect(_ peripheral: CBPeripheral)
  func centralTransportDidFailToConnect(_ peripheral: CBPeripheral, error: Error?)
  func centralTransportDidDisconnect(_ peripheral: CBPeripheral, error: Error?)
  func centralTransport(_ peripheral: CBPeripheral, didDiscoverServices error: Error?)
  func centralTransport(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?)
  func centralTransport(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?)
  func centralTransport(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?)
  func centralTransport(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?)
  func centralTransportReadyToSend(_ peripheral: CBPeripheral)
}

/// Owns central-role discovery, connection, and characteristic I/O.
final class BLECentralTransport: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
  private let manager: CBCentralManager
  weak var delegate: BLECentralTransportDelegate?

  init(delegate: BLECentralTransportDelegate) {
    self.delegate = delegate
    manager = CBCentralManager(delegate: nil, queue: .main)
    super.init()
    manager.delegate = self
  }

  var state: CBManagerState { manager.state }

  func scan(for services: [CBUUID]? = nil) {
    manager.scanForPeripherals(
      withServices: services,
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
    )
  }

  func stopScan() { manager.stopScan() }
  func connect(_ peripheral: CBPeripheral) { manager.connect(peripheral) }
  func cancelConnection(to peripheral: CBPeripheral) { manager.cancelPeripheralConnection(peripheral) }
  func discoverServices(_ services: [CBUUID], on peripheral: CBPeripheral) {
    peripheral.discoverServices(services)
  }
  func discoverCharacteristics(_ characteristics: [CBUUID], on service: CBService) {
    service.peripheral?.discoverCharacteristics(characteristics, for: service)
  }
  func setNotify(_ enabled: Bool, for characteristic: CBCharacteristic, on peripheral: CBPeripheral) {
    peripheral.setNotifyValue(enabled, for: characteristic)
  }
  func write(_ value: Data, to characteristic: CBCharacteristic, on peripheral: CBPeripheral,
             type: CBCharacteristicWriteType) {
    peripheral.writeValue(value, for: characteristic, type: type)
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    delegate?.centralTransportDidUpdateState(central.state)
  }

  func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                      advertisementData: [String: Any], rssi: NSNumber) {
    delegate?.centralTransportDidDiscover(peripheral, advertisementData: advertisementData, rssi: rssi)
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    peripheral.delegate = self
    delegate?.centralTransportDidConnect(peripheral)
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    delegate?.centralTransportDidFailToConnect(peripheral, error: error)
  }

  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    delegate?.centralTransportDidDisconnect(peripheral, error: error)
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    delegate?.centralTransport(peripheral, didDiscoverServices: error)
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    delegate?.centralTransport(peripheral, didDiscoverCharacteristicsFor: service, error: error)
  }

  func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                  error: Error?) {
    delegate?.centralTransport(peripheral, didUpdateNotificationStateFor: characteristic, error: error)
  }

  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
    delegate?.centralTransport(peripheral, didUpdateValueFor: characteristic, error: error)
  }

  func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
    delegate?.centralTransport(peripheral, didWriteValueFor: characteristic, error: error)
  }

  func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
    delegate?.centralTransportReadyToSend(peripheral)
  }
}

protocol BLEPeripheralTransportDelegate: AnyObject {
  func peripheralTransportDidUpdateState(_ state: CBManagerState)
  func peripheralTransportDidAddService(_ error: Error?)
  func peripheralTransportDidStartAdvertising(_ error: Error?)
  func peripheralTransport(_ central: CBCentral, didReceive value: Data) -> CBATTError.Code
  func peripheralTransport(_ central: CBCentral, didSubscribeTo characteristic: CBCharacteristic)
  func peripheralTransport(_ central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic)
  func peripheralTransportReadyToUpdateSubscribers()
}

/// Owns peripheral-role service hosting, advertising, writes, and notification backpressure.
final class BLEPeripheralTransport: NSObject, CBPeripheralManagerDelegate {
  private let manager: CBPeripheralManager
  weak var delegate: BLEPeripheralTransportDelegate?
  private(set) var transferCharacteristic: CBMutableCharacteristic?
  private(set) var responseCharacteristic: CBMutableCharacteristic?

  init(delegate: BLEPeripheralTransportDelegate) {
    self.delegate = delegate
    manager = CBPeripheralManager(delegate: nil, queue: .main)
    super.init()
    manager.delegate = self
  }

  var state: CBManagerState { manager.state }

  func install(serviceID: CBUUID, transferID: CBUUID, responseID: CBUUID) {
    let service = CBMutableService(type: serviceID, primary: true)
    let transfer = CBMutableCharacteristic(
      type: transferID, properties: [.writeWithoutResponse, .write], value: nil, permissions: [.writeable]
    )
    let response = CBMutableCharacteristic(type: responseID, properties: [.notify], value: nil, permissions: [])
    service.characteristics = [transfer, response]
    transferCharacteristic = transfer
    responseCharacteristic = response
    manager.removeAllServices()
    manager.add(service)
  }

  func startAdvertising(service: CBUUID, localName: String) {
    manager.startAdvertising([
      CBAdvertisementDataServiceUUIDsKey: [service],
      CBAdvertisementDataLocalNameKey: localName,
    ])
  }

  func stopAdvertising() { manager.stopAdvertising() }

  @discardableResult
  func updateValue(_ value: Data, for characteristic: CBMutableCharacteristic,
                   onSubscribedCentrals centrals: [CBCentral]?) -> Bool {
    manager.updateValue(value, for: characteristic, onSubscribedCentrals: centrals)
  }

  func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
    delegate?.peripheralTransportDidUpdateState(peripheral.state)
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
    delegate?.peripheralTransportDidAddService(error)
  }

  func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
    delegate?.peripheralTransportDidStartAdvertising(error)
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
    for request in requests {
      guard request.characteristic.uuid == transferCharacteristic?.uuid, let value = request.value else {
        peripheral.respond(to: request, withResult: .writeNotPermitted)
        continue
      }
      let result = delegate?.peripheralTransport(request.central, didReceive: value) ?? .unlikelyError
      if request.characteristic.properties.contains(.write) {
        peripheral.respond(to: request, withResult: result)
      }
    }
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                         didSubscribeTo characteristic: CBCharacteristic) {
    delegate?.peripheralTransport(central, didSubscribeTo: characteristic)
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                         didUnsubscribeFrom characteristic: CBCharacteristic) {
    delegate?.peripheralTransport(central, didUnsubscribeFrom: characteristic)
  }

  func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
    delegate?.peripheralTransportReadyToUpdateSubscribers()
  }
}

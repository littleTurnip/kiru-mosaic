//
//  DeviceEvent.swift
//  Kiru-iOS
//
//

enum DeviceEvent {
  case battery(Int)
  case sensor(temp: Double, humidity: Double)
  case unknown(Frame)

  init(_ f: Frame) {
    switch Command(rawValue: f.cmd) {
    case .batteryResp:
      self = .battery(Int(f.payload.first ?? 0))
    case .sensorData:
      let t = f.payload.read(le: Int16.self, at: 0) ?? 0
      let h = f.payload.read(le: UInt16.self, at: 2) ?? 0
      self = .sensor(temp: Double(t) / 100, humidity: Double(h) / 100)
    default:
      self = .unknown(f)
    }
  }
}

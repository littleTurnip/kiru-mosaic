//
//  Frame.swift
//  Kiru-iOS
//
//  Created by littleTurnip on 12/30/26.
//

import Foundation

enum Command: UInt8 {
  case setLed = 0x01
  case getBattery = 0x02
  case batteryResp = 0x82
  case sensorData = 0x83
}

struct Frame {
  static let header: UInt8 = 0xA5
  let cmd: UInt8
  let payload: Data

  // 编码
  func encode() -> Data {
    var d = Data([Frame.header, cmd])
    d.append(le: UInt16(payload.count))
    d.append(payload)
    d.append(Checksum.crc8(d))
    return d
  }

  // 解码（完整一帧）
  static func decode(_ d: Data) -> Frame? {
    let d = Data(d)  // 重置下标从 0 开始
    guard d.count >= 5, d[0] == header,
      let len = d.read(le: UInt16.self, at: 2),
      d.count == 5 + Int(len)
    else { return nil }
    let body = d.prefix(4 + Int(len))
    guard Checksum.crc8(body) == d[d.count - 1] else { return nil }
    return Frame(cmd: d[1], payload: d.subdata(in: 4..<4 + Int(len)))
  }
}

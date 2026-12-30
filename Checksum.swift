//
//  Checksum.swift
//  Kiru-iOS
//
//

import Foundation

enum Checksum {
  // 最简单：所有字节求和取低 8 位
  static func sum8(_ d: Data) -> UInt8 {
    d.reduce(0) { $0 &+ $1 }
  }

  // CRC-8（多项式 0x07），检错能力更强
  static func crc8(_ d: Data) -> UInt8 {
    var crc: UInt8 = 0
    for b in d {
      crc ^= b
      for _ in 0..<8 {
        crc = (crc & 0x80) != 0 ? (crc << 1) ^ 0x07 : crc << 1
      }
    }
    return crc
  }
}

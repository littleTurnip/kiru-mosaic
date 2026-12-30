//
//  Data+extension.swift
//  Kiru-iOS
//
//

import Foundation

extension Data {
  var hex: String { map { String(format: "%02X", $0) }.joined(separator: " ") }
}

extension Data {
  // 写入
  mutating func append<T: FixedWidthInteger>(le value: T) {
    Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
  }

  // 读取（安全，越界返回 nil）
  func read<T: FixedWidthInteger>(le type: T.Type, at offset: Int) -> T? {
    let size = MemoryLayout<T>.size
    guard offset >= 0, offset + size <= count else { return nil }
    var v: T = 0
    _ = Swift.withUnsafeMutableBytes(of: &v) {
      copyBytes(
        to: $0,
        from: index(startIndex, offsetBy: offset)..<index(startIndex, offsetBy: offset + size)
      )
    }
    return T(littleEndian: v)
  }
}

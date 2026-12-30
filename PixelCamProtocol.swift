import CoreBluetooth
import Foundation

/// 相册选图、手机拍照共用的 PixelCam/1 自定义 BLE 协议。
/// 多字节整数与 Float32 的位模式均使用小端序；长度、偏移均以字节计。
/// central/peripheral 表示 BLE 连接角色，游戏换边不会改变这两个角色。
/// 本文件定义线上格式；PixelCamSession 负责会话消息解析，BLEImageTransfer 负责图片分包与重组。
enum PixelCamProtocol {
  // 服务下有两个特征：central 写入 transferID，peripheral 通过 responseID 发通知。
  static let serviceID = CBUUID(string: "A5B10001-7C2D-4E11-9A10-8B53D0210001")
  static let transferID = CBUUID(string: "A5B10002-7C2D-4E11-9A10-8B53D0210001")
  static let responseID = CBUUID(string: "A5B10003-7C2D-4E11-9A10-8B53D0210001")
  static let version: UInt8 = 1  // 能力握手版本。
  static let payloadVersion: UInt8 = 2  // 图像载荷版本：v2 显式包含原图宽高比。
  // bit0：RGB 阶段；bit1：原图片段；bit2：答案；bit3：结算。
  static let capabilities: UInt8 = 0x0F
  static let maxOriginalSize = 16 * 1024 * 1024
  static let maxPayloadSize = 32 * 1024 * 1024
  static let maxGridDimension = 128
  static let ackTimeout: TimeInterval = 20

  /// central → peripheral 的写入消息，以 UInt16 命令字开头。
  /// 低位值用于图像分包序号，高位保留给以下命令，分包时须避开保留区。
  enum Command {
    // 阶段结束后带 CRC8，覆盖完整逻辑载荷，而非 BLE 分包头。
    static let end: UInt16 = 0xFFFF
    static let stageHeader: UInt16 = 0xFFFE
    static let hello: UInt16 = 0xFFFD  // 后接设备名称 UTF-8，触发对端确认。
    static let heartbeat: UInt16 = 0xFFFC
    static let concede: UInt16 = 0xFFFB
    static let clear: UInt16 = 0xFFFA
    static let result: UInt16 = 0xFFF9  // 后接 UInt8：1 猜图方胜利，0 失败。
    static let swapRoles: UInt16 = 0xFFF8
    static let answer: UInt16 = 0xFFF7  // 后接答案 UTF-8。
    static let stageAck: UInt16 = 0xFFF6  // 后接已校验的 stage UInt8。
    static let capture: UInt16 = 0xFFF5  // 后接来源 UInt8(1)：请求手机现场拍照。
  }

  /// peripheral → central 的通知消息，以 UInt8 事件字开头。
  /// 与 Command 的相同语义使用不同编号，因为二者的包头宽度不同。
  enum Event {
    static let heartbeat: UInt8 = 0x01
    static let disconnected: UInt8 = 0x02
    static let accepted: UInt8 = 0x03  // 后接设备名称 UTF-8，再发送能力通知。
    static let answer: UInt8 = 0x04
    static let clear: UInt8 = 0x05
    static let stageAck: UInt8 = 0x06
    static let invalidStage: UInt8 = 0x07
    static let swapRoles: UInt8 = 0x09
    static let result: UInt8 = 0x0A
    static let concede: UInt8 = 0x0B
    static let stageHeader: UInt8 = 0x10
    static let stageData: UInt8 = 0x11  // 后接 sequence UInt16 + 载荷分片。
    static let stageEnd: UInt8 = 0x12  // 后接完整逻辑载荷的 CRC8 UInt8。
    static let capabilities: UInt8 = 0x20
  }

  /// 固定四字节：[事件, 握手版本, 模式(0 普通/1 相机外设), 能力位]。
  static func capabilityPacket(camera: Bool) -> Data {
    Data([Event.capabilities, version, camera ? 1 : 0, capabilities])
  }

  /// 返回 false 表示普通模式；nil 表示格式、版本或必需能力不兼容。
  /// 对端可声明额外能力位，但必须包含本版本要求的四项能力。
  static func decodeCameraCapability(_ data: Data) -> Bool? {
    guard data.count == 4, data[0] == Event.capabilities, data[1] == version,
      data[2] <= 1, data[3] & capabilities == capabilities
    else { return nil }
    return data[2] == 1
  }

  static func endPacket(crc: UInt8) -> Data {
    var data = Data()
    data.append(le: Command.end)
    data.append(crc)
    return data
  }

  /// 每阶段先发此头，再发载荷分片，最后发送 CRC 结束包并等待阶段 ACK。
  /// 公共字段顺序：length UInt32、stage UInt8、count UInt8、kind UInt8、
  /// columns UInt16、rows UInt16、aspect Float32，共 15 字节。
  struct StageHeader {
    let payloadLength: Int
    let stage: Int  // 从 0 开始。
    let stageCount: Int
    let columns: Int
    let rows: Int
    let aspect: Float  // 原图宽/高，所有阶段固定，不能从网格行列数反推。
    static let kind: UInt8 = 3

    static func decode(_ data: Data, reverse: Bool) -> StageHeader? {
      // reverse=true：peripheral 发图，前缀是单字节 Event；否则是双字节 Command。
      // 此方法在调用方识别消息类型后解析公共字段。
      let base = reverse ? 1 : 2
      guard data.count >= base + 15,
        let length = data.read(le: UInt32.self, at: base), length > 0, length <= maxPayloadSize,
        let columns = data.read(le: UInt16.self, at: base + 7),
        let rows = data.read(le: UInt16.self, at: base + 9),
        let bits = data.read(le: UInt32.self, at: base + 11),
        data[base + 6] == kind
      else { return nil }
      let aspect = Float(bitPattern: bits)
      return StageHeader(
        payloadLength: Int(length),
        stage: Int(data[base + 4]),
        stageCount: max(1, Int(data[base + 5])),
        columns: Int(columns),
        rows: Int(rows),
        aspect: aspect.isFinite && aspect > 0 ? aspect : 1  // 外层比例无效时暂用方形；载荷内仍严格校验。
      )
    }

    func encoded(reverse: Bool) -> Data {
      var data = Data()
      if reverse { data.append(Event.stageHeader) } else { data.append(le: Command.stageHeader) }
      data.append(le: UInt32(payloadLength))
      data.append(UInt8(clamping: stage))
      data.append(UInt8(clamping: stageCount))
      data.append(Self.kind)
      data.append(le: UInt16(clamping: columns))
      data.append(le: UInt16(clamping: rows))
      data.append(le: aspect.bitPattern)
      return data
    }
  }

  /// 阶段载荷的前半段：RGB 收齐即可预览，无需等待此阶段的原图片段。
  /// 偏移：0 aspect Float32；4 splitRatio UInt8；5 version UInt8；
  /// 6 columns UInt16；8 rows UInt16；10 rgbLength UInt32；14 起为 RGB。
  /// 提前预览不代表阶段通过校验，最终确认仍须校验完整载荷及 CRC。
  struct GridPreview {
    let aspect: Float
    let splitRatio: UInt8  // 1/2 交替记录切分阶段，不是整幅图片的宽高比。
    let columns: Int
    let rows: Int
    let rgb: Data  // 从上到下逐行，每个色块三个字节 R、G、B，无 alpha。
    var originalHeaderOffset: Int { 14 + rgb.count }

    init?(data: Data) {
      guard data.count >= 14,
        let bits = data.read(le: UInt32.self, at: 0),
        data[4] == 1 || data[4] == 2, data[5] == payloadVersion,
        let columns = data.read(le: UInt16.self, at: 6), columns > 0, columns <= maxGridDimension,
        let rows = data.read(le: UInt16.self, at: 8), rows > 0, rows <= maxGridDimension,
        let length = data.read(le: UInt32.self, at: 10),
        Int(length) == Int(columns) * Int(rows) * 3, data.count >= 14 + Int(length)
      else { return nil }
      let aspect = Float(bitPattern: bits)
      guard aspect.isFinite, aspect > 0 else { return nil }
      self.aspect = aspect
      splitRatio = data[4]
      self.columns = Int(columns)
      self.rows = Int(rows)
      rgb = data.subdata(in: 14..<(14 + Int(length)))
    }
  }

  /// 完整阶段 = GridPreview + 原图片段头 + 原图片段。
  /// 片段头依次是 total、offset、chunkLength，各 UInt32；随后为原始文件字节。
  /// 多个阶段逐步拼齐原图；连续偏移、最终解码及 CRC 由传输层检查。
  struct StagePayload {
    let grid: GridPreview
    let originalTotal: Int
    let originalOffset: Int
    let originalChunk: Data

    /// 仅接受长度完全匹配、片段未越界的完整载荷。
    init?(data: Data) {
      guard let grid = GridPreview(data: data) else { return nil }
      let header = grid.originalHeaderOffset
      guard data.count >= header + 12,
        let total = data.read(le: UInt32.self, at: header), total > 0, total <= maxOriginalSize,
        let offset = data.read(le: UInt32.self, at: header + 4),
        let length = data.read(le: UInt32.self, at: header + 8),
        data.count == header + 12 + Int(length), UInt64(offset) + UInt64(length) <= UInt64(total)
      else { return nil }
      self.grid = grid
      originalTotal = Int(total)
      originalOffset = Int(offset)
      originalChunk = Data(data.suffix(Int(length)))
    }

    /// 调用方须先保证行列范围、RGB 长度、片段偏移合法；编码结果供 BLE 分包使用。
    static func encode(
      aspect: Float,
      splitRatio: UInt8,
      columns: Int,
      rows: Int,
      rgb: Data,
      originalTotal: Int,
      offset: Int,
      chunk: Data
    ) -> Data {
      var data = Data()
      data.append(le: aspect.bitPattern)
      data.append(splitRatio)
      data.append(payloadVersion)
      data.append(le: UInt16(columns))
      data.append(le: UInt16(rows))
      data.append(le: UInt32(rgb.count))
      data.append(rgb)
      data.append(le: UInt32(originalTotal))
      data.append(le: UInt32(offset))
      data.append(le: UInt32(chunk.count))
      data.append(chunk)
      return data
    }
  }
}

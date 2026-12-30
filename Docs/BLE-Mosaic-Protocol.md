# BLE 马赛克协议 v2

两台设备须使用同一版 app。相册与拍照模式统一通过 PixelCam/1 能力握手，校验完成后使用本文图像载荷；拍照不会改用其他传输通道。发送端经接收端确认后自动逐阶段发送；每一阶段得到对端确认才继续。整数均为小端序。

## 外层阶段头

`0xFFFE UInt16 + payloadLength UInt32 + stage UInt8 + stageCount UInt8 + kind UInt8(3) + gridColumns UInt16 + gridRows UInt16 + originalAspect Float32`。
`originalAspect` 是原图宽/高，第一阶段开始前即发送，双方从第一帧起都使用这个固定画布比例。stage 从 0 开始。

## 逻辑阶段载荷

载荷按以下顺序组成：

| 字段 | 长度 | 含义 |
| --- | --- | --- |
| originalAspect | Float32 | 原图宽/高；接收端以此固定画布比例，不能从色块网格反推 |
| splitRatio | UInt8 | 1 或 2，记录本阶段原游戏交替切分方向 |
| version | UInt8 | 固定 2（包含 originalAspect 字段） |
| columns, rows | 各 UInt16 | 色块网格尺寸，最大各 128 |
| rgbLength | UInt32 | 必须等于 columns × rows × 3 |
| RGB | rgbLength bytes | 从上到下逐行，每块 R、G、B，无 alpha |
| originalTotal | UInt32 | 原始选图文件总字节数，最大 16 MiB |
| originalOffset | UInt32 | 此阶段原图片段的起始偏移 |
| originalChunkLength | UInt32 | 此阶段原图片段长度 |
| originalChunk | originalChunkLength bytes | 原始文件片段 |

每阶段负载最前面都包含 originalAspect，接收端在 RGB 尚未收完时就能按原图比例显示预览。网格逐阶段按原游戏的交替切分规律细分。色块显示在固定 originalAspect 的画布里，因此不同源图下色块可以是长方形；两端使用相同 RGB 网格和最近邻采样。

## BLE 分包和确认

逻辑载荷分成 BLE 可写长度内的多个 `sequence UInt16 + bytes` 包。优先无响应写入，并跟随 CoreBluetooth 队列背压。
结束包为 `0xFFFF UInt16 + CRC8 UInt8`，CRC8 覆盖完整逻辑载荷。接收端校验分包顺序、CRC、RGB 长度和原图片段偏移后，确认该阶段并继续组装原图。

接收端用 `0x06 + stage UInt8` 通知阶段已校验；失败时发送 `0x07`。发送端在传输阶段数据后等确认，再停留约 1.2 秒播放切割动画后发下一阶段。等待确认超过 20 秒则暂停并提示重新选图。

发送端完成最后阶段后选择猜对或猜错，并发送 `0xFFF9 UInt16 + result UInt8`；1 表示接收端获胜，0 表示接收端失败。接收端收到结果后结束本局。

发送端在最后阶段可直接选择猜对或猜错，不要求提供标准答案。接收端可随时认输：central 写入 `0xFFFB UInt16`，或 peripheral 通知 `0x0B`；对局立即以接收端失败结束。

## 现有连接换边

双方通过 `0xFFF8 UInt16` 写入命令或 `0x09` 通知同步交换游戏角色，保持同一 BLE 连接。新发起方是 GATT peripheral 时，通过通知发送 `0x10 + 阶段头`、`0x11 + sequence UInt16 + bytes` 和 `0x12 + CRC8`；原发起方作为 GATT central 接收后用 `0xFFF6 UInt16 + stage UInt8` 确认阶段。答案可由 central 写入 `0xFFF7 UInt16 + UTF-8`，结算结果则由 peripheral 通知 `0x0A + result UInt8`。

每阶段都携带一段原图文件数据。最终阶段必须收齐并成功解码原图，再在固定比例的画布中直接替换色块画面。双方可在完成后清除本轮画面，BLE 连接保持。当前没有断点续传，连接中断后须重新开始。

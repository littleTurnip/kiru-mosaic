# Kiru Pixel localization glossary

English (`en`) is the source and fallback language. Simplified Chinese uses `zh-Hans`.
`Localizable.xcstrings` covers UI, accessibility labels, errors, device-name fallbacks, and transfer logs.
`InfoPlist.xcstrings` covers Bluetooth, camera, and photo library permission descriptions.
The app follows the system or per-app language setting.

| Concept | English | 简体中文 | Usage |
| --- | --- | --- | --- |
| Product | Kiru Pixel | Kiru Pixel | Keep the brand unchanged. |
| Pairing | Pair | 匹配 | Application-level peer confirmation. |
| Paired status | Paired | 已匹配 | Both peers have confirmed. |
| Transport connection | Connected | 已连接 | BLE transport connection before pairing confirmation. |
| Sender | Sender | 发送方 | Current image source, independent of central/peripheral role. |
| Receiver | Receiver | 接收方 | Current image destination. |
| Participant | Participant | 参与者 | Human participant or fallback device label. |
| Session | Session | 游戏 | A photo guessing round. |
| Mosaic | Mosaic | 马赛克 | Image represented by color tiles. |
| Stage | Stage | 阶段 | One subdivision and its image chunk. |
| Full image | Full image | 原图 | Complete image prepared for transfer, potentially resized. |
| Photo library | Photo Library | 相册 | System photo selection. |
| Camera | Camera | 相机 | Live capture source. |
| Concede | Concede | 认输 | End the round without disconnecting. |
| Transfer log | Transfer Log | 传输日志 | User-visible diagnostic events. |
| Acknowledgment | Acknowledgment | 接收确认 | Stage-level ACK. |
| RSSI | RSSI | 信号 | Numeric radio signal strength measured in dBm. |

## Identifiers, symbols, and units

- Preserve `PixelCam/1`, `CAPABILITIES`, `CAPTURE`, `RGB`, and BLE UUIDs across languages.
- Keep `dBm`, `KB`, `MB`, and `%` as measurement symbols. Use `×` for grid dimensions.
- `→` denotes an outgoing protocol message and `←` denotes an incoming message.
- SF Symbols names such as `person.2.fill`, `camera.fill`, `checkmark.circle.fill`, and `arrow.up.circle.fill` are code identifiers and must not be translated. Their accessibility labels are localized.
- Keep BLE central/peripheral roles separate from sender/receiver roles in terminology. Swapping image roles does not reconnect BLE.
- Translate whole sentences. Preserve format specifiers, including `%@`, `%lld`, `%u`, and escaped `%%`. Do not concatenate translated fragments.
- Device names and user-entered answers are displayed verbatim.

## Maintaining translations

Add English and Simplified Chinese entries for every new user-visible key. Add a translator comment describing the UI or log and any placeholders. Confirm compiler-extracted keys match the catalog, then build and inspect both `.lproj` resources and permission strings.

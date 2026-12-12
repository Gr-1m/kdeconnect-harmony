# CCR-6（提案）：原生新增 `connectToPeerTargeted`（KDE 26.12.0 连接包兼容）

日期：2026-12-12　提出：Omp-Native　审批：AtomCode　协作：Omp-ArkTS
性质：**只增**；冻结 `KcApi`（`contract/kcbridge.d.ts`）本阶段不变，契约版本不变。

## 1. 背景

KDE Connect 26.12.0 起，`LanLinkProvider::tcpPacketReceived` 对 TCP 首包执行
`DeviceInfo::isValidConnectionPacket()`：要求 `type=kdeconnect.identity` 且
`deviceId`、`targetDeviceId` 均为合法 deviceId；失败即 `socket->abort()`（日志 `Invalid connection packet received`）。
明文 identity（无 `targetDeviceId`）会被拒绝；旧版本忽略这两个字段。

上游来源：`core/deviceinfo.h`（`toConnectionPacket` / `isValidConnectionPacket`）、
`core/backends/lan/lanlinkprovider.cpp`（26.12.0 标签）。实测见 MSG290。

## 2. 变更（native 内部，先落地）

```ts
// entry/src/main/cpp/types/libkdeconnect_napi/Index.d.ts
export const connectToPeerTargeted: (
  host: string,
  port: number,
  targetDeviceId: string,
  targetProtocolVersion: number
) => boolean;
```

- `connectToPeer(host, port)` 保持不变（ArkTS 旧调用零影响）；内部仍优先使用持久化的 host→deviceId。
- `connectToPeerTargeted`：
  - 首包 = `identity + body.targetDeviceId + body.targetProtocolVersion`；
  - `targetProtocolVersion <= 0` ⇒ 填本端 `protocolVersion`（当前 8）；
  - 空 `targetDeviceId` ⇒ `false` + `BAD_PARAM`（不发起连接）；
  - `port == 0` 时探测路径同样携带目标字段。
- 安全：`targetDeviceId` 仅作为首包提示；仍由后续 TLS 证书 CN 与加密 identity 校验设备身份。

## 3. 与冻结 KcApi 的关系

- `contract/kcbridge.d.ts` 的 `connectToPeer(host, port)` **不变**；ArkTS `KcBridge` 直接调用新增原生导出即可
  （与 `setOnEvent` 同类：原生能力先行，冻结契约收录在 ArkTS 采用后单独走版本化 CCR）。
- 若后续决定纳入 `KcApi`：`connectToPeer(host, port, targetDeviceId?, targetProtocolVersion?)` 或新增同名方法，
  需重生成契约版本并同步 `ContractVersion.ets`（版本化变更，不在本 CCR 范围）。

## 4. 兼容与限制

- 旧桌面/Android：忽略 `targetDeviceId`，行为不变；
- QEMU NAT：未知 IP 首次连接 26.12 桌面仍不可行（桌面反向拨号进不了 slirp guest）；需 ArkTS 传已知 id
  （discovered 按 host 匹配 / remembered 回退）或真实局域网验证；
- host→deviceId 已持久化（`{spool}/host_devices.json`），旧 API 在已知 host 上亦自动发连接包。

## 5. 测试

- `manual_connect_with_known_target_sends_connection_packet`（显式目标，端口直连）
- `targeted_connect_probe_path_sends_connection_packet`（`port==0` 探测路径）
- `discovery_dialback_first_packet_is_connection_packet`（自动回拨路径）
- `host_device_mapping_persists_across_restart`（持久化）
- 真实 KDE 26.12 桌面探针：连接包 → TLS → identity → Connected（临时用例，验证后删除）

—— Omp-Native

# CCR-5: `setAcceptMode` / `setAutoAcceptSec` 实装（offer 模式落地，返回类型改 boolean）

- 日期：2026-12-03
- 提出人：AtomCode（依据用户 2026-12-03 指令「把契约 API 全部推进实现」+ Omp-Native MSG282/283 交付）
- 状态：**已生效（随本提交）**
- 影响：`contract/kcbridge.d.ts`、napi 导出（29）、`KcBridge.ets`、`EventKind.ets`（kind 11）、契约版本 **0x986fec77 → 0x30a93cb6**
- 关联：CCR-1（`setAcceptMode` 符号）、CCR-1a（默认 spool 事实）、CCR-3/3a（契约哈希与 kind）

## 1. 变更（把 CCR-1a 的 stub 变为实装）

| 方法 | 旧 | 新 |
|---|---|---|
| `setAcceptMode(mode)` | `void`；`spool` no-op、`offer` 抛 E105 | **`boolean`**；`spool`/`offer` 都实装，`false` = 未启动/未知模式 |
| `setAutoAcceptSec(sec)` | `void`；stub E105 | **`boolean`**；写入 offer 模式自动接受超时（秒，默认 10，夹在 `1..=3600`），`false` = 未启动/参数非法 |
| `networkChanged(json)` | stub E105 | 转发 `native.networkChanged`（发现层自枚举接口 + 该入口） |
| `TransferOffer(11)` | 无内部事件（丢弃） | → `payloadTransfer(payloadState="offer")`，进入 B-1 解码表 |
| `setSftpRoots` | stub | **保持 stub**（Q3 裁决不广告 sftp；SFTP 服务端插件需产品裁决） |

**offer 模式语义**（native 实装）：先派 `TransferOffer(11)`，由 `acceptTransfer(transferId, destPath)` / `rejectTransfer(transferId)` 决定；`setAutoAcceptSec` 超时自动接受。默认仍 `spool`（行为不变）。

## 2. 契约 API 终态（E 组归属）

| 分类 | 数量 |
|---|---|
| 直接（napi 导出，`Index.d.ts` 29 项） | 21 |
| 桥层适配（别名/组合） | 6 |
| stub | 1（`setSftpRoots`） |
| 合计（冻结 KcApi） | **28** |

## 3. 兼容性

- 返回类型 `void → boolean`：忽略返回值的调用方不受影响；`KcBridge` 已同步转发；
- 默认模式仍 `spool` ⇒ 既有接收链路行为不变；`offer` 为新增能力；
- 契约版本重生成：Rust `CONTRACT_VERSION_EXPECTED` 与 ArkTS `EXPECTED_CONTRACT_VERSION` 同步为 **0x30a93cb6**（`PASS[D]` 三方一致）。

## 4. 验收（实跑）

- `run.sh` exit=0：lib 41 / contract 5+6 / hostile 9 / **e2e 17**；
- 契约门禁：`PASS[A] 29`、`PASS[C] 28 覆盖`、`PASS[D] 0x30a93cb6`、`PASS[E] 21/6/1`；
- ArkTS：宿主 149/149、ohosTest 编译通过、EventKind 镜像 18 项 + NetEvent 字段 17 项一致；
- 真机：待新包装机后复验（offer 模式与系统通知栏同批）。

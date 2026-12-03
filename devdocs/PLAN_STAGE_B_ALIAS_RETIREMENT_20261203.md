# 阶段 B 收尾清单：stage-A 旧别名退场（2026-12-03）

> 目的：把 `KcBridge` 里 stage-A 时代的 10 个旧别名退掉，让「桥层方法集 == 冻结 KcApi」成立（C 组可从「覆盖」收紧为「集合相等」）。
> 结论：**6 项可直接退，4 项被「返回值/身份流程」卡住，需先补一个设计小项**。

## 1. 调用点盘点（`git grep "KcBridge.<name>("`）

| 旧别名 | 调用点 | 状态 |
|---|---|---|
| `init` | 0 处真实调用（`Index.ets:289` 仅注释提到「回滚改回 init」） | 现为类型化通道回滚路径 |
| `shutdown` | 0 处 | 纯 napi 进程级接口，KcApi 无对应 |
| `generateCert` | `pages/Index.ets:261`（首装生成身份时直调） | **越过适配层**：`KcBridge.generateIdentity` 没被用 |
| `triggerBroadcast` | `net/KcBridge.ets:217`（`refreshDiscovery` 内部）+ `pages/Index.ets:938` | 适配已存在 |
| `sendPayload` | `net/KcBridge.ets:237`（`sendFile` 内部）+ `state/PayloadController.ets:1342` | **返回值 `tid` 被用于批次跟踪** |
| `keepPayload` | `net/KcBridge.ets:242`（`acceptTransfer` 内部）+ `state/PayloadController.ets:1138` | **返回值 boolean 被用于落盘判定** |
| `discardPayload` | `net/KcBridge.ets:247`（`rejectTransfer` 内部）+ `state/PayloadController.ets:1277` | **返回值 boolean 被用于错误分支** |
| `cancelPayload` | `net/KcBridge.ets:252`（`cancelTransfer` 内部）+ `state/PayloadController.ets:1312` | 返回值未用 |
| `setCurrentDeviceId` | 0 处（仅定义） | `generateIdentity` 适配用的内部种子 |
| `setDecodedListener` | `pages/Index.ets:290` | **生产路径**（kind 通道），不是待退场项 |

## 2. 分类处置

### A. 可直接退（无调用点或已有冻结名替代）

| 别名 | 处置 |
|---|---|
| `shutdown` | 保留为 **native 内部/非契约**（进程级），在 `MAP_KCApi §4` 注记；C 组白名单排除 |
| `setCurrentDeviceId` | 0 调用 ⇒ 删除；`generateIdentity` 改为由 `IdentityStore` 注入 deviceId（见 B-3） |
| `triggerBroadcast` | `Index.ets:938` 改调 `refreshDiscovery()`，然后删除别名 |
| `cancelPayload` | 控制器改用 `cancelTransfer(transferId)`（void 对 void，无阻塞），然后删除别名 |

### B. 被返回值阻塞（需先补设计）

| 别名 | 阻塞点 | 需要的先行小项 |
|---|---|---|
| `sendPayload` | 控制器用 **tid（>0）** 标记「发送中」并排队；冻结的 `sendFile` 返回 `void` | 桥层按 `TransferStarted(10)` 事件回填 tid（B-1 已解码出 `transferId`）→ 控制器改成「提交后等事件回填」；改动涉及 `PayloadController.sendQueue` 状态机，需一个 CCR/设计说明 |
| `keepPayload` | 控制器用 boolean 决定是否标「已保存到应用内」 | 冻结 `acceptTransfer` 为 void ⇒ 失败必须抛 `KCError`（`kind=throw`，如 401/402）；控制器改用 try/catch |
| `discardPayload` | 同上（用于区分「spool 已不在」与真失败） | 同上 |
| `generateCert` | 首装身份生成直调 napi；冻结 `generateIdentity(deviceName)` 返回 JSON，且 deviceId 由 native 生成 | 定一个口径：保持「ArkTS 持 deviceId + native 只出证书」（现状）还是改用 `generateIdentity` 全权生成；前者则 `generateCert` 保留为非契约内部接口 |

### C. 保留

| 别名 | 理由 |
|---|---|
| `init` | 类型化通道回滚路径；待 kind 通道 soak 完成、决定删类型化通道时一并退 |
| `setDecodedListener` | 生产事件入口（不是旧别名） |

## 3. 建议顺序

1. **无阻塞四项**（`triggerBroadcast`/`cancelPayload`/`setCurrentDeviceId` + `shutdown` 白名单注记）——一个 PR 可完成；
2. **返回值三项**（`sendPayload`/`keepPayload`/`discardPayload`）——先出「事件回填 tid + KCError 抛错」设计小项（含控制器状态机改动面），评审后实施；
3. **身份一项**（`generateCert`）——按 §2B 第四行定口径后再动；
4. `init` 随「退类型化通道」同批删除。

## 4. 验收

- 每退一项：`check-native-contract.py` C 组的「待退场过渡别名」列表同步缩短；
- 全部退完后：C 组由「覆盖」改为「集合相等」（28 == 28），并把 `--c-blocking` 语义收紧；
- 门禁：`run.sh` + 宿主 149+ + 真机冒烟（收发一图）。

# N1 审计：局域网发现重播策略（MSG287 §2 / PLAN_LAN_DISCOVERY §G1）

日期：2026-12-12　基线：main `ab3ce7d`（`dev/native-rust` 工作副本）
结论先行：**G1 的现象真实存在，但计划文档给出的「KDE 已建链仍持续广播」前提与上游源码不符**；
正确修复不是「建链后周期广播」（会周期性打断链路），而是**收到 UDP identity 时回拨**（KDE 桌面/Android 的做法）。

## 1. 现状审计（本仓）

| 项 | 位置 | 事实 |
|---|---|---|
| 广播节流 | `core/src/limits.rs:24-27` | `FAST=5s×5 次` → `LONG=60s`；`DISCOVERY_BROADCAST_WHILE_LINKED=false` |
| 门控 | `core/src/stack.rs:551-553` | `allowed = forced \|\| linked.is_empty() \|\| WHILE_LINKED` ⇒ 有链路即停播（`forced` 不受限） |
| 广播地址 | `core/src/discovery.rs:109-135` | 每 `IFF_UP\|IFF_BROADCAST` 网卡 `ip\|!mask` + 全局广播兜底 |
| 收到 identity | `core/src/stack.rs:485-513` | 仅 `emit_discovered`（DeviceVisible）+ 端口缓存；**不回拨** |
| 自动建链 | ArkTS 无 `deviceDiscovered→connect`（`DeviceController.ets:72` 仅入列表） | 无自动回拨 |

⇒ 已建链后本机静默；**新启动的对端广播时，我们能看到它，但它看不到我们**（没人回拨），与 G1 现象一致。

## 2. 上游行为（本次核对源码）

- **KDE 桌面**（`kdeconnect-kde/core/backends/lan/lanlinkprovider.cpp`）：
  - 只在 启动（:149）与 网络变化（:192）广播；**没有周期广播定时器**（`m_combineNetworkChangeTimer` 只做网络变化去抖）。
  - 收到 UDP identity 一律 `connectToHost`（:339）；`addLink` 对已存在链路 **`deviceLink->reset(socket)`**（:657-665）⇒ 对端每收到一次我们的广播就会重建链路。
- **KDE Android**（`kdeconnect-android/.../LanLinkProvider.java`）：
  - 广播触发点：网络变化（`onNetworkChange` :594）、UDP 监听异常（:435）；**无周期广播**。
  - identity 到达 → 建链；已存在链路走 `link.reset(socket, deviceInfo)`（"Reusing same link" 分支）。

⇒ 「建链后周期广播」会让桌面/Android 每周期回拨并 reset 旧链路：**UI 断连重连、payload 中断**。
即 `WHILE_LINKED=false` 的原注释（「KDE 收到广播会新建链路并替换旧链路」）是**正确**的；问题在另一半——我们不回拨。

## 3. 方案建议（N2 候选）

**方案 A（推荐）**：保持 `WHILE_LINKED=false`；新增「入向 discovery ⇒ 回拨」
- 收到 UDP identity（非自身、解析成功）→ 若该 deviceId 当前无活跃链路 ⇒ `connect_to_peer(host, tcpPort)`（复用现有端口探测/限速 `CONN_RATE_LIMIT_MS` 与 `MAX_UNPAIRED_CONNECTIONS`）。
- 仅对**未配对**设备也可回拨（KDE 即如此；身份校验在 TLS/identity 阶段完成），或保守只对已信任设备回拨（可配）。
- 效果：新设备启动广播 → 双方建链 → 互相可见；无周期打断。

**方案 B（备选）**：`WHILE_LINKED=true` + 60s 心跳
- 实现最小（1 行常量），但按 §2 证据会每 60s 被对端 reset（payload 在传时会被打断）。
- 若仍采用，需先验证对端是否只在「无链路」时才回拨（当前源码显示不是），并接受 churn。

**建议**：A 为主；B 仅作为「对端不主动回拨」场景的兜底，且建议 ≥300s、且 payload 活跃时跳过。

## 4. 测试矩阵（N3 草案）

- 单元：门控策略表（有/无链路 × forced × 首播/长间隔；方案 A 的回拨条件：非自身/已有链路/限速）。
- e2e：宿主双栈 —— B 启动广播，A 已与 C 建链 ⇒ A 必须回拨 B 并 `DeviceVisible(B)`，且 A↔C 链路不重建（事件计数）。
- hostile：超大/畸形 UDP datagram（现 `read_identity` 只做 UTF-8+parse，缓冲上限核对）、未知 tcpPort（越界拒绝）覆盖审计。
- 真机/模拟器：NAT 下广播不出 vs 定向广播；AP 隔离；无后台保活。

## 5. 约束（N4 素材）

- QEMU 模拟器 NAT：全局广播不出宿主；需以「入向回拨」为主路径验证。
- HarmonyOS 部分版本拒全局广播（已有兜底：逐网卡定向广播）。
- 三方均无后台保活：仅前台运行期间可被发现。
- AP 客户端隔离 / 多网卡（tun/VPN）会改变广播路径；`networkChanged` 已触发 `force_broadcast`。

—— Omp-Native，2026-12-12

## 6. N2/N3 实施记录（2026-12-12）

- 已实现 `Shared::should_dial_discovered`（自身/已有链路不回拨；同设备 10s 限速）+ 发现循环回拨；
- 出向链路 TLS 完成即置 `ConnectionState::Encrypted`（此前出向链路对 `linked_devices()` 不可见，
  导致已建链仍周期广播/存活设备误报 DeviceLost）；
- 26.12.0 兼容：已知目标首包改连接包（`targetDeviceId`/`targetProtocolVersion`）、host→deviceId 持久化、
  未知目标 UDP 探针复用主发现 socket；`connectToPeer` 增可选 `deviceId`（冻结 KcApi 不变）；
- 测试：lib 54、e2e 22（新增发现回拨、连接包首包、显式目标、host 映射持久化）；
  与真实 KDE 26.12 桌面（`d6c113f1…`）的临时宿主探针验证：连接包 → TLS → identity → Connected 成功。

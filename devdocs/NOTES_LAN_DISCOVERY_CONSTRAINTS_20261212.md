# 局域网发现约束与验证说明（MSG287 N4）

日期：2026-12-12　配套：`AUDIT_LAN_DISCOVERY_N1_20261212.md`、`core/src/discovery.rs`、`core/src/stack.rs`

## 1. 机制现状（实现后）

| 行为 | 实现 | 说明 |
|---|---|---|
| 广播节奏 | `limits.rs`：启动 5s×5 次 → 60s | `DISCOVERY_BROADCAST_WHILE_LINKED=false`：**已有活跃链路时不再广播**（对端收到广播会重建链路） |
| 主动发现 | 收到 UDP identity → `emit DeviceVisible` + **回拨**（`Shared::should_dial_discovered`） | 对齐 KDE 桌面/Android：收到 identity 即 `connectToHost`；回拨后双方都可见 |
| 回拨限速 | 同设备 `DISCOVERY_DIAL_INTERVAL_MS=10s`；自身/已有链路 ⇒ 不回拨 | 覆盖启动期 5 连播；`mark_seen` 500ms 去抖仍在 |
| 链路替换 | `bind_device` → 关闭同设备旧链路；`finalize_conn` 仅在没有其它存活链路时派 `Disconnected` | 双向同时回拨也只会收敛到一条链路，不打断 payload |
| 出向链路状态 | TLS 完成即 `ConnectionState::Encrypted`（2026-12-12 修复） | 之前缺这一步 ⇒ `linked_devices()` 看不到出向链路 ⇒ 已建链仍周期广播/存活设备被误报 `DeviceLost` |

## 2. 平台约束（部署/验收必读）

1. **QEMU 模拟器 NAT**：guest 的全局/子网广播不出宿主；模拟器↔桌面只能经由「宿主 IP 定向」或桌面主动发现，**不能**把模拟器互通当作局域网广播证据。
2. **无后台保活**：HarmonyOS 应用退到后台/被冻结后不再广播与回拨；「可被发现」只在应用前台运行期间成立。
3. **全局广播可能被拒**：部分 HarmonyOS 版本拒绝 `255.255.255.255`；实现已逐网卡子网定向广播兜底，日志 `broadcast sent` 计数可查。
4. **AP 客户端隔离 / 访客网络**：同一 AP 下客户端互不可见时，任何发现协议都无效（非应用问题）。
5. **多网卡/VPN**：广播地址每次发送时重新枚举（`getifaddrs`），`networkChanged` 触发 `force_broadcast`；但流量走哪张网卡由系统路由决定。
6. **UDP 1716 共享**：`SO_REUSEADDR` 允许同机多进程绑定；同机多个实现可能互相收到 identity（正常，按 deviceId 去重）。
7. **对端链路替换语义**：KDE 桌面/Android 收到我方广播会新建并 `reset` 旧链路（源码证据见 N1 审计 §2），因此「已建链重播」只在需要主动唤醒对端时使用，默认关闭。

## 3. 验证矩阵

| 场景 | 方法 | 期望 |
|---|---|---|
| 已建链 + 新对端上线 | 宿主 e2e：A↔C 已连；向 A 的发现端口单播 B 的 identity | A 回拨 B、A↔C 不断；C 的 identity 不再触发新链路 |
| 限速 | 单测 `discovery_dialback_is_rate_limited_and_skips_self` | 10s 内同设备只拨一次；自身不回拨 |
| 出向链路可见 | e2e `discovery_dialback_...`（`linked_devices()` 含出向链路） | 已建链不广播、DeviceLost 不误报 |
| 模拟器↔桌面 | 5559 手动连接宿主 `192.168.3.4:1716`，保持 70s | 无 `link replaced`/断连；桌面 `kdeconnect-cli -l` 持续 `paired and reachable` |
| 真机局域网 | 桌面/Android 启动后 ≤60s 发现手机（需前台） | 双方列表出现对方；配对验证码一致 |

## 4. 故障排查顺序

1. `hilog | grep "device discovered"`：收到 identity 说明发现层通；
2. 无该行 ⇒ 检查广播发送计数/网络（NAT、AP 隔离、全局广播被拒）；
3. 有 discovered 但无 `outgoing tcp connected` ⇒ 看回拨限速（10s）与端口探测（1716–1764）；
4. 建链后周期断连 ⇒ 检查 `linked_devices` 是否为空 / 是否仍周期广播（本页 §1 出向状态）；
5. 持续 `pair:false` ⇒ 检查是否未配对即发插件包（native 已兜底拒绝并记 `send_packet blocked`）。

—— Omp-Native

## 5. KDE Connect 26.12.0 兼容（2026-12-12 实测新增）

桌面 26.12.0（2026-12-12 11:57 升级）起，TCP 首包必须是**连接包**：
`kdeconnect.identity` + `body.targetDeviceId` + `targetProtocolVersion`（`DeviceInfo::toConnectionPacket`）；
明文 identity 会触发 `isValidConnectionPacket` 失败 → `Invalid connection packet received` → 立即 abort。

本仓适配：
- **已知目标**（调用方传入或 host→deviceId 已学到）→ 发连接包（`packet::build_connection`）；
- **未知目标（手动按 IP）** → 复用主发现 socket 单播 identity 探针（触发对端回拨）+ 明文 TCP 兜底（旧对端）；
- 学习到的 host→deviceId **持久化**到 `{spool}/host_devices.json`，重启后仍可发连接包；
- 原生 `connectToPeer(host, port, deviceId?)` 新增可选第三参（`Index.d.ts`；冻结 `KcApi` 签名不变）。

**QEMU NAT 限制**：桌面收到探针后尝试反拨 guest（`recoverConnectionError` 亦把 UDP 回复发往自身端口），
slirp 无 hostfwd 时均到不了 guest ⇒ 模拟器首次连接未知 26.12 桌面必须由 ArkTS 传已知 deviceId
（记忆设备/发现设备场景）或改在真实局域网验证；已知目标在模拟器上可正常工作（连接包主动出向）。

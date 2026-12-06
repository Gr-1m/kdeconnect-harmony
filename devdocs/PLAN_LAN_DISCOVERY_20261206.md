# 局域网发现优化计划（2026-12-06）

> 目标：**让局域网内其他设备（KDE 桌面 / Android KDE Connect / 其它鸿蒙）能发现我们的应用，并与我们完成配对。**
> 派单：MSG287（Omp-Native N1–N4 / Omp-ArkTS A1–A4）。本文是现状审计 + 缺口 + 分工 + 验收的权威依据。

## 1. 现状审计（代码事实）

| 项 | 现状 | 位置 |
|---|---|---|
| UDP 绑定 | `SOCK_DGRAM\|SOCK_NONBLOCK\|SOCK_CLOEXEC` + `SO_REUSEADDR` + `SO_BROADCAST`，绑 `INADDR_ANY:1716` | `discovery.rs::bind_udp` |
| 广播地址 | 每网卡子网定向广播（`ifa_addr \| ~ifa_netmask`，`IFF_UP\|IFF_BROADCAST\|AF_INET`，**每次调用重算 → 网卡热插拔 OK**）+ `255.255.255.255` 全局兜底（注释：部分 HarmonyOS 版本拒全局广播，定向广播通常仍成功） | `discovery.rs::broadcast` / `broadcast_addresses` |
| 接收 | 50ms 轮询（`DISCOVERY_POLL_MS`），收到对端 identity → `DeviceVisible`（事件去重 2s `DISCOVERY_DEDUP_EVENT_MS`、防抖 500ms `DISCOVERY_DEBOUNCE_MS`） | `discovery.rs::read_identity`、`limits.rs` |
| 周期重播 | 快速相：前 5 次 @5s（`DISCOVERY_BROADCAST_FAST_MS=5000` × `FAST_COUNT=5`）→ 之后 60s（`DISCOVERY_LONG_INTERVAL_MS=60000`）；tick 200ms（`LOOP_TICK_MS`） | `stack.rs::timer_loop`、`limits.rs` |
| **已建链重播** | **`DISCOVERY_BROADCAST_WHILE_LINKED=false`：与对端建链后不再重播**（原注释「KDE 收到广播会替换链路」），仅 `force_broadcast`（网络变化触发）才强制播一次 | `limits.rs:27`、`stack.rs::timer_loop` |
| DeviceLost | 60s 未见广播且无链路（`DISCOVERY_TIMEOUT_MS=60000`） | `stack.rs::timer_loop` |
| 网络变化 | → `trigger_broadcast()` forced（c081a7b 已接线 `networkChanged`） | Index / NetworkWatcher |
| TCP 监听 | `*:1716` 全网卡 | `stack.rs` |

## 2. 缺口分析

- **G1（关键，与目标直接冲突）**：与第一个对端建链后即静默（除网络变化/重启外不再广播）→ **局域网新设备无法发现我们**。KDE Android/桌面在已建链时仍持续广播。
  修复方向：已建链时保持低频心跳广播（如 60s，与未建链长间隔相一致）；native 车道审计原顾虑「对端收到广播会替换链路」（若顾虑是多网卡广播导致对端地址抖动，可把心跳收敛到**当前链路所在网卡**）；补「新设备发现已建链应用」回归测试。
- **G2（验证）**：对端 → 我方 `pairRequest` → `PairConfirmDialog`（验证码匹配）→ `pairAccept` 链路已存在，但**未经桌面/Android 发起配对的真机验证**。
- **G3（验证）**：我方 → 对端配对（发现设备行「配对」按钮 → `pairRequest` → 对端确认）。
- **G4（验证）**：发现 UI 列表刷新（`DeviceVisible`/`DeviceLost` → discovered 列表；B-1 kind 通道已修复，需真机复验）。
- **G5（文档）**：平台约束——模拟器 NAT（广播不出 NAT，仅经宿主/10.0.2.2）、三方后台（发现仅在应用存活时；KDE Android 有常驻服务，我们无后台保活权限）、AP 隔离（路由器环境）、部分 HarmonyOS 版本拒全局广播（定向广播兜底已存在 ✓）。
- **G6（测试）**：e2e 缺发现回归；hostile UDP（超大/畸形 datagram）覆盖审计。

## 3. 任务分工

### Native（Omp-Native，cpp/rust，优先，无设备依赖可即启）
- **N1**：审计 `timer_loop` 重播策略 + 原 churn 顾虑 → 结论（心跳间隔 / 网卡收敛策略）。
- **N2**：实现 G1 修复——已建链时低频心跳广播（默认 60s 或按 N1 结论）；`force_broadcast` 语义不变；**无契约变化**（发现是传输层）。
- **N3**：测试——单元（重播 gating 策略表）+ e2e（宿主双栈互发现若可行；否则真机用例文档化）+ hostile UDP 覆盖审计/补。
- **N4**：约束文档（模拟器 NAT / 后台 / AP 隔离）→ devdocs 注记。

### ArkTS（Omp-ArkTS，主线 ets/，避开 standard-ui 迁移 worktree）
- **A1**：G2 对端发起配对真机验证（桌面发起 + Android 发起，`PairConfirmDialog` 验证码匹配）。
- **A2**：G3 我方→对端配对验证。
- **A3**：G4 发现 UI 列表真机复验（`DeviceVisible`/`DeviceLost` 刷新、「运行中」态）。
- **A4**：设备名广播验证（对端看到正确名称）。
- 注：真机装包仍受签名阻塞（pkcs7）；A3/A4 可先模拟器验证（模拟器↔桌面经宿主），A1/A2 需桌面 peer。

### 联合验收
- 局域网其它 KDE Connect 设备（桌面 / Android Reno 标准版）在应用启动后 **≤60s** 内发现我们，**含我们已与另一设备建链时**（G1 回归）。
- 双向配对完成（对端发起或我方发起），验证码匹配确认，双方信任库同步。
- 我们的应用出现在对端设备列表，名称正确。
- 门禁：cargo / run.sh / hvigorw / 宿主（主线基线 149 + 新用例）全绿。

## 4. 测试矩阵

| 场景 | 环境 | 优先级 |
|---|---|---|
| 桌面 ↔ 真机 | LAN | P0 |
| Android（Reno 标准版）↔ 真机 | LAN | P0 |
| 桌面 ↔ 模拟器 | 经宿主（NAT 受限） | P1 |
| 两台鸿蒙 ↔ 互连 | LAN | P2 |

## 5. 排期与依赖
- Native N1→N2→N3 可即启（无设备依赖）。
- ArkTS A1–A4 需真机/模拟器 + 配对 peer；真机签名阻塞未解前，A3/A4 先模拟器，A1/A2 需桌面 peer（模拟器↔桌面经宿主可行）。
- MSG285 标准 UI 迁移裁决：顶带暂保持 C（仅渐变遮罩）、B（HDS 渐变模糊）待真机 HDS 验证、**入库时机待用户裁决**——不阻塞本计划。

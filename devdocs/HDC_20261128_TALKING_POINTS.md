# HDC 2026 现场交流清单（2026-11-28）——沉浸光感 / 侧边栏 / 近期坑

> 项目：KDE Connect 鸿蒙移植（开源、GPL-2.0-or-later，bundleName `org.kde.kdeconnect`，API 26 / Stage 模型 / ArkTS + 全 Rust native）。
> 真机：Mate 80 Pro；模拟器：ohemu QEMU（`OpenHarmony-7.0.0.105`）；SDK：商用 CLT `/opt/command-line-tools` + OpenHarmony SDK `/opt/ohos-sdk`。
> 本文只写「能拿证据说明的现象 + 想问清楚的点」，方便现场直接问。

---

## 1. 沉浸光感（Immersive Material / systemMaterial）

### 1.1 我们怎么用（现状）

| 位置 | 用法 |
|---|---|
| 产品底栏 | `HdsTabs` + `.barFloatingStyle({ barOverlap: true, barBackgroundColor: Transparent, barBackgroundBlurStyle: BlurStyle.Regular, barBottomMargin: 28, systemMaterialEffect: { materialType: hdsMaterial.MaterialType.IMMERSIVE, materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE } })` |
| 标题栏 | `HdsNavigation.titleBar({ style: { scrollEffectOpts: {...}, systemMaterialEffect: {...} } })` + `bindToScrollable(各页签 Scroller)` |
| 自绘胶囊原型 | `uiMaterial.ImmersiveMaterial({ style: ImmersiveStyle.X, materialColor, applyShadow, interactive })` + 通用属性 `.systemMaterial(...)`，经 `CommonModifier` 注入 |
| 能力探测 | `uiMaterial.isImmersiveMaterialSupported()`（仅记录日志，失败 catch 后降级毛玻璃） |

原型页（仅实验、不入路由）：`CapsuleMaterialPrototype.ets`（四档 ULTRA_THIN/THIN/REGULAR/THICK）、`CapsuleBarCompare.ets`（A 自绘胶囊+毛玻璃 / B 标准 Tabs+barFloatingStyle(systemMaterial) / C HdsTabs+systemMaterialEffect（产品路径）/ D 标准 Tabs+CommonModifier(systemMaterial)）。

### 1.2 现象（按证据）

1. **ADAPTIVE 会静默降级为无材质**：代码注释实测「`ADAPTIVE` 在部分设备/模拟器会降级为无材质」，`IMMERSIVE` 才稳定；
2. **能力探测与视觉不一致**：ohemu 上 `KDC uiMaterial supported=true`（日志），但底栏材质观感并不总是生效；真机与模拟器表现不同；
3. **自绘容器能否用系统材质不确定**：`systemMaterial` 是通用属性，我们把它挂在自绘 `Row`（胶囊）上，行为与 `barFloatingStyle` 内建的 `systemMaterialEffect` 是否**同一套实现/同样的设备门槛**，文档没写清；
4. **HDS 资源 pattern 缺失告警**（hilog）：
   `Get pattern by name error, name=hmos_hds_navigation_pattern / hmos_hds_tab_pattern / app_theme_pattern`；
5. **所有 HDS/材质 API 都带**：`The system capacity of this api 'HdsTabsController' / 'hdsMaterial' / 'barFloatingStyle' / 'HdsNavigation' / 'HdsSideBar' / 'titleBar' / 'bindToScrollable' is not supported on all devices`（编译期 WARN）。

### 1.3 想问工程师（Q1）

1. `systemMaterialEffect.materialLevel` 的 `ADAPTIVE / IMMERSIVE / ...` 各自**在什么条件下降级**？有没有 API 能**查询实际生效的 materialLevel**（而不是只给 support 布尔）？
2. 自绘容器（非 HdsTabs/非 HdsNavigation）上 `.systemMaterial(ImmersiveMaterial)` 是否**官方支持**？与 `barFloatingStyle.systemMaterialEffect` 是否同一实现？有没有推荐的最小示例（胶囊形状 + 阴影 + 交互高亮）？
3. `isImmersiveMaterialSupported()` 返回 true 但视觉无材质时，**最可能的原因链**是什么（缺 pattern 资源？设备算力档位？背景层不满足采样条件？）
4. `hmos_hds_navigation_pattern` / `hmos_hds_tab_pattern` 这些 pattern 由谁提供？三方应用需要声明/打包什么，还是只有系统应用才有？
5. 沉浸材质的**性能成本**：连续滚动页面上大面积 material 对帧率的影响，官方推荐的替代（降级到 `backgroundBlurStyle`）阈值是什么？
6. 深色/浅色主题下 `materialColor`（我们用 `#33000000` / `$r('app.color.pill_material')`）如何取才符合 UX 规范？有没有官方的 semantic color？

---

## 2. 侧边栏 / 抽屉（HdsSideBar + HdsNavigation）

### 2.1 我们怎么用（现状）

| 形态 | 实现 |
|---|---|
| 平板/折叠（Embed） | `HdsSideBar` + `sideBarPanelBuilder`（内容组件 `SideBarPanelHost`） |
| 手机（Overlay 抽屉） | 自绘 `DrawerOverlay`（Stack 覆盖 + 半透明遮罩 + 手势/点击关闭） |
| 数据同步 | 侧栏面板子树被 HdsSideBar **缓存**，父级重跑不重建 ⇒ 全部状态走 `AppStorage` + `@StorageLink/@StorageProp`（`sideConnectedList` 等快照键） |
| 展开态 | `sideBySide`（Embed）与 `drawerOpen` 两套状态；平板首次测量「视觉已展开但状态仍 false」时做对齐补偿 |

### 2.2 现象（按证据）

1. **`sideBarPanelBuilder` 子树缓存**：父组件重跑不会重新求值 builder ⇒ 「抽屉内容随页签切换」只能靠宿主内条件渲染 + AppStorage 刷新数据（`DESIGN_TAB_DRAWER_REFACTOR_20261022.md §3.1` 已记录）；
2. **Embed 状态回写不一致**：平板首次测量后 `HdsSideBar` 视觉已展开，但其内部状态仍是收起；我们靠 `onAreaChange` 里补偿（`Index.ets` L847 注释）；
3. **平台能力告警**：`HdsSideBar`/`HdsNavigation`/`titleBar`/`bindToScrollable` 均报 `not supported on all devices`；
4. **`HitTestMode.Block` 语义坑（真机事故）**：把 `Block` 挂在容器上（想让整行可点）会**屏蔽子节点**，而容器的 `onClick` 又挂在子 Button 上 ⇒ 按钮点了没反应。最后改成「热区收缩到标题行 + 去掉 Block」；
5. **List 化破坏 Scroll 高度语义**：发现设备区原是 `Scroll`，改 `List` 后嵌套高度语义失效（`DESIGN_TITLEBAR_IMMERSIVE_deveco.md` §3 R2）；
6. **OpenHarmony 镜像上 HDS 直接不可用**：`Index.ets` 顶部静态导入 `@kit.UIDesignKit` ⇒ 模块加载 `SyntaxError: '@hms:hds.hdsBaseComponent' does not provide an export name 'HdsTabsController'` ⇒ **白屏**（进程在、native 不初始化），且**静态导入无法运行期 catch**。

### 2.3 想问工程师（Q2）

1. `HdsSideBar` 的 `sideBarPanelBuilder` 是否有**受支持的刷新方式**（换 key/id？显式 invalidate？）——我们只能用 AppStorage 传数据，**不能换结构**；官方推荐的「同一侧栏内随页签切换内容」写法是什么？
2. 平板/折叠屏上 `HdsSideBar` 的展开态**权威来源**是哪个（`SideBarContainer` 的 `showSideBar`？`onChange` 回调？）——目前我们只能靠 `onAreaChange` 猜；
3. `HdsNavigation` + `HdsSideBar` 的**官方抽屉范式**是什么？我们在手机端自绘 Overlay（Stack+遮罩），是否应该用某个官方组件（`bindSheet`/`Navigation` 的 `mode`？）；
4. `not supported on all devices` 的告警：**运行时是会 no-op、降级还是抛异常**？有没有 API 能查询「本设备是否支持该能力」再决定 UI（而不是编译期 WARN）？
5. `HitTestMode.Block` 的官方语义确认：是「本级响应 + 屏蔽子节点」吗？如果希望「整行可点 + 内部按钮仍可点」，官方推荐写法是（去掉 Block + 热区只覆盖空白区？`HitTestMode.Transparent`？）
6. 侧栏 + 整页滚动的组合：`bindToScrollable` 对每个页签的 Scroller 是否有数量/生命周期约束（我们 4 个页签各持一个 Scroller）？
7. 折叠屏展开/折叠切换时，`HdsSideBar` 的 Embed↔Overlay 切换官方建议如何做（我们目前在 `onAreaChange` 里按宽度阈值切 `sideBySide`）？

---

## 3. 其它近期踩到的问题（附一句想问）

| # | 现象 | 想问 / 备注 |
|---|---|---|
| 3.1 | **三方应用无法读取其它应用通知**：`notificationSubscribe.subscribe/subscribeNotification` 需 `NOTIFICATION_CONTROLLER` / `NOTIFICATION_SYSTEM_SUBSCRIBER`，调用报 201/202（系统接口） | 有没有**合规的第三方路径**（通知监听 ACL？HMS Push？系统签名白名单？）——桌面 KDE Connect 的「手机通知同步」依赖此能力 |
| 3.2 | `notificationManager.requestEnableNotification` 只接受 **`UIAbilityContext`**，页面 `getUIContext().getHostContext()` 静态类型是 `Context`，需强转 | 是否预期？页面里取 `UIAbilityContext` 的推荐方式？ |
| 3.3 | **系统分享接收**：`aa start -A ohos.want.action.sendData -t general.file` 能拉起我们的 EntryAbility（`share want received`），但 `systemShare.getSharedData(want)` 报 **1003703001 Parse data failed**（非真实分享会话） | 用 `aa start` 能否构造出可解析的分享数据（参数形状）？`SharedRecord` 的 `title/label/content` 在什么场景出现？ |
| 3.4 | 分享注册要求 `uris` **按 UTD 穷举**（`general.image/text/file` + `maxFileSupported`），`scheme` 是预留字段 | 「其它任意文件」用 `general.file` 是否覆盖全部？`maxFileSupported=0` 是否等于不支持？ |
| 3.5 | HDS/HMS 与 OpenHarmony 镜像：**静态 import 无法降级**，模拟器白屏 | 官方对「同一 HAP 在 OpenHarmony 设备上运行」的立场？是否提供 HDS 的可选依赖/能力探测（编译期）？ |
| 3.6 | **HUKS 私钥不可导出**，而系统 `TLSSocket`/证书只接受 PEM 私钥文件 | 官方推荐的「密钥不出 TEE + 自建 TLS」方案（cryptoFramework 回调？还是必须接受导出）？ |
| 3.7 | `aa test` **要求应用已在运行**，否则 `TestFinished-ResultCode: -2`（0 用例） | 是否有非交互的官方做法（先 `aa start` 已是我们的 workaround）？ |
| 3.8 | `uitest uiInput text` 是**追加**语义（连续输入会拼串） | 如何先清空输入框？有无「设置文本」而非「输入」的接口？ |
| 3.9 | 全局 `px2vp` 在 API 26 废弃，需 `getUIContext().px2vp()` | 页面外（非 UI 线程/无 UIContext）如何换算 vp↔px？ |
| 3.10 | 商用 CLT 的 `codelinter` 对 OpenHarmony SDK 工程直接拒绝（类型门禁），**lint 不可用** | 纯 CLI 环境（无 IDE）跑官方 lint 的受支持路径？ |
| 3.11 | 后台保活：`backgroundTaskManager.requestSuspendDelay` 分钟级即被 `OnAppFrozen` 冻结；`KEEP_BACKGROUND_RUNNING` 首次申请被驳回 | 长连接类应用（消息/文件传输）官方推荐的后台策略（长时任务？前台服务？） |
| 3.12 | 嵌套滚动：`Scroll` 内套 `List` 的高度语义（改 List 后高度失效） | 整页滚动 + 列表的官方组合写法（`List` + `nestedScroll`？`Scroll` + `List` 固定高度？） |

---

## 4. 现场速查（10 个问句，可直接照着问）

1. `systemMaterialEffect` 的 `ADAPTIVE` 在什么条件下降级？能否查询**实际生效档位**？
2. 自绘胶囊容器（非 HdsTabs）用 `.systemMaterial(ImmersiveMaterial)` 是否官方支持？有无最小示例？
3. `hmos_hds_tab_pattern` / `hmos_hds_navigation_pattern` 由谁提供，三方应用如何补齐？
4. `HdsSideBar.sideBarPanelBuilder` 有没有受支持的**重新求值**方式（换 key/invalidate）？
5. 平板 Embed 下 `HdsSideBar` 展开态的**权威 API** 是哪个？
6. 手机端「官方抽屉范式」推荐用什么组件（替代我们自绘 Overlay）？
7. `not supported on all devices` 的 API 运行时是 no-op 还是抛错？有查询 API 吗？
8. `HitTestMode.Block` 的语义与「整行可点 + 内部按钮可点」的官方写法？
9. 三方应用获取通知（`notificationSubscribe`）有没有合规路径？
10. HUKS 密钥不出 TEE 的前提下，官方推荐的自建 TLS 方案？

---

## 5. 证据索引（现场可展示）

- 材质 A/B/C/D 对照原型：`entry/src/main/ets/pages/CapsuleBarCompare.ets`、`CapsuleMaterialPrototype.ets`
- 侧栏缓存问题记录：`devdocs/DESIGN_TAB_DRAWER_REFACTOR_20261022.md §3.1`
- 标题栏/整页滚动/嵌套滚动：`devdocs/DESIGN_TITLEBAR_IMMERSIVE_deveco.md`（§3 R2 嵌套高度、§5 标题栏材质）
- 平台能力告警原文：`hvigorw --no-daemon assembleHap` 输出（`HdsSideBar`/`HdsNavigation`/`titleBar`/`bindToScrollable`/`hdsMaterial`/`barFloatingStyle`/`systemShare` 等均报 `not supported on all devices`）
- HDS 在 OpenHarmony 镜像白屏：`AGENTS.md`「模拟器调试」节（SyntaxError `hdsBaseComponent`）
- 通知平台限制：`devdocs/PLAN_NOTIFICATION_SYNC_20261118.md §1`（含官方文档结论）
- 系统分享设计（UTD/records/aa start 试验）：`devdocs/DESIGN_SYSTEM_SHARE_20261115.md`
- 近期真机 UI 事故（HitTestMode.Block / 行内按钮点不动）：`AgentsConversion/MSG245*`、`MSG246*`

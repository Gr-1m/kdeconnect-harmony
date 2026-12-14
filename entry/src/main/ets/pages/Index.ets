// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
// OWNER(2026-12-06): 本文件（导航标题栏/顶带/底栏/侧栏按钮/菜单）由 Omp-ArkTS 车道
// （worktree kdeconnect-harmony-standard-ui, branch dev/arkts-standard-ui）维护。
// 其他 agent 请勿直接修改；如需改动/合入，请先在 AgentsConversion 发 MSG 与 Omp-ArkTS 协调。
import { KcBridge, NetConfig, CertPair, NetEvent } from '../net/KcBridge';
import { EXPECTED_CONTRACT_VERSION, contractVersionOk } from '../common/ContractVersion';
import { setEventLogSink } from '../common/EventKind';
import { formatKcError } from '../common/KcError';
import { fileLocationOf } from '../model/PayloadLogic';
import { computeLayoutMode, toggleSideBar, LayoutMode, SideBarToggle } from '../common/LayoutLogic';
import { resolveConnectTarget, ConnectTarget } from '../common/ConnectTarget';
import { util } from '@kit.ArkTS';
import { preferences } from '@kit.ArkData';
import { Context, abilityAccessCtrl, common, Permissions, bundleManager } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { display, LengthMetrics, SymbolGlyphModifier } from '@kit.ArkUI';
import uiMaterial from '@ohos.arkui.uiMaterial';
import deviceInfo from '@ohos.deviceInfo';
import { PacketRouter, RouterCallbacks } from '../net/PacketRouter';
import { PluginBase } from '../plugins/PluginBase';
import { NotificationCancelPayload, PluginEvent, ShareBatchPayload } from '../plugins/PluginEvent';
import { PeerNotificationPublisher } from '../common/PeerNotificationPublisher';
import { PluginRegistry } from '../plugins/PluginRegistry';
import { PluginHost } from '../plugins/PluginHost';
import { PingPlugin } from '../plugins/PingPlugin';
import { SharePlugin } from '../plugins/SharePlugin';
import { BatteryPlugin } from '../plugins/BatteryPlugin';
import { ClipboardPlugin } from '../plugins/ClipboardPlugin';
import { FindMyPhonePlugin } from '../plugins/FindMyPhonePlugin';
import { RunCommandPlugin, RunCommandEntry } from '../plugins/RunCommandPlugin';
import { ConnectivityReportPlugin } from '../plugins/ConnectivityReportPlugin';
import { SystemVolumePlugin } from '../plugins/SystemVolumePlugin';
import { MprisPlugin } from '../plugins/MprisPlugin';
import { RemoteInputPlugin } from '../plugins/RemoteInputPlugin';
import { MousepadInputPipeline, MousepadButton } from '../plugins/MousepadInput';
import { NotificationPlugin } from '../plugins/NotificationPlugin';
import { NotificationItem } from '../model/NotificationModels';
import { NotificationStore } from '../common/NotificationStore';
import { DeviceItem, BatteryItem, RememberedDevice } from '../model/DeviceModels';
import { PayloadTransfer, PayloadBatch } from '../model/PayloadModels';
import { MprisSnapshot } from '../model/MprisModels';
import { TrustedDevice } from '../model/TrustModels';
import { TrustStore } from '../common/TrustStore';
import { PayloadHistory } from '../common/PayloadHistory';
import { PayloadDetailDialog } from '../components/PayloadDetailDialog';
import { PairConfirmDialog } from '../components/PairConfirmDialog';
import { DeviceInfoDialog } from '../components/DeviceInfoDialog';
import { RunCommandDialog } from '../components/RunCommandDialog';
import { MprisDialog } from '../components/MprisDialog';
import { RemoteInputDialog } from '../components/RemoteInputDialog';
import { NotificationList } from '../components/NotificationList';
import { NotificationHelper } from '../common/NotificationHelper';
import { NetworkWatcher } from '../common/NetworkWatcher';
import { colorModeOf, languageOf, LANG_SYSTEM, THEME_FOLLOW_SYSTEM, systemDeviceName } from '../common/AppSettings';
import { DevicesTab } from '../components/DevicesTab';
import { SideBarPanelHost } from '../components/SideBarPanelHost';
import { FilesTab } from '../components/FilesTab';
import { SettingsTab, PluginSwitchRow } from '../components/SettingsTab';
import { LogsTab } from '../components/LogsTab';
import { PairSession } from '../state/PairSession';
import { PluginEventBus } from '../state/PluginEventBus';
import { MprisController } from '../state/MprisController';
import { PayloadController, SendJob } from '../state/PayloadController';
import { SettingsController, SettingEntry } from '../state/SettingsController';
import { PluginEventHandlers } from '../state/PluginEventHandlers';
import { DeviceController } from '../state/DeviceController';
import { DeviceActionController } from '../state/DeviceActionController';
import hilog from '@ohos.hilog';

// timestamp 仅 pair 请求需要（KDE pair 响应体只含 {"pair": false}）
// 底部悬浮栏 Tab 定义（设备 / 文件 / 设置 / 日志[开发期]）
interface TabDef {
  label: ResourceStr;
}

// 注：超时/抽屉容量/选文件上限等常量已各归其模块
// （PairSession.ets 的超时、DrawerOverlay.ets 的 DRAWER_DEVICE_CAP、
//  DeviceActionController.ets 的 MAX_PICK_FILES），本文件不再重复定义。

// 注（CodeArts MSG45 §1 授权清理）：`code=110` 有界重试已按裁定 #15 撤除，它遗留下的
// `SendJob.attempt` 字段与 `PAYLOAD_ERR_HANDSHAKE_TIMEOUT` / `MAX_SEND_ATTEMPT` 两个常量在此删除 ——
// 避免"注释引用已不存在的常量"。若将来要恢复重试，依据见 DevEco MSG38（待 native 阶段诊断数据定位）。

@Entry
@Component
struct Index {
  @State status: string = 'booting';
  // 通知/日志工具（阶段 3 批次 1 步骤 5c ⇒ common/NotificationHelper.ets）：日志缓冲与节流、
  // 提示文案映射全在模块里；页面只负责注入（resText/showToast/setNoticeKey/logTabVisible）与渲染。
  // logStore（@Observed）由页面转交给 LogsTab 的 @ObjectLink —— 写它只重建 LogsTab，不重建页面其余部分。
  private notify: NotificationHelper = new NotificationHelper();
  // 局域网发现：网络变化监听（阶段 3 批次 1 步骤 5d ⇒ common/NetworkWatcher.ets）
  private netWatcher: NetworkWatcher = new NetworkWatcher();
  @State currentTab: number = 0;
  // 事件日志开关 `debugEventLog` 已清理（2026-10-08，依 CodeArts MSG129 §1-5）：
  // 其分支随 `faf3f1d` 消失后已成死字段 ⇒ 删除，保留"恒记轻量事件摘要"现状（见下方 console.info）。
  // 卡片忙碌态【补丁·待优化】（用户 2026-09-16 提案 / CodeArts MSG6-7 批准）：
  // 点击卡片后该卡片短期内不接受再次点击，等「弹窗已弹出」或「功能已执行」再恢复；
  // 5s 保险丝兜底（日志区分 fired by event / fired by timeout）。仅逻辑，不改视觉。
  @State cardBusyKey: string = '';
  private cardBusyTimer: number = -1;
  @State settingsController: SettingsController = new SettingsController();
  @State systemName: string = '';
  @State isWide: boolean = false;
  // 横屏判定（宽 > 高）
  @State isLandscape: boolean = false;
  // 并排侧栏模式：**仅横屏宽屏**（左侧栏常驻 30%）；竖屏（含平板竖屏）一律走汉堡 + 抽屉
  @State sideBySide: boolean = false;
  // 顶带(状态栏+标题栏)毛玻璃渐显进度:0=静止全透明,1=完全显示(由列表滚动偏移驱动)。
  @State topBandProgress: number = 0;
  // S2 §3.5：接收文件自动保存开关。真源放在 AppStorage，供「文件页侧边栏」开关双向绑定；
  // 页面 @Watch 负责同步到控制器（运行时门控）并持久化到 Preferences。
  @StorageLink('autoSaveFiles') @Watch('onAutoSaveFilesChanged') autoSaveFiles: boolean = true;
  // CCR-5：接收前确认（offer 模式）+ 自动接受超时。真源放 AppStorage（文件页侧栏开关双向绑定）；
  // 页面 @Watch 负责持久化 + 在 native start 之后调用 setAcceptMode/setAutoAcceptSec。
  @StorageLink('offerMode') @Watch('onOfferModeChanged') offerMode: boolean = false;
  @StorageLink('autoAcceptSec') @Watch('onAutoAcceptSecChanged') autoAcceptSec: number = 10;
  // 记住的设备详情弹窗（点击 remembered 列表行触发）
  @State rememberedDetail: RememberedDevice | undefined = undefined;
  // 信任变更后的页面镜像（驱动 DevicesTab 的 @Prop 刷新；与侧栏 AppStorage 快照同源）
  @State rememberedView: RememberedDevice[] = [];
  @State immersiveSupported: boolean = false;
  @State deviceController: DeviceController = new DeviceController();
  @State drawerSectionByTab: number[] = [0, 0, 0, 0];
  private actionController: DeviceActionController = new DeviceActionController();
  // 连接/配对会话状态机（阶段 2 拆分 ⇒ state/PairSession.ets）：状态与副作用分离，本页只装配 + 转发 + 渲染。
  //   stage: connecting=连接中（**只有 toast，不弹模态**）；prompt=配对确认弹窗（两侧共用，显示验证码）；
  //          awaiting=已发配对帧，等对端确认
  // 副作用（发包/连对端/提示/日志/配对态收敛）全部经下面注入的回调走页面既有实现。
  @State pairSession: PairSession = new PairSession();
  // 插件事件路由表（阶段 2 步骤 4，state/PluginEventBus.ets）：本批先加字段，装配在下一步。
  private eventBus: PluginEventBus = new PluginEventBus();
  // 远程输入（阶段4 方向B）：入口 = 第 6 个功能卡片（DevicesTab 已有 `remote_input`），载体 = 全屏对话框
  // （AtomCode MSG134 §三.1 裁决的入口形态）。
  @State remoteInputOpen: boolean = false;
  @State remoteInputReady: boolean = false;   // 对端 `kdeconnect.mousepad.keyboardstate` 的 state
  @State remoteInputDeviceId: string = '';
  // 该设备的触控板输入管线（增量换算 + 合并节流，输出到 RemoteInputPlugin 的 sink）；
  // 仅在对话框打开期间持有 ⇒ 关闭即释放，不跨设备串用。
  private remoteInputPipeline: MousepadInputPipeline | undefined = undefined;
  // 通知读取（阶段4 方向C / A2）：store 由**页面持有**（插件只上抛类型化事件，不持 UI 状态）。
  // 会话内存储、不持久化、每设备上限 50 条（见 common/NotificationStore.ets）。
  private notificationStore: NotificationStore = new NotificationStore();
  // N2：对端通知 → 系统通知栏（发布/取消；Kit 调用集中在 Publisher 内）
  private peerNotifier: PeerNotificationPublisher = new PeerNotificationPublisher();
  // 顶部临时提示（连接中/连接成功/连接失败/配对成功…）
  @State noticeKey: string = '';
  // 手机窄屏侧栏抽屉：**必须在根 Stack（全屏）渲染**——放在内容区会因 padding(16) 内缩，
  // 表现为「面板不贴边 + 遮罩是内缩的直角暗层」（用户实测反馈）。
  // 侧栏面板数据快照（同步进 AppStorage 驱动 SideBarPanelHost）：
  @State sideConnected: DeviceItem[] = [];
  @State sideDiscovered: DeviceItem[] = [];
  // 拉开/收起抽屉时同步一次（用户拉开抽屉 = 本次要修的场景）
  @State @Watch('onDrawerStateChanged') drawerOpen: boolean = false;
  // 平板 Embed 下侧栏是否由用户主动收起。
  private sidebarUserClosed: boolean = false;
  // 抽屉里「展开 ⌄」只用于**已连接设备列表**（对齐参考稿「我的产品」：先露前几个，点开看全部）
  @State drawerExpanded: boolean = false;
  private noticeTimerId: number = -1;
  // 点击/发包限频（key = "设备:动作" → 上次触发时刻）。手机实测：卡片点太快会连发网络请求 +
  // 连开弹窗，叠加重渲染直接把主线程压死（THREAD_BLOCK_3S/6S → 点击无响应）。
  private actionGateMs: Map<string, number> = new Map();
  // 音量 Slider 的「用户是否真在拖」标志（已随 MprisDialog 下沉，页面不再持有）
  // 插件推来的展示项（目前：电量）
  @State batteryItems: BatteryItem[] = [];
  @State runCommands: RunCommandEntry[] = [];
  @State runCommandDeviceId: string = '';
  @State runCommandDialogOpen: boolean = false;
  @State mprisController: MprisController = new MprisController();
  @State payloadController: PayloadController = new PayloadController();
  private pluginHandlers: PluginEventHandlers = new PluginEventHandlers();
  // 状态栏 / 导航栏安全区高度（EntryAbility 写入，单位 px）
  @StorageProp('statusBarHeightPx') statusBarHeightPx: number = 0;
  @StorageProp('navBarHeightPx') navBarHeightPx: number = 0;
  // 沉浸光感底栏：标准 Tabs + barFloatingStyle（悬浮胶囊 + uiMaterial.ImmersiveMaterial，API 26）。
  // 卡片等非 TabBar 区域不在沉浸光感生效范围，仍走 card_bg。
  private tabsController: TabsController = new TabsController();
  // 标题栏圆形按钮（侧栏开关 / 四点菜单）共用的沉浸材质：REGULAR + 阴影 + 形变 + 光感反馈。
  private headerBtnMaterial: uiMaterial.ImmersiveMaterial = new uiMaterial.ImmersiveMaterial({
    style: uiMaterial.ImmersiveStyle.REGULAR,
    applyShadow: true,
    interactive: true,
    lightEffect: {}
  });
  // 各页签整页滚动器：由页面持有，供整页 List 承载滚动。
  private deviceScroller: Scroller = new Scroller();
  private filesScroller: Scroller = new Scroller();
  private settingsScroller: Scroller = new Scroller();
  private logsScroller: Scroller = new Scroller();
  private deviceId: string = '';
  private certPem: string = '';
  private keyPem: string = '';
  private router: PacketRouter | undefined = undefined;
  // AP-4 插件框架：注册表驱动，每设备一份实例
  private pluginRegistry: PluginRegistry = new PluginRegistry();
  private pluginHost: PluginHost | undefined = undefined;
  private pageShown: boolean = false;
  private settingsLoaded: boolean = false;
  private settingsApplied: boolean = false;
  private tabs: TabDef[] = [
    { label: $r('app.string.tab_devices') },
    { label: $r('app.string.tab_files') },
    { label: $r('app.string.tab_settings') },
    { label: $r('app.string.tab_logs') }
  ];

  // 构建计数（V2 试点硬指标取证点；每 20 次一行）
  private pageBuilds: number = 0;

  onDidBuild(): void {
    this.pageBuilds++;
    if (this.pageBuilds > 0) {
      console.info(`KDC builds page=${this.pageBuilds}`);
    }
  }

  async aboutToAppear(): Promise<void> {
    this.initImmersiveMaterial();
    this.detectScreenWidth();
    // 侧栏面板初始数据快照（之后由抽屉开合 @Watch 的 onDrawerStateChanged 继续同步）
    this.syncSideBarLists();

    // 优先取 UI host context（getContext 已弃用）；页面级 aboutToAppear 时必然可用
    const hostCtx: Context | undefined = this.getUIContext().getHostContext();
    if (hostCtx === undefined) {
      this.status = 'no host context';
      return;
    }
    const ctx: Context = hostCtx;

    // N2：系统通知栏发布器（授权只请求一次；插件开关关 ⇒ 不发）
    this.peerNotifier.setContext(ctx as common.UIAbilityContext);
    this.peerNotifier.logStore = this.notify.logStore;
    this.peerNotifier.pluginEnabled = (): boolean => this.settingsController.isPacketEnabled('kdeconnect.notification');

    let deviceId: string = '';
    let certPem: string = '';
    let keyPem: string = '';
    try {
      const pref = await preferences.getPreferences(ctx, 'kdeconnect');
      deviceId = String(await pref.get('deviceId', ''));
      // 已接收文件历史：跨重启保留（与应用设置同一个 Preferences 库）
      this.payloadController.history = await PayloadHistory.load(ctx);
      // 【MSG217 现象 A】**不再**把 history 播种进 payloads：native 的 payloadTransferId 重启后从头计数，
      // 播种会让新传输（tid=1/2…）撞上旧历史条目并继承其 settled=true ⇒ 自动保存被整段跳过。
      // 历史只由「历史记录」分区直接读 controller.history（见 FilesTab）。
      certPem = String(await pref.get('certPem', ''));
      keyPem = String(await pref.get('keyPem', ''));
      // 设备名称：用户改过就用用户的；没改过 → 读**系统设备名称**（设置→关于本机→设备名称，回退市场名/型号）
      this.settingsController.deviceName = String(await pref.get('deviceName', ''));
      this.systemName = systemDeviceName(ctx);
      if (this.settingsController.deviceName.length === 0) {
        this.settingsController.deviceName = this.systemName;
      }
      this.settingsController.themeMode = parseInt(String(await pref.get('themeMode', '0')), 10) || THEME_FOLLOW_SYSTEM;
      this.settingsController.language = String(await pref.get('language', LANG_SYSTEM));
      this.autoSaveFiles = String(await pref.get('autoSaveFiles', '1')) === '1';
      // CCR-5：接收模式（spool 默认 = 行为不变；offer = 先确认）与自动接受超时
      this.settingsController.acceptMode = String(await pref.get('acceptMode', 'spool')) === 'offer'
        ? 'offer' : 'spool';
      const autoSecRaw: number = parseInt(String(await pref.get('autoAcceptSec', '10')), 10);
      this.settingsController.autoAcceptSec = (autoSecRaw >= 1 && autoSecRaw <= 3600) ? autoSecRaw : 10;
      this.offerMode = this.settingsController.acceptMode === 'offer';
      this.autoAcceptSec = this.settingsController.autoAcceptSec;
      // P1-3：插件默认开关的用户覆盖（单键 JSON；坏数据由 parsePluginOverrides 忽略 ⇒ 回落契约默认）
      this.settingsController.loadPluginOverrides(String(await pref.get('pluginEnabled', '')));
      this.settingsController.autoSaveFiles = this.autoSaveFiles;
      // AP-3：信任设备（含旧的 rememberedDevices 一次性迁移）—— 经 DeviceController.rehydrateTrust 统一处理
      const loaded: TrustedDevice[] = await TrustStore.load(ctx);
      this.deviceController.rehydrateTrust(loaded);
    } catch (e) {
      this.notify.log('Preferences load failed: ' + (e instanceof Error ? e.message : 'unknown'));
    }
    // 设置读取完成后再应用（否则 onPageShow 可能早于读取完成，把默认值当成当前值应用 → 表现为"重开恢复默认"）
    this.settingsLoaded = true;
    console.info(`KDC settings loaded: deviceName=${this.settingsController.deviceName} themeMode=${this.settingsController.themeMode} language=${this.settingsController.language}`);
    this.applySettingsIfReady();

    if (deviceId.length < 32 || certPem === '' || keyPem === '') {
      deviceId = util.generateRandomUUID().replace(/-/g, '');
      const cert: CertPair = KcBridge.generateCert(deviceId);
      certPem = cert.certPem;
      keyPem = cert.keyPem;
      try {
        const pref = await preferences.getPreferences(ctx, 'kdeconnect');
        await pref.put('deviceId', deviceId);
        await pref.put('certPem', certPem);
        await pref.put('keyPem', keyPem);
        await pref.flush();
      } catch (e) {
        // Persist failed, continue with in-memory values
      }
    }

    this.deviceId = deviceId;
    this.certPem = certPem;
    this.keyPem = keyPem;

    const self = this;
    try {
      // 【事件顺序不变量（P0-A3）】native 的事件回调是 async 但**我们不 await**：派发路径
      // `handleEvent → PayloadController.handlePayloadTransfer → 插件` **全程同步**，异步只出现在
      // 「发射后不管」的 IO（自动保存/导出/相册/剪贴板），其结果由幂等护栏收口：
      //   · 迟到事件不得改写终态（`late event ignored`，见 PayloadController）
      //   · 丢弃优先于保存（`save aborted: … discarded`）
      // ⇒ 因此**不引入串行队列**（参考库 docs1111/02 §12-6 自认其 R5 未解决，此处给出我们的结论与护栏）。
      // 回归用例：`PayloadController.test.ets` 的 lateProgress/lateCancelled/bytesDone/duplicateFinished/saveAfterDiscard。
      // B-1 生产切换（MSG279 §2 批准）：走 kind 通道（`setOnEvent` 解码 18 项 kind → 类型化事件）。
      // 与 `init` **运行期二选一**（native 单次注册）⇒ 回滚 = 把本行改回 `KcBridge.init(...)` 即可（类型化通道代码保留）。
      KcBridge.setDecodedListener((event: NetEvent): void => {
        self.deviceController.handleEvent(event);
        // 侧栏数据是 AppStorage 快照；设备状态变化后必须主动刷新，
        // 否则平板常驻侧栏（不经过 onDrawerStateChanged）永远是空列表。
        const t: string = event.type ?? '';
        if (t === 'deviceDiscovered' || t === 'connected' || t === 'disconnected'
          || t === 'deviceLost' || t === 'pairingRequest') {
          self.syncSideBarLists();
        }
      });
    } catch (e) {
      this.status = 'init failed: ' + (e instanceof Error ? e.message : 'unknown');
      return;
    }
    // AP-4：注册插件（能力交由 registry 汇总）+ 建插件宿主
    this.pluginRegistry.register('ping', (): PingPlugin => new PingPlugin());
    // M1 锚点：接收桌面文件。能力必须声明，否则 KDE 会收窄并拒发 share 请求。
    this.pluginRegistry.register('share', (): SharePlugin => new SharePlugin());
    this.pluginRegistry.register('battery', (): BatteryPlugin => new BatteryPlugin());
    this.pluginRegistry.register('clipboard', (): ClipboardPlugin => new ClipboardPlugin());
    this.pluginRegistry.register('findmyphone', (): FindMyPhonePlugin => new FindMyPhonePlugin());
    // P1（MSG112）：远程命令 + 网络状态上报已实现；MPRIS/远程输入/通知仅声明能力（UI 属 P2）
    this.pluginRegistry.register('runcommand', (): RunCommandPlugin => new RunCommandPlugin());
    this.pluginRegistry.register('connectivityreport', (): ConnectivityReportPlugin => new ConnectivityReportPlugin());
    // 系统音量（与 MPRIS 播放器音量分开，用户 2026-09-18 要求）
    this.pluginRegistry.register('systemvolume', (): SystemVolumePlugin => new SystemVolumePlugin());
    this.pluginRegistry.register('mpris', (): MprisPlugin => new MprisPlugin());
    this.pluginRegistry.register('remoteinput', (): RemoteInputPlugin => new RemoteInputPlugin());
    this.pluginRegistry.register('notification', (): NotificationPlugin => new NotificationPlugin());
    this.pluginHost = new PluginHost(this.pluginRegistry, (m: string): void => {
      this.notify.log(m);
    });
    // P1-3：插件默认开关接入「发出」门禁（契约键判定；不动能力广告）
    this.pluginHost.setPacketEnabledFn((pkt: string): boolean => this.settingsController.isPacketEnabled(pkt));
    const callbacks: RouterCallbacks = {
      onPairRequest: (id: string, ts: number): void => {
        // 对端发起：交给状态机（内含"双方同时发起"race 检测）；验证码由页面算好写入（字段约定）。
        this.pairSession.onPeerPairRequest(id, ts);
        this.pairSession.code = this.deviceController.computePairCode(id, ts);
      },
      onPaired: (id: string): void => {
        this.deviceController.handlePaired(id);
        this.pairSession.onPeerPaired(id);
      },
      onUnpaired: (id: string): void => {
        this.pairSession.onPeerUnpaired(id);   // 内部 reset + 回调 onUnpaired ⇒ 唯一入口，勿在页面重复调用 handleUnpaired
      },
      onPeerCapabilities: (id: string, incoming: string[], outgoing: string[]): void => {
        this.loadPlugins(id, incoming, outgoing);
      },
      onPluginPacket: (id: string, packetType: string, body: Object): boolean =>
        this.dispatchPluginPacket(id, packetType, body)
    };
    this.router = new PacketRouter(this.deviceId, this.settingsController.deviceName, 'phone',
      (msg: string): void => {
        this.notify.log(msg);
      }, callbacks);
    // B-2：配对原语的 native 实现（router 只做协议状态机，帧由 native 构造）
    if (this.router !== undefined) {
      this.router.pairAccept = (deviceId: string): boolean => KcBridge.acceptPair(deviceId);
      this.router.pairReject = (deviceId: string): boolean => KcBridge.rejectPair(deviceId);
      this.router.pairRequest = (deviceId: string, ts: number): boolean => KcBridge.requestPair(deviceId, ts);
    }
    // 阶段 2 接线：把会话状态机的副作用接回页面既有实现（状态机自身不碰 I/O/UI/持久化）。
    this.pairSession.onLog = (m: string): void => { this.notify.log(m); };
    this.pairSession.onNotice = (kind: string, detail: string, isError: boolean, code: number): void => {
      this.notify.showNotice(kind, detail, isError, code);
    };
    // ★ 发包走 PacketRouter（不按 §3.6 用裸 native.sendPacket）：
    //   router.acceptPair 会回调 onPaired ⇒ 页面 handlePaired 负责 trusted 登记与证书钉扎，绕开就丢 trust 落盘。
    this.pairSession.sendPair = (id: string, pair: boolean, withTs: boolean): boolean => {
      if (this.router === undefined) {
        return false;
      }
      // B-2：三条路径都经 router 的原语 seam（Index 只负责装配，不拼 body）
      if (!pair) {
        this.router.rejectPair(id);
        return true;
      }
      if (withTs) {
        // 本侧发起：带弹窗固定 timestamp 的请求帧（native `requestPair(deviceId)` 自选 ts ⇒ 验证码会不一致，
        // 待 native 提供 `requestPair(deviceId, timestamp)` 后改走 seam；见 PacketRouter.requestPair 注释）
        return this.router.requestPair(id, this.pairSession.timestamp);
      }
      return this.router.acceptPair(id);
    };
    this.pairSession.connectToPeer = (id: string, name: string, host: string, port: number): boolean => {
      try {
        // 26.12+：TCP 首包必须是 connection packet（targetDeviceId）。目标已知则只走 targeted；
        // 解析不到目标（如手输未知 IP）才回退旧 API——旧桌面仍兼容，26.12 下由 native 的
        // host→deviceId 缓存兜底，再不行就是上游限制（会在对端被 abort）。
        const target: ConnectTarget | undefined =
          resolveConnectTarget(host, port, this.deviceController.discoveredShown(), id,
            this.deviceController.rememberedDevices.map((r: RememberedDevice): string => r.id));
        if (target !== undefined) {
          this.notify.log(`connect targeted -> ${target.deviceId} (${host}:${port})`);
          return KcBridge.connectToPeerTargeted(host, port, target.deviceId, target.protocolVersion);
        }
        this.notify.log(`connect legacy (unknown target) -> ${host}:${port}`);
        KcBridge.connectToPeer(host, port);
        return true;
      } catch (e) {
        return false;
      }
    };
    this.pairSession.onPaired = (id: string): void => {
      this.deviceController.handlePaired(id);
      this.deviceController.deviceSection = 0;
      if (id.length > 0) {
        this.deviceController.selectedDeviceId = id;
        this.pruneActionGate();
      }
      this.notify.showNotice('paired', '', false);
    };
    this.pairSession.onUnpaired = (id: string): void => { this.deviceController.handleUnpaired(id); };

    // 阶段 2 步骤 4：插件事件路由装配（清单见 devdocs/PLUGIN_ROUTE_INVENTORY.md）。
    // 兜底与拆分前的"其余 kind 只记日志"逐字一致 —— **绝不静默丢弃**。
    this.eventBus.setLog((m: string): void => { this.notify.log(m); });
    this.eventBus.setFallback((id: string, ev: PluginEvent): void => {
      this.notify.log(`plugin event ${ev.kind} from ${id}`);
    });
    this.eventBus.on('runcommand.list', (id: string, ev: PluginEvent): void => { this.pluginHandlers.onRunCommandList(id, ev); });
    this.eventBus.on('runcommand.output', (id: string, ev: PluginEvent): void => { this.pluginHandlers.onRunCommandOutput(id, ev); });
    this.eventBus.on('clipboard.request', (id: string, ev: PluginEvent): void => { this.pluginHandlers.onClipboardRequest(id, ev); });
    this.eventBus.on('mpris.playerList', (id: string, ev: PluginEvent): void => { this.onMprisPlayerList(id, ev); });
    this.eventBus.on('mpris.playerUpdate', (id: string, ev: PluginEvent): void => { this.onMprisPlayerUpdate(id, ev); });
    this.eventBus.on('systemvolume.sinks', (id: string, ev: PluginEvent): void => { this.onSystemVolumeSinks(id, ev); });
    this.eventBus.on('battery', (id: string, ev: PluginEvent): void => { this.pluginHandlers.onBattery(id, ev); });
    // S2：多文件分享的总量预告（share.request.update / 带 numberOfFiles 的 request）
    this.eventBus.on('share.batch', (id: string, ev: PluginEvent): void => {
      const b: ShareBatchPayload | undefined = ev.shareBatch;
      if (b !== undefined) {
        this.payloadController.onBatchHint(id, b.numberOfFiles, b.totalPayloadSize, b.isUpdate);
      }
    });
    // 远程输入：对端键盘 ready/idle（仅当前对话框设备有效；design §1.2/§3）
    this.eventBus.on('mousepadKeyboardState', (id: string, ev: PluginEvent): void => {
      if (this.remoteInputOpen && id === this.remoteInputDeviceId) {
        this.remoteInputReady = ev.text === 'ready';
      }
    });
    // 通知读取（A2）：插件只上抛类型化事件，页面写 store（与 systemvolume.sinks 同构）
    this.eventBus.on('notification', (id: string, ev: PluginEvent): void => {
      const n: NotificationItem | undefined = ev.notification;
      if (n === undefined) {
        return;   // 前向兼容：缺字段不抛
      }
      this.notificationStore.put(n);
      // N2：对端通知进系统通知栏（未授权时 Publisher 内部只记日志，app 内列表不受影响）
      this.peerNotifier.publish(n);
    });
    // N1 取消同步：对端关闭通知 ⇒ 本侧移除（系统通知栏取消随 N2 落地）
    this.eventBus.on('notificationCancel', (id: string, ev: PluginEvent): void => {
      const c: NotificationCancelPayload | undefined = ev.notificationCancel;
      if (c === undefined || c.id.length === 0) {
        return;
      }
      this.notificationStore.remove(c.deviceId, c.id);
      this.peerNotifier.cancel(c.deviceId, c.id);
    });

    // 阶段 3 批次 1 装配（步骤 5c/5d）：把页面能力注入抽出的模块（模块自身不碰 Context/UI/native）。
    // 5c NotificationHelper：日志与提示文案在模块里，页面只提供"必须有 Context/UI 才能做"的四件事。
    this.notify.resText = (resId: number): string => {
      try {
        const hostCtx: Context | undefined = this.getUIContext().getHostContext();
        if (hostCtx === undefined) {
          return '';
        }
        return hostCtx.resourceManager.getStringSync(resId);
      } catch (e) {
        return '';
      }
    };
    // ⚠️ toast 的 message 必须是**纯字符串**（带格式参数的 $r(...) 会被 PromptAction 拒绝，实测 "toast failed (4)"）
    this.notify.showToast = (message: string, ms: number): void => {
      this.getUIContext().getPromptAction().showToast({
        message: message,
        duration: ms,
        bottom: '96vp'
      });
    };
    // noticeKey 仍是页面 @State（渲染用）⇒ 经回调写入，Helper 不反向持有页面状态
    this.notify.setNoticeKey = (key: string): void => {
      this.noticeKey = key;
    };
    this.notify.logTabVisible = (): boolean => this.currentTab === 3;
    // 5d NetworkWatcher：日志/限频/广播全部走页面既有实现（3s 限频那条历史坑在模块内原样保留）
    this.netWatcher.log = (msg: string): void => {
      this.notify.log(msg);
    };
    this.netWatcher.gate = (key: string, ms: number): boolean => this.actionGate(key, ms);
    // CCR-5：网络变化走冻结契约 `networkChanged`（native 重新枚举接口并立即重广播）。
    // 快照载荷当前只用 trusted 位（native 侧忽略内容、自行枚举；契约字段为将来预留）。
    this.netWatcher.networkChanged = (snapshotJson: string): void => {
      try {
        this.probeNative('networkChanged', (): void => {
          KcBridge.networkChanged(snapshotJson);
        });
      } catch (e) {
        this.notify.log('networkChanged unavailable: ' + (e instanceof Error ? e.message : 'unknown'));
      }
    };
    // 阶段 3 批次 2 装配：MprisController + PayloadController 注入
    this.mprisController.log = (m: string): void => { this.notify.log(m); };
    this.mprisController.toast = (m: string): void => { this.notify.toast(m); };
    this.mprisController.resText = (resId: number): string => this.notify.resText(resId);
    this.mprisController.actionGate = (key: string, ms: number): boolean => this.actionGate(key, ms);
    this.mprisController.pluginsFor = (deviceId: string): PluginBase[] =>
      this.pluginHost === undefined ? [] : this.pluginHost.pluginsFor(deviceId);
    this.payloadController.log = (m: string): void => { this.notify.log(m); };
    this.payloadController.toast = (m: string): void => { this.notify.toast(m); };
    this.payloadController.resText = (resId: number): string => this.notify.resText(resId);
    this.payloadController.hostFilesDir = (): string => this.ensureKdcDir();
    this.payloadController.autoSaveEnabled = (): boolean => this.settingsController.autoSaveFiles;
    // B2：媒体库保存需要 Context
    this.payloadController.hostContext = (): Context | undefined => this.getUIContext().getHostContext();
    // MSG223 A：自动保存走「只查不弹」——避免权限弹窗把自动流程挂死
    this.payloadController.checkWritePermission = (fileName: string): boolean => this.quietWritePermission(fileName);
    this.payloadController.pickSaveTarget = (name: string): Promise<string> => this.pickSaveTarget(name);
    this.payloadController.pickDownloadTarget = (name: string): Promise<string> => this.pickDownloadTarget(name);
    this.payloadController.requestWritePermission = (fileName: string): Promise<boolean> => this.ensureWritePermission(fileName);
    this.payloadController.persistHistory = (history: PayloadTransfer[]): Promise<void> => this.persistPayloadHistory(history);
    this.payloadController.clearPersistedHistory = (): Promise<void> => this.clearPayloadHistory();
    this.payloadController.connectedDeviceIds = (): string[] => this.deviceController.connectedDevices.map((d: DeviceItem) => d.id);
    // 阶段 3 批次 3 装配：SettingsController + PluginEventHandlers 注入
    this.settingsController.log = (m: string): void => { this.notify.log(m); };
    this.settingsController.persistEntries = (entries: SettingEntry[]): Promise<void> => this.persistSettings(entries);
    this.settingsController.applyColorMode = (mode: number): void => {
      try {
        const hostCtx: Context | undefined = this.getUIContext().getHostContext();
        if (hostCtx !== undefined) {
          hostCtx.getApplicationContext().setColorMode(colorModeOf(mode));
        }
      } catch (e) {
        this.notify.log('setColorMode failed: ' + (e instanceof Error ? e.message : 'unknown'));
      }
    };
    this.settingsController.applyLang = (lang: string): void => {
      try {
        const hostCtx: Context | undefined = this.getUIContext().getHostContext();
        if (hostCtx !== undefined) {
          hostCtx.getApplicationContext().setLanguage(languageOf(lang));
        }
      } catch (e) {
        this.notify.log('setLanguage failed: ' + (e instanceof Error ? e.message : 'unknown'));
      }
    };
    this.settingsController.restartNative = (): void => {
      // B-2：改名改用 native 原语（native 更新内存名 + 向已连设备重发 identity + 触发广播），
      // 不再整体 stop/start 原生栈（旧实现会短暂断链）。
      try {
        const ok: boolean = KcBridge.setDeviceName(this.settingsController.deviceName);
        this.notify.log(ok ? 'device name updated (identity re-sent)'
          : 'device name update rejected (empty name?)');
      } catch (e) {
        this.notify.log('setDeviceName failed: ' + (e instanceof Error ? e.message : 'unknown'));
      }
    };
    this.pluginHandlers.log = (m: string): void => { this.notify.log(m); };
    this.pluginHandlers.toast = (m: string): void => { this.notify.toast(m); };
    this.pluginHandlers.resText = (resId: number): string => this.notify.resText(resId);
    this.pluginHandlers.commandsOf = (deviceId: string): RunCommandEntry[] => this.commandsOf(deviceId);
    this.pluginHandlers.setRunCommandState = (deviceId: string, commands: RunCommandEntry[]): void => {
      this.runCommandDeviceId = deviceId;
      this.runCommands = commands;
    };
    this.pluginHandlers.setBatteryItems = (items: BatteryItem[]): void => { this.batteryItems = items; };
    this.pluginHandlers.getBatteryItems = (): BatteryItem[] => this.batteryItems;
    // 阶段 3 批次 4 装配：DeviceController 注入
    this.deviceController.log = (m: string): void => { this.notify.log(m); };
    // B-1：kind 通道的丢弃/Log(14) 出口进应用日志（真机可查「契约漂移是否在吞事件」）
    setEventLogSink((m: string): void => { this.notify.log(m); });
    this.deviceController.showNotice = (kind: string, detail: string, isError: boolean, code: number): void => {
      this.notify.showNotice(kind, detail, isError);
    };
    this.deviceController.toast = (m: string): void => { this.notify.toast(m); };
    this.deviceController.sendPacket = (deviceId: string, json: string): boolean => {
      try {
        return KcBridge.sendPacket(deviceId, json);
      } catch (e) {
        return false;
      }
    };
    this.deviceController.getPairVerificationCode = (deviceId: string, timestamp: number): string => {
      try {
        return KcBridge.getPairVerificationCode(deviceId, timestamp);
      } catch (e) {
        return '';
      }
    };
    this.deviceController.getPeerCertificate = (deviceId: string): string => {
      try {
        return KcBridge.getPeerCertificate(deviceId);
      } catch (e) {
        return '';
      }
    };
    this.deviceController.setTrustedCertificate = (deviceId: string, certPem: string): void => {
      try {
        KcBridge.setTrustedCertificate(deviceId, certPem);
      } catch (e) {
      }
    };
    // pin 登记必须在此注入之后（否则落到默认空实现 → 入向文件被 native 以 not trusted 拒绝）
    this.deviceController.applyTrustPins();
    this.deviceController.removeTrustedCertificate = (deviceId: string): void => {
      try {
        KcBridge.removeTrustedCertificate(deviceId);
      } catch (e) {
      }
    };
    this.deviceController.openPairPrompt = (deviceId: string, deviceName: string, timestamp: number, code: string): void => {
      this.pairSession.openPrompt(deviceId, deviceName, timestamp, code);
    };
    this.deviceController.connectToPeer = (host: string, port: number): void => {
      try {
        this.notify.log(`manual connect -> ${host}:${port}`);
        KcBridge.connectToPeer(host, port);
      } catch (e) {
        const msg: string = e instanceof Error ? e.message : 'unknown';
        this.notify.log(`manual connect failed: ${msg}`);
        this.notify.toast(`连接失败：${host}:${port}`);
      }
    };
    this.deviceController.triggerBroadcast = (): void => { this.triggerDiscoveryBroadcast(); };
    this.deviceController.getHostContext = (): Context | undefined => this.getUIContext().getHostContext();
    this.deviceController.routerOnPacket = (deviceId: string, raw: string): void => {
      if (this.router !== undefined) {
        this.router.onPacket(deviceId, raw);
      }
    };
    this.deviceController.routerForgetPeer = (deviceId: string): void => {
      if (this.router !== undefined) {
        this.router.forgetPeer(deviceId);
      }
    };
    // 插件装载兜底（保真原始行为，见未接线副本 connected 分支）：caps 不可知 ⇒ 按「全支持」装载（空 caps）；
    // 真 caps 由 RouterCallbacks.onPeerCapabilities 走 loadPlugins(id, incoming, outgoing) 装载。
    this.deviceController.loadPluginsIfEmpty = (deviceId: string): void => {
      if (this.pluginHost !== undefined && this.pluginHost.pluginsFor(deviceId).length === 0) {
        this.loadPlugins(deviceId, [], []);
        this.notify.log(`plugins loaded for ${deviceId} with unknown caps (fallback)`);
      }
    };
    this.deviceController.onDisconnectedCleanup = (deviceId: string): void => {
      this.payloadController.failInflightReceives(deviceId, 'disconnected');
      this.batteryItems = this.batteryItems.filter((b: BatteryItem) => b.deviceId !== deviceId);
      if (this.pluginHost !== undefined) {
        this.pluginHost.unloadForDevice(deviceId);
      }
      this.mprisController.forget(deviceId);
      this.payloadController.forgetSendQueue(deviceId);
      // 6. 通知读取（A2）：断链即清该设备通知，避免列表残留死设备条目
      this.notificationStore.clearDevice(deviceId);
      this.peerNotifier.cancelDevice(deviceId);
    };
    this.deviceController.onDeviceLostCleanup = (deviceId: string): void => {
      this.mprisController.forget(deviceId);
    };
    this.deviceController.onErrorCleanup = (deviceId: string, errorCode: number, errorMessage: string): void => {
      this.payloadController.failInflightReceives(deviceId, `error ${errorCode}`);
    };
    this.deviceController.onPayloadTransfer = (event: NetEvent): void => { this.payloadController.handlePayloadTransfer(event); };
    this.deviceController.pairSessionOnConnected = (deviceId: string, shownName: string): void => {
      // 守卫与名称回退按接线前原件保真（N1 回归修复，AtomCode MSG120 §三）：
      //   原文 `stage==='connecting' && (deviceId===cid || deviceId==='')`；名称 `event.deviceName ?? peerName`
      //   手动连接时 PairSession 尚未预设 deviceId ⇒ `=== ''` 分支是该场景唯一会命中的路径，不可省略。
      if (this.pairSession.stage === 'connecting'
        && (this.pairSession.deviceId === deviceId || this.pairSession.deviceId === '')) {
        const shown: string = shownName.length > 0
          ? shownName
          : (this.pairSession.peerName.length > 0 ? this.pairSession.peerName : deviceId);
        this.notify.showNotice('connected', shown, false);
        this.notify.log(`connected ${deviceId} -> notice 连接成功`);
      }
      this.pairSession.onConnected(deviceId);
    };
    this.deviceController.pairSessionOnDisconnected = (deviceId: string): void => {
      this.pairSession.onDisconnected(deviceId);
    };
    this.deviceController.pairSessionOnError = (deviceId: string, code: number, msg: string): void => {
      this.pairSession.onError(deviceId, code, msg);
    };
    // 信任变更（配对/解除配对）统一出口：刷新侧栏 AppStorage 快照 + 已打开的「记住设备」弹窗。
    this.deviceController.onTrustChanged = (deviceId: string): void => {
      this.syncSideBarLists();
      this.refreshRememberedDetail(deviceId);
    };
    this.deviceController.actionGate = (key: string, windowMs: number): boolean => this.actionGate(key, windowMs);
    this.deviceController.getDeviceName = (): string => this.settingsController.deviceName;
    this.deviceController.getSelfDeviceId = (): string => this.deviceId;
    // 阶段 3 批次 4 装配：DeviceActionController 注入
    this.actionController.log = (m: string): void => { this.notify.log(m); };
    this.actionController.toast = (m: string): void => { this.notify.toast(m); };
    this.actionController.resText = (resId: number): string => this.notify.resText(resId);
    this.actionController.actionGate = (key: string, windowMs: number): boolean => this.actionGate(key, windowMs);
    this.actionController.pluginsFor = (deviceId: string): PluginBase[] =>
      this.pluginHost === undefined ? [] : this.pluginHost.pluginsFor(deviceId);
    this.actionController.commandsOf = (deviceId: string): RunCommandEntry[] => this.commandsOf(deviceId);
    this.actionController.switchTab = (index: number): void => { this.switchTab(index); };
    this.actionController.getSelectedDeviceId = (): string => this.deviceController.selectedDeviceId;
    this.actionController.getConnectedDevices = (): DeviceItem[] => this.deviceController.connectedDevices;
    this.actionController.getDeviceName = (): string => this.settingsController.deviceName;
    this.actionController.setCardBusy = (key: string): void => {
      this.cardBusyKey = key;
      if (this.cardBusyTimer >= 0) {
        clearTimeout(this.cardBusyTimer);
      }
      this.cardBusyTimer = setTimeout((): void => {
        this.cardBusyTimer = -1;
        this.releaseCard(key, 'timeout');
      }, 5000);
    };
    this.actionController.clearCardBusy = (key: string): void => { this.releaseCard(key, 'event'); };
    this.actionController.setRunCommandState = (deviceId: string, commands: RunCommandEntry[], open: boolean): void => {
      this.runCommandDeviceId = deviceId;
      this.runCommands = commands;
      this.runCommandDialogOpen = open;
    };
    this.actionController.openMprisDialog = (deviceId: string): void => {
      const mp: MprisPlugin | undefined = this.mprisController.mprisPluginOf(deviceId);
      if (mp === undefined) {
        return;
      }
      this.mprisController.deviceId = deviceId;
      this.mprisController.put(mp.item());
      this.mprisController.dialogOpen = true;
      this.mprisController.tab = 0;
      this.mprisController.svPrepare();
    };
    this.actionController.pairSessionStart = (deviceId: string, label: string, host: string, port: number): void => {
      this.pairSession.start(deviceId, label, host, port);
    };
    this.actionController.getHostContext = (): Context | undefined => this.getUIContext().getHostContext();
    this.actionController.payloadEnqueueSend = (jobs: SendJob[], targetId: string): void => {
      this.payloadController.enqueueSendJobs(jobs, targetId);
    };
    this.actionController.setSelectedDeviceId = (id: string): void => { this.deviceController.selectedDeviceId = id; };
    this.actionController.setDeviceSection = (section: number): void => { this.deviceController.deviceSection = section; };
    this.actionController.pruneActionGate = (): void => { this.pruneActionGate(); };
    this.actionController.getMprisPluginOf = (deviceId: string): MprisPlugin | undefined => this.mprisController.mprisPluginOf(deviceId);
    this.actionController.openRemoteInputDialog = (deviceId: string): void => { this.openRemoteInput(deviceId); };
    this.actionController.getRunCommandDeviceId = (): string => this.runCommandDeviceId;
    // 装配自检：注册数与清单一致（7）。**同时写 hilog**（页面 log() 只进 app 内 LogStore，机器不可见）
    // ⇒ 漏注册/多注册可在 `hdc shell hilog` 里直接机检（devdocs/PLUGIN_ROUTE_INVENTORY.md §5）。
    const routeCount: number = this.eventBus.kinds().length;
    this.notify.log(`plugin routes registered: ${routeCount}`);
    hilog.info(0x0001, 'KDEConnectUI', 'plugin routes registered: %{public}d', routeCount);
    // B-4（CCR-3 §2.3）：契约版本启动校验 —— 比对 native 实际值；不匹配 **拒绝 start()**（E109 语义，不得静默继续）
    let contractActual: number = 0;
    let contractOk: boolean = false;
    try {
      contractActual = KcBridge.contractVersion();
      contractOk = contractVersionOk(contractActual);
    } catch (e) {
      this.notify.log('contractVersion unavailable: ' + (e instanceof Error ? e.message : 'unknown'));
    }
    this.notify.log(`contract version: expected=${EXPECTED_CONTRACT_VERSION} actual=${contractActual} ok=${contractOk}`);
    if (!contractOk) {
      const detail: string = formatKcError(109,
        `contract mismatch expected=${EXPECTED_CONTRACT_VERSION} actual=${contractActual}`);
      this.status = detail;
      this.notify.showNotice('error', detail, true, 109);
      this.notify.log(`start refused (${detail})`);
      return;                      // 拒绝启动：不进入 startNative()
    }
    this.startNative();
    this.netWatcher.register();
    // MSG236 ② / MSG241：历史「文件已不在」一次性迁移 —— 必须在**控制器接线之后**跑：
    // 接线前 `hostFilesDir` 还是默认 ''，会把这些条目全部误判为「已结束」（真机/模拟器实测根因）。
    if (this.payloadController.refreshHistoryExpiry()) {
      console.info('KDC history expiry migration: legacy entries marked expired');
      this.persistPayloadHistory(this.payloadController.history);
    }
  }

  // 页面显示后应用主题/语言（setColorMode/setLanguage 要求页面已加载完成）。
  // 必须同时等 Preferences 读取完成，二者任一先到都触发检查，避免用默认值覆盖用户设置。
  onPageShow(): void {
    this.pageShown = true;
    this.applySettingsIfReady();
    // 回前台/首次进入时主动广播一次：对端广播间隔较长，若启动时刚好错过上一轮，
    // 设备页会长时间空着（用户 2026-09-16 反馈「列表里什么都没有」）。
    // 有 3s 门控（actionGate 'net:networkChanged'），不会放大主线程负担。
    this.triggerDiscoveryBroadcast();
  }

  // 点击/发包限频：同一「设备:动作」在窗口内重复触发直接忽略。
  // 用途：卡片连点、ping/查找设备/剪贴板索取这类会真的发网络请求的动作别被连点刷爆。
  // JS→native 同步调用的耗时探针（>100ms 才打 hilog）：
  // 目的 = 把「主线程被 native 卡住」钉到具体调用上（如 refreshDiscovery / start / setCapabilities）。
  private probeNative(name: string, fn: () => void): void {
    const t0: number = Date.now();
    try {
      fn();
    } finally {
      const dt: number = Date.now() - t0;
      if (dt > 100) {
        console.warn(`KDC slow native ${name}: ${dt}ms`);
      }
    }
  }

  private actionGate(key: string, windowMs: number): boolean {
    const now: number = Date.now();
    const last: number | undefined = this.actionGateMs.get(key);
    if (last !== undefined && now - last < windowMs) {
      // 同时打到 hilog（app 自身日志只在页面里，排查连点时看不到）
      console.info(`KDC throttled: ${key} (${now - last}ms < ${windowMs}ms)`);
      return false;
    }
    this.actionGateMs.set(key, now);
    // P2-1② 兜底：条目异常膨胀时整体清空（限频窗最长 3s ⇒ 清空无正确性风险）
    if (this.actionGateMs.size > 64) {
      this.actionGateMs.clear();
    }
    return true;
  }

  private applySettingsIfReady(): void {
    if (!this.pageShown || !this.settingsLoaded || this.settingsApplied) {
      return;
    }
    this.settingsApplied = true;
    // ARKTS_ANALYSIS §8-B（根治）：主题/语言的切换会引发**全量重主题**（字体/颜色/资源重解析）。
    // 启动时它紧跟首帧之后（实测 +1.23s）执行，会与 native 的建链首批发包叠在同一时间窗内。
    // 延后一拍（首帧后再 300ms）执行，把这段开销从"首屏可交互前的窗口"里挪出去。
    setTimeout((): void => {
      this.settingsController.applyTheme(this.settingsController.themeMode, false);
      this.settingsController.applyLanguage(this.settingsController.language, false);
    }, 300);
  }

  onBackPress(): boolean {
    if (this.drawerOpen) {
      this.closeDrawer();
      return true;
    }
    return false;
  }

  aboutToDisappear(): void {
    this.netWatcher.unregister();
    // KI-1（真机实证 OnAppFrozen）：**不在此停栈**。页面消失 ≠ 进程结束；在此停栈会让「切后台/切页」
    // 立即断链，后台能力（收文件/通知/剪贴板）随之全废。停栈改由 EntryAbility.onDestroy() 承担。
  }

  // 屏幕宽度 → vp，按 600vp 断点区分手机/平板布局
  private detectScreenWidth(): void {
    try {
      const d: display.Display = display.getDefaultDisplaySync();
      const vpWidth: number = this.getUIContext().px2vp(d.width);
      const vpHeight: number = this.getUIContext().px2vp(d.height);
      this.isWide = vpWidth >= 600;
      this.isLandscape = vpWidth > vpHeight;
      this.sideBySide = this.isWide && this.isLandscape;
    } catch (e) {
      this.isWide = false;
      this.isLandscape = false;
      this.sideBySide = false;
    }
  }

  // 根容器尺寸变化（含旋屏）→ 重算宽屏/横屏判定，布局随之切换
  // 顶带渐显:按当前列表的绝对滚动偏移映射到 0..1(48vp 内完成渐显)。
  // 实测口径(ohemu,HarmonyOS 7.0 / API 26):列表在顶部时 `yOffset = -56`
  // (恰为 `contentStartOffset(56)` 的负值),滚动后转为正数 ⇒ 实际滚动距离 = y + 56。
  private static readonly TOP_INSET_VP: number = 56;
  // HDS 逆向对标：ENABLE_BLUR_OFFSET=9 / DISABLE_BLUR_OFFSET=10（同一偏移量级）。
  // 标题栏高度（vp）：内容区顶带与滚动阈值都以它为准（单一真源）。
  private static readonly TITLE_BAR_VP: number = 56;
  private static readonly TOP_BAND_RAMP_VP: number = 10;

  private updateTopBand(scroller: Scroller): void {
    const baseline: number = -Index.TOP_INSET_VP;
    let y: number = baseline;
    try {
      y = Number(scroller.currentOffset().yOffset);
    } catch (e) {
      y = baseline;
    }
    const moved: number = y - baseline;
    const p: number = moved <= 0 ? 0 : Math.min(1, moved / Index.TOP_BAND_RAMP_VP);
    if (Math.abs(p - this.topBandProgress) > 0.01) {
      this.topBandProgress = p;
    }
  }

  private refreshTopBand(): void {
    if (this.currentTab === 0) {
      this.updateTopBand(this.deviceScroller);
    } else if (this.currentTab === 1) {
      this.updateTopBand(this.filesScroller);
    } else if (this.currentTab === 2) {
      this.updateTopBand(this.settingsScroller);
    } else {
      this.updateTopBand(this.logsScroller);
    }
  }

  private onRootArea(area: Area): void {
    const mode: LayoutMode | undefined = computeLayoutMode(Number(area.width), Number(area.height));
    if (mode === undefined) {
      return;
    }
    if (mode.isWide !== this.isWide) {
      this.isWide = mode.isWide;
    }
    if (mode.isLandscape !== this.isLandscape) {
      this.isLandscape = mode.isLandscape;
    }
    if (mode.sideBySide !== this.sideBySide) {
      this.sideBySide = mode.sideBySide;
      this.drawerOpen = mode.sideBySide && !this.sidebarUserClosed;
    }
    // 平板首次测量时 Embed 侧栏可视，未被用户收起则对齐为展开。
    if (mode.sideBySide && !this.sidebarUserClosed && !this.drawerOpen) {
      this.drawerOpen = true;
    }
  }

  // 设备类型动态化（MSG117 §4）：UDP 广播/TCP identity 的 deviceType 决定对端图标与筛选，
  // 原先恒为 'phone' ⇒ 平板在桌面端显示成手机。@ohos.deviceInfo.deviceType 取值
  // phone / tablet / tv / wearable / 2in1 …；KDE 认 phone/tablet/desktop/laptop/tv/wearable，
  // 故只做必要映射，未知一律 phone。
  private peerDeviceType(): string {
    const t: string = deviceInfo.deviceType;
    if (t === 'tablet' || t === 'tv' || t === 'wearable') {
      return t;
    }
    if (t === '2in1' || t === 'pc' || t === 'desktop') {
      return 'desktop';
    }
    return 'phone';
  }

  private startNative(): void {
    try {
      const cfg: NetConfig = {
        deviceId: this.deviceId,
        deviceName: this.settingsController.deviceName,
        deviceType: this.peerDeviceType(),
        certPem: this.certPem,
        keyPem: this.keyPem,
        tcpPort: 0
      };
      // M1 能力协商（单一来源）：核心包（identity/pair）由本层处理，其余由插件注册表汇总；
      // 按 ZCode 建议在 start() 之前设置。native 未导出该符号时 try/catch 兜底。
      try {
        const incoming: string[] = ['kdeconnect.identity', 'kdeconnect.pair']
          .concat(this.pluginRegistry.incomingCapabilities());
        const outgoing: string[] = ['kdeconnect.identity', 'kdeconnect.pair']
          .concat(this.pluginRegistry.outgoingCapabilities());
        this.probeNative('setCapabilities', (): void => {
          KcBridge.setCapabilities(incoming, outgoing);
        });
        this.notify.log(`caps: in=${incoming.length} out=${outgoing.length}`);
      } catch (e) {
        this.notify.log('setCapabilities unavailable: ' + (e instanceof Error ? e.message : 'unknown'));
      }
      // MSG136 §2 F1：native.start 现在返回 boolean（omp 已让 JsStart 回传 ok）。
      // 旧代码不消费返回值、无条件置 running ⇒ 端口冲突 / UDP bind 失败时 UI 仍显示「运行中」，
      // 用户根本看不到失败。返回 false 时置失败态并记日志（原因见日志：port conflict / UDP bind failure）。
      let started: boolean = false;
      this.probeNative('start', (): void => {
        started = KcBridge.start(cfg);
      });
      if (!started) {
        this.status = 'start failed';
        this.notify.log('native.start returned false (port conflict or UDP bind failure)');
        return;
      }
      this.status = 'running';
      // CCR-5：native 起栈后才接受 setAcceptMode/setAutoAcceptSec（未启动时返回 false）
      this.applyAcceptMode();
    } catch (e) {
      this.status = 'start failed: ' + (e instanceof Error ? e.message : 'unknown');
    }
  }

  private async persistSettings(entries: SettingEntry[]): Promise<void> {
    try {
      const hostCtx: Context | undefined = this.getUIContext().getHostContext();
      if (hostCtx === undefined) {
        return;
      }
      const pref = await preferences.getPreferences(hostCtx, 'kdeconnect');
      for (const entry of entries) {
        await pref.put(entry.key, entry.value);
      }
      await pref.flush();
    } catch (e) {
      this.notify.log('persist settings failed');
    }
  }

  private useSystemDeviceName(): void {
    const name: string = systemDeviceName(this.getUIContext().getHostContext());
    this.systemName = name;
    this.notify.log(`use system device name: ${name}`);
    this.settingsController.renameDevice(name);
  }


  // 触发一次 UDP identity 广播（native 未导出该符号时静默降级，不写屏幕日志）
  private triggerDiscoveryBroadcast(): void {
    try {
      this.probeNative('refreshDiscovery', (): void => {
        KcBridge.refreshDiscovery();
      });
    } catch (e) {
      this.notify.log('refreshDiscovery unavailable: ' + (e instanceof Error ? e.message : 'unknown'));
    }
  }

  // AP-4：对端 identity → 按能力交集装载插件（每设备一份实例）
  private loadPlugins(deviceId: string, incoming: string[], outgoing: string[]): void {
    if (this.pluginHost === undefined) {
      return;
    }
    this.pluginHost.loadForDevice(deviceId, incoming, outgoing,
      (dev: string, json: string): boolean => KcBridge.sendPacket(dev, json),
      (dev: string, ev: PluginEvent): void => {
        this.onPluginEvent(dev, ev);
      });
  }

  // 插件 → UI 事件（电量 / 远程命令 / 剪贴板索取等）
  // 批1 根治（CodeArts MSG16 授权）：插件事件改为**类型化对象**，不再 JSON.stringify/parse。
  // 结构化数据（MPRIS 列表/快照）直接读字段；标量事件读 ev.text（语义与旧 data 字符串一致）。
  /**
   * 插件事件**唯一入口**（阶段 2 步骤 4）：退化为一次路由分发。
   * 各 kind 的处理器在装配期注册（见 aboutToAppear/initPluginRoutes）；未注册 kind 走 bus 兜底（只记日志，绝不静默丢弃）。
   * 路由清单与不变量见 devdocs/PLUGIN_ROUTE_INVENTORY.md。
   */
  // ---- 远程输入（阶段4 方向B / B4 接线）----
  // 打开：解析目标设备 → 取该设备的 RemoteInputPlugin 输入管线 → 亮出全屏对话框。
  // 设备目标（AtomCode MSG134 §三.1）：selectedDeviceId → 回退首个"已配对且在线" → 无则 toast。
  private openRemoteInput(deviceId: string): void {
    let target: string = deviceId;
    if (target.length === 0) {
      const live: DeviceItem[] = this.deviceController.connectedShown();
      if (live.length === 0) {
        this.notify.toast(this.notify.resText($r('app.string.remote_input_no_device').id));
        return;
      }
      target = live[0].id;
    }
    let pipe: MousepadInputPipeline | undefined = undefined;
    const list: PluginBase[] = this.pluginHost === undefined ? [] : this.pluginHost.pluginsFor(target);
    for (const p of list) {
      if (p instanceof RemoteInputPlugin) {
        pipe = p.input();
      }
    }
    if (pipe === undefined) {
      this.notify.toast(this.notify.resText($r('app.string.toast_plugin_unavailable').id));
      this.notify.log(`remote input unavailable for ${target} (RemoteInputPlugin not loaded)`);
      return;
    }
    this.remoteInputPipeline = pipe;
    this.remoteInputDeviceId = target;
    this.remoteInputReady = false;   // 置为 idle，等对端 keyboardstate 刷新
    this.remoteInputOpen = true;
    this.notify.log(`remote input opened for ${target}`);
  }

  private closeRemoteInput(): void {
    const pipe: MousepadInputPipeline | undefined = this.remoteInputPipeline;
    if (pipe !== undefined) {
      // 手势中途关窗：丢弃残留增量（不补发），避免下次打开"继承"上一次的位移
      pipe.cancelDrag();
    }
    this.remoteInputPipeline = undefined;
    this.remoteInputOpen = false;
    this.remoteInputReady = false;
  }

  private onPluginEvent(deviceId: string, ev: PluginEvent): void {
    this.eventBus.dispatch(deviceId, ev);
  }

  // 媒体控制（方向 1）：类型化对象直读，省掉每事件一次 stringify+parse
  private onMprisPlayerList(deviceId: string, ev: PluginEvent): void {
    this.mprisController.setList(deviceId, ev.mprisList ?? []);
  }

  private onMprisPlayerUpdate(deviceId: string, ev: PluginEvent): void {
    const snap: MprisSnapshot | undefined = ev.mprisSnap;
    if (snap !== undefined) {
      this.mprisController.setSnapshot(deviceId, snap);
    }
  }

  // 系统音量（kdeconnect.systemvolume）：插件推整份行数组（已换算成百分比），UI 只渲染。
  // 单槽过滤（用户 2026-09-19 裁决）：面板一次只服务一台设备。
  private onSystemVolumeSinks(deviceId: string, ev: PluginEvent): void {
    if (deviceId !== this.mprisController.deviceId) {
      return;
    }
    this.mprisController.svSinks = ev.svSinks !== undefined ? ev.svSinks : [];
    this.mprisController.svDeviceId = deviceId;
  }

  // 取某设备已收到的预设命令列表（命令由 RunCommandPlugin 实例持有）
  private commandsOf(deviceId: string): RunCommandEntry[] {
    const list: PluginBase[] = this.pluginHost === undefined ? [] : this.pluginHost.pluginsFor(deviceId);
    for (const p of list) {
      if (p instanceof RunCommandPlugin) {
        return p.commandList();
      }
    }
    return [];
  }

  // AP-4：非核心 packet 分发到插件（返回 true 表示已处理）
  private dispatchPluginPacket(deviceId: string, packetType: string, body: Object): boolean {
    if (this.pluginHost === undefined) {
      return false;
    }
    return this.pluginHost.dispatch(deviceId, packetType, body);
  }

  // ---- 连接/配对会话 ----

  // 失败码（上线口径：提示只给错误码，明细进日志）
  private releaseCard(key: string, by: string): void {
    if (this.cardBusyKey !== key) {
      return;
    }
    this.cardBusyKey = '';
    if (this.cardBusyTimer >= 0) {
      clearTimeout(this.cardBusyTimer);
      this.cardBusyTimer = -1;
    }
    console.info(`KDC card released: ${key} (fired by ${by})`);
  }

  // 切底栏页签（Tabs 控制器）；失败只记日志，不阻塞
  private switchTab(index: number): void {
    this.currentTab = index;
    try {
      this.tabsController.changeIndex(index);
      this.notify.log(`switch tab -> ${index}`);
    } catch (e) {
      this.notify.log('changeIndex failed: ' + (e instanceof Error ? e.message : 'unknown'));
    }
  }

  // ========== 页面辅助方法（供 PayloadController 注入回调使用） ==========

  private ensureKdcDir(): string {
    const hostCtx: Context | undefined = this.getUIContext().getHostContext();
    if (hostCtx === undefined) {
      return '';
    }
    const dir: string = hostCtx.filesDir + '/kdeconnect';
    try {
      fileIo.mkdirSync(dir);
    } catch (e) {
    }
    return dir;
  }

  private async pickSaveTarget(name: string): Promise<string> {
    const hostCtx: Context | undefined = this.getUIContext().getHostContext();
    if (hostCtx === undefined) {
      return '';
    }
    try {
      const pk: picker.DocumentViewPicker = new picker.DocumentViewPicker(hostCtx);
      const uris: string[] = await pk.save({ newFileNames: [name] });
      return uris.length > 0 ? uris[0] : '';
    } catch (e) {
      this.notify.log('save as: picker failed: ' + (e instanceof Error ? e.message : 'unknown'));
      return '';
    }
  }

  private async pickDownloadTarget(name: string): Promise<string> {
    const hostCtx: Context | undefined = this.getUIContext().getHostContext();
    if (hostCtx === undefined) {
      return '';
    }
    try {
      const pk: picker.DocumentViewPicker = new picker.DocumentViewPicker(hostCtx);
      const opts: picker.DocumentSaveOptions = {
        newFileNames: [name],
        pickerMode: picker.DocumentPickerMode.DOWNLOAD
      };
      const uris: string[] = await pk.save(opts);
      return uris.length > 0 ? uris[0] : '';
    } catch (e) {
      this.notify.log('export: save picker(DOWNLOAD) failed: ' + (e instanceof Error ? e.message : 'unknown'));
      return '';
    }
  }

  /**
   * 静默（不弹窗）查询写权限 —— 自动保存路径专用（MSG223 A）。
   * 真机实测：`requestPermissionsFromUser` 在自动流程里会拉起弹窗并 await，无人点击时整条保存链挂住
   * （png 分支零日志、批次不收敛）。自动流程只查状态；未授权则降级「应用内」并提示。
   */
  private quietWritePermission(fileName: string): boolean {
    const permName: string = this.payloadController.writePermissionFor(fileName);
    if (permName === '') {
      return true;
    }
    try {
      const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      const info: bundleManager.BundleInfo =
        bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      const tokenId: number = info.appInfo.accessTokenId;
      const status: abilityAccessCtrl.GrantStatus =
        atManager.checkAccessTokenSync(tokenId, permName as Permissions);
      return status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (e) {
      this.notify.log('quiet permission check failed: ' + (e instanceof Error ? e.message : 'unknown'));
      return false;
    }
  }

  private async ensureWritePermission(fileName: string): Promise<boolean> {
    const lower: string = fileName.toLowerCase();
    const imageVideo: string[] = ['.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp', '.heic', '.mp4', '.mov', '.mkv', '.webm', '.3gp'];
    const audio: string[] = ['.mp3', '.wav', '.flac', '.aac', '.m4a', '.ogg', '.opus', '.amr'];
    let permName: string = '';
    for (const ext of imageVideo) {
      if (lower.endsWith(ext)) {
        permName = 'ohos.permission.WRITE_IMAGEVIDEO';
        break;
      }
    }
    if (permName === '') {
      for (const ext of audio) {
        if (lower.endsWith(ext)) {
          permName = 'ohos.permission.WRITE_AUDIO';
          break;
        }
      }
    }
    if (permName === '') {
      return true;
    }
    // MSG234：出错/无 context 一律视为**未授权**（旧实现 catch 返回 true = 假装已授权，链路上会去写相册再失败）
    try {
      const hostCtx: Context | undefined = this.getUIContext().getHostContext();
      if (hostCtx === undefined) {
        return false;
      }
      const perms: Permissions[] = permName === 'ohos.permission.WRITE_IMAGEVIDEO'
        ? ['ohos.permission.WRITE_IMAGEVIDEO']
        : ['ohos.permission.WRITE_AUDIO'];
      const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      const result = await atManager.requestPermissionsFromUser(hostCtx, perms);
      const codes: number[] = result.authResults;
      const granted: boolean = codes.length > 0 && codes[0] === 0;
      this.notify.log(`permission ${permName}: granted=${granted}`);
      if (!granted) {
        // 用户在系统设置里已 DENY 时系统不再弹框 ⇒ 按平台建议跳「权限设置页」引导一次（返回 false 让调用方降级）
        try {
          await atManager.requestPermissionOnSetting(hostCtx, perms);
        } catch (e2) {
          // 设置页不可用：按未授权继续降级，无需上抛
        }
      }
      return granted;
    } catch (e) {
      this.notify.log('permission request failed: ' + (e instanceof Error ? e.message : 'unknown'));
      return false;
    }
  }

  /** P1-9：详情弹窗「位置」文案（判定在 model/PayloadLogic.fileLocationOf，纯函数可回归） */
  private locationTextOf(p: PayloadTransfer): string {
    switch (fileLocationOf(p)) {
      case 'album':
        return this.notify.resText($r('app.string.file_location_album').id);
      case 'app':
        return this.notify.resText($r('app.string.file_location_app').id);
      case 'gone':
        return this.notify.resText($r('app.string.file_location_gone').id);
      default:
        return this.notify.resText($r('app.string.file_location_pending').id);
    }
  }

  /** P1-3：设置页「插件开关」行（契约顺序 + 注册表展示名 + 当前值 + 是否等于契约默认） */
  private pluginSwitchRows(): PluginSwitchRow[] {
    const rows: PluginSwitchRow[] = [];
    for (const key of this.settingsController.pluginSwitchKeys()) {
      rows.push({
        key: key,
        label: this.pluginRegistry.displayNameOf(key),
        on: this.settingsController.isPluginEnabled(key),
        isDefault: this.settingsController.pluginDefault(key) === this.settingsController.isPluginEnabled(key)
      });
    }
    return rows;
  }

  private async persistPayloadHistory(history: PayloadTransfer[]): Promise<void> {
    const hostCtx: Context | undefined = this.getUIContext().getHostContext();
    if (hostCtx !== undefined) {
      PayloadHistory.save(hostCtx, history).catch((e: Error): void => {
        this.notify.log('payload history save failed: ' + e.message);
      });
    }
  }

  private async clearPayloadHistory(): Promise<void> {
    const hostCtx: Context | undefined = this.getUIContext().getHostContext();
    if (hostCtx !== undefined) {
      PayloadHistory.clear(hostCtx).catch((e: Error): void => {
        this.notify.log('payload history clear failed: ' + e.message);
      });
    }
  }

  // P2（MSG145 §2 P2-1）：actionGateMs 只增不减 ⇒ 随「设备 × 动作」缓慢泄漏。
  // ①选择设备时清过期键（限频窗最长 3s，删 5s 前的键无语义风险）；②另有 64 条兜底上限。
  private pruneActionGate(): void {
    const now: number = Date.now();
    const stale: string[] = [];
    this.actionGateMs.forEach((t: number, k: string): void => {
      if (now - t > 5000) {
        stale.push(k);
      }
    });
    for (const k of stale) {
      this.actionGateMs.delete(k);
    }
  }

  // 沉浸光感能力探测（仅记录）。底栏材质由标准 Tabs.barFloatingStyle.systemMaterial 提供（API 26）。
  private initImmersiveMaterial(): void {
    try {
      this.immersiveSupported = uiMaterial.isImmersiveMaterialSupported();
      console.info('KDC uiMaterial supported=' + this.immersiveSupported);
    } catch (e) {
      this.immersiveSupported = false;
      console.warn('KDC immersive material unavailable: ' + (e instanceof Error ? e.message : 'unknown'));
    }
  }

  // 底栏图标：名字全部取自 SDK 的 sys.symbol 资源表
  // （`ets-loader/sysResource.js` 的 symbol 段，已逐个核对存在，勿凭记忆猜名字）
  private tabIcon(index: number): Resource {
    if (index === 0) {
      return $r('sys.symbol.house');
    }
    if (index === 1) {
      return $r('sys.symbol.folder');
    }
    if (index === 2) {
      return $r('sys.symbol.gearshape');
    }
    return $r('sys.symbol.text_alignleft');
  }

  // 底栏图标修饰器：显式给字号 —— 本 SDK（API 26）的 BottomTabBarStyle 在 modifier 不带字号时，
  // 个别符号（如 gearshape/text_alignleft）会按自身 intrinsic 尺寸绘制，观感偏大且与胶囊不齐。
  // 图标颜色显式指定（不再依赖系统默认）：未选中统一 text_secondary、选中 accent。
  // 真机实测：只用 fontSize 时，未选中项颜色不一致（设备/日志 渲染成近白 core≈(245,255,255)，
  // 文件为灰 (141,156,185)），三态观感不统一。
  private tabIconModifier(index: number, selected: boolean): SymbolGlyphModifier {
    return new SymbolGlyphModifier(this.tabIcon(index))
      .fontSize(24)
      .fontColor([selected ? $r('app.color.accent') : $r('app.color.text_secondary')]);
  }

  // 底部页签使用标准 BottomTabBarStyle.of(符号图标, 文案)，
  // 由标准 Tabs 渲染「图标在上、文字在下」的胶囊项；选中态高亮交给系统样式，
  // 避免自绘时 selected 态与系统材质叠出两套高亮。

  // ---- 侧栏抽屉控制 ----

  private setDrawerOpen(open: boolean): void {
    if (this.drawerOpen === open) {
      return;
    }
    animateTo({ duration: 200, curve: Curve.EaseInOut }, () => {
      this.drawerOpen = open;
    });
  }

  private openDrawer(): void {
    this.setDrawerOpen(true);
  }

  // 同步侧栏面板所需列表到页面 @State（**仅在内容变化时赋值**，避免无谓重绘）
  /** 详情弹窗打开时，信任状态变化后同步快照（否则弹窗仍显示「已配对」）。 */
  private refreshRememberedDetail(deviceId: string): void {
    if (this.rememberedDetail === undefined || this.rememberedDetail.id !== deviceId) {
      return;
    }
    const next: RememberedDevice | undefined =
      this.deviceController.rememberedDevices.find((r: RememberedDevice) => r.id === deviceId);
    this.rememberedDetail = next;
  }

  private syncSideBarLists(): void {
    const c: DeviceItem[] = this.deviceController.connectedShown();
    const d: DeviceItem[] = this.deviceController.discoveredShown();
    const rem: RememberedDevice[] = this.deviceController.offlineKnownShown();
    if (!this.sameDeviceIds(c, this.sideConnected)) {
      this.sideConnected = c;
    }
    if (!this.sameDeviceIds(d, this.sideDiscovered)) {
      this.sideDiscovered = d;
    }
    // 写入 AppStorage 驱动侧栏面板宿主 SideBarPanelHost（@StorageLink 订阅）。
    AppStorage.setOrCreate('sideConnectedList', c);
    AppStorage.setOrCreate('sideDiscoveredList', d);
    this.rememberedView = rem;
    AppStorage.setOrCreate('sideRememberedCount', rem.length);
    AppStorage.setOrCreate('sideRememberedList', rem);
    AppStorage.setOrCreate('sideDeviceSection', this.deviceController.deviceSection);
    AppStorage.setOrCreate('sideCurrentTab', this.currentTab);
    AppStorage.setOrCreate('sideSettingsSection', this.drawerSectionByTab[2]);
    AppStorage.setOrCreate('sideSelectedDeviceId', this.deviceController.selectedDeviceId);
    AppStorage.setOrCreate('sideRequestedPairIds', this.pairSession.requestedPeers);
  }

  private sameDeviceIds(a: DeviceItem[], b: DeviceItem[]): boolean {
    if (a.length !== b.length) {
      return false;
    }
    for (let i = 0; i < a.length; i++) {
      if (a[i].id !== b[i].id) {
        return false;
      }
    }
    return true;
  }

  private onDrawerStateChanged(): void {
    this.syncSideBarLists();
  }

  private closeDrawer(): void {
    this.setDrawerOpen(false);
  }

  // 运行状态条（单行）：抽为 builder 便于后续移入滚动内容（当前仅等价重构，布局不变）。
  @Builder
  statusBar() {
    Row({ space: 10 }) {
      Circle({ width: 10, height: 10 })
        .fill(this.status.startsWith('running') ? $r('app.color.dot_connected') : $r('app.color.danger_text'))
      Text(this.status.startsWith('running') ? $r('app.string.status_running') : this.status)
        .fontSize(14)
        .fontColor($r('app.color.text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      Text(this.deviceId)
        .fontSize(11)
        .fontColor($r('app.color.text_muted'))
        .fontFamily('monospace')
        .maxLines(1)
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
    .borderRadius(18)
    .backgroundBlurStyle(BlurStyle.NONE)
    .backgroundColor($r('app.color.card_bg'))
    .border({ width: 1, color: $r('app.color.card_border') })
  }

  // 底部避让：给内容末尾留出「胶囊高度」的空白，保证最后一块内容不被悬浮胶囊遮住。
  // 用 List.contentEndOffset（只在末尾留空、不进入视口）而**不是** padding
  // （padding 的空白会随内容滚进视口，出现"空白带"）。
  // 口径与下方 barFloatingStyle.barBottomMargin 一致，保留平板 navBarHeightPx 常为 0 的坑修复；
  // 56 为 HDS 胶囊高度口径值 + 12 余量（按截图量取后可回填）。
  private bottomAvoidVp(): number {
    return this.getUIContext().px2vp(this.navBarHeightPx) + 28 + 56 + 12;
  }

  // 标题栏左侧：侧栏开关的「材质圆片」。systemMaterial 只在 Navigation 标题栏 /
  // 横向 Tabs 底部栏作用域内生效，故材质放在标题栏内；图标由根 Stack 覆盖层统一绘制
  // （覆盖层闭合态 hitTest=None，点击与光感反馈落在此圆片上；展开态覆盖层接管点击）。
  @Builder
  hamburgerChip() {
    Button() {
      SymbolGlyph(this.drawerOpen ? $r('sys.symbol.open_sidebar') : $r('sys.symbol.close_sidebar'))
        .fontSize(24)
        .fontColor([$r('sys.color.ohos_id_color_titlebar_icon')])
    }
      .width(40)
      .height(40)
      .borderRadius(20)
      .backgroundColor(Color.Transparent)
      .systemMaterial(this.headerBtnMaterial)
      .onClick(() => {
        const next: SideBarToggle = toggleSideBar(this.sideBySide, this.sidebarUserClosed, this.drawerOpen);
        this.sidebarUserClosed = next.userClosed;
        this.setDrawerOpen(next.open);
      })
  }

  // 自定义标题栏：左汉堡 + 页签标题 + 右四点菜单（按钮均带沉浸材质与光感反馈）。
  @Builder
  titleBarContent() {
    Stack() {
      Row() {
      if (!this.drawerOpen) {
        this.hamburgerChip()
      } else {
        // 展开态：按钮由根覆盖层接管（浮在侧栏面板之上），此处占位保持标题起始位置不变。
        Column()
          .width(40)
          .height(40)
      }
      Text(this.navTitleText(this.currentTab))
        .fontSize(20)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .margin({ left: 8, right: 8 })
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      this.titleBarMenuButton()
      }
      .width('100%')
      .height('100%')
      .padding({ left: 16, right: 12 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height('100%')
  }

  // 标题栏右侧四点按钮：页签级操作菜单入口。
  // 用 CustomBuilder（而非 NavigationMenuItem）是为了给按钮挂沉浸材质与光感反馈
  // （systemMaterial 仅在 Navigation 标题栏等官方作用域内生效）。
  @Builder
  titleBarMenuButton() {
    Button() {
      // 【用户 2026-10-13】四点图标改**系统统一样式**：dot grid（4 个圆点），
      // 与系统「文件管理」那种四点一致。
      SymbolGlyph($r('sys.symbol.dot_grid_2x2'))
        .fontSize(24)
        .fontColor([$r('sys.color.icon_primary')])
    }
    .width(40)
    .height(40)
    .borderRadius(20)
    .backgroundColor(Color.Transparent)
    .systemMaterial(this.headerBtnMaterial)
    .margin({ right: 12 })
    // 官方示例24:bindMenu + Menu/MenuItem + MenuOptions.systemMaterial(菜单沉浸光感)
    .bindMenu(this.tabMenuBuilder, {
      systemMaterial: new uiMaterial.ImmersiveMaterial({
        style: uiMaterial.ImmersiveStyle.THICK
      })
    })
  }

  // 页签级菜单(替代原 ActionSheet 弹窗)。按当前页签/配对状态生成菜单项。
  @Builder
  tabMenuBuilder() {
    Menu() {
      if (this.currentTab === 0) {
        if (this.selectedDevicePaired()) {
          MenuItem({ content: $r('app.string.menu_unpair') })
            .onClick(() => {
              this.unpairSelectedDevice();
            })
          MenuItem({ content: $r('app.string.menu_send_ping') })
            .onClick(() => {
              this.actionController.runCardAction('find_device');
            })
        } else {
          MenuItem({ content: $r('app.string.menu_refresh') })
            .onClick(() => {
              this.triggerDiscoveryBroadcast();
            })
        }
        MenuItem({ content: $r('app.string.menu_add_by_ip') })
          .onClick(() => {
            this.openManualConnectPage();
          })
      } else {
        MenuItem({ content: $r('app.string.msg_no_actions') })
          .onClick(() => {
            this.getUIContext().getPromptAction().showToast({ message: $r('app.string.msg_no_actions') });
          })
      }
    }
  }

  private selectedDevicePaired(): boolean {
    const id: string = this.deviceController.selectedDeviceId;
    return id.length > 0 && this.deviceController.isPairedId(id);
  }

  private unpairSelectedDevice(): void {
    const deviceId: string = this.deviceController.selectedDeviceId;
    const pools: DeviceItem[][] = [
      this.deviceController.connectedShown(),
      this.deviceController.discoveredShown()
    ];
    for (const pool of pools) {
      for (const d of pool) {
        if (d.id === deviceId) {
          this.deviceController.unpairDevice(d);
          return;
        }
      }
    }
  }

  // 右上角菜单「通过 IP 添加设备」：切回设备页并显示手动连接表单。
  // setTimeout 双写：switchTab(0) 会触发 Tabs onChange，把 deviceSection 回写为
  // drawerSectionByTab[0]=0；下一次宏任务再置 3，保证手动连接表单最终可见。
  private openManualConnectPage(): void {
    // 同步映射：否则切走再切回设备页会被 onChange 用陈旧分区覆盖（同 2026-11-08 分区跳错 bug）
    this.drawerSectionByTab[0] = 3;
    this.switchTab(0);
    this.deviceController.deviceSection = 3;
    setTimeout(() => {
      this.deviceController.deviceSection = 3;
    }, 0);
  }

  // 标准 Navigation 标题栏配置：MINI 紧凑态 + STACK 叠加穿透 + 滚动模糊 + 系统材质（API 26）。
  private navTitleText(tabIndex: number): ResourceStr {
    const titles: ResourceStr[] = [
      'KDE Connect',
      $r('app.string.tab_files'),
      $r('app.string.tab_settings'),
      $r('app.string.tab_logs')
    ];
    return titles[tabIndex];
  }

  // 底栏胶囊材质档（单一入口，便于将来接系统设置）。
  // 计划映射：系统「沉浸光感」强 → ULTRA_THIN、中 → REGULAR、弱 → THICK。
  // ⚠️ API 26 没有读取该系统设置的公开接口；uiMaterial.getGlobalMaterialLevel() 是**设备算力档**，
  // 实测与本机系统设置不一致（用它会回退到 REGULAR 观感），不能当代理。
  // ⇒ 暂固定用户选定的最佳观感：ULTRA_THIN + materialColor(pill_material)。
  private capsuleStyle(): uiMaterial.ImmersiveStyle {
    return uiMaterial.ImmersiveStyle.ULTRA_THIN;
  }

  private navTitleOptions(): NavigationTitleOptions {
    // 顶带背景由滚动进度驱动的自绘层负责(静止全透明);
    // 这里只保留 STACK 叠加布局,避免系统标题栏材质在静止时留下常驻底色。
    const opts: NavigationTitleOptions = {
      barStyle: BarStyle.STACK
    };
    return opts;
  }

  // 设备页主体（抽为 builder：竖屏/平板两种宿主结构共用同一份参数接线）。
  @Builder
  deviceTabView() {
    DevicesTab({
      // 三态互斥派生列表（见 connectedShown/discoveredShown/offlineKnownShown）
      rememberedDevices: this.rememberedView,
      connectedDevices: this.deviceController.connectedShown(),
      discoveredDevices: this.deviceController.discoveredShown(),
      immersive: this.immersiveSupported,
      requestedPairIds: this.pairSession.requestedPeers,
      batteryItems: this.batteryItems,
      // 通知读取（A2）：只传"当前选中设备"的通知；关闭=纯本地移除
      notifications: this.notificationStore.listOf(this.deviceController.selectedDeviceId),
      onDismissNotification: (deviceId: string, id: string): void => {
        this.notificationStore.remove(deviceId, id);
        this.peerNotifier.cancel(deviceId, id);   // N2：同步取消系统通知
      },
      onClearNotifications: (deviceId: string): void => {
        this.notificationStore.clearDevice(deviceId);
        this.peerNotifier.cancelDevice(deviceId); // N2：同步取消该设备系统通知
      },
      controller: this.deviceController,
      onUnpairDevice: (d: DeviceItem): void => {
        this.deviceController.unpairDevice(d);
      },
      onOpenRemembered: (r: RememberedDevice): void => {
        this.rememberedDetail = r;
      },
      onManualConnect: (host: string, port: number): void => {
        this.actionController.manualConnect(host, port);
      },
      selectedDeviceId: this.deviceController.selectedDeviceId,
      onPlaceholderAction: (key: string): void => {
        // 走卡片忙碌态入口（【补丁·待优化】，视觉无变化）
        this.actionController.runCardAction(key);
      },
      // 发送文件卡内按钮 = 文件页「选择文件并发送」同一动作
      onSendFilePick: (): void => {
        this.actionController.pickAndSendFile();
      },
      onOpenDevice: (d: DeviceItem): void => {
        this.actionController.openDeviceDetail(d);
        this.rememberDeviceSection();
      },
      onClipboardPaste: (granted: boolean): void => {
        this.actionController.onClipboardPasteResult(granted);
      },
      onClipboardRequest: (): void => {
        this.actionController.onDeviceAction('clipboard_request');
      },
      onRefreshDiscovery: (): void => {
        this.triggerDiscoveryBroadcast();
      },
      onPairDevice: (d: DeviceItem): void => {
        this.deviceController.requestPairWith(d);
      }
    })
  }

  @Builder
  filesTabView() {
    FilesTab({
      immersive: this.immersiveSupported,
      // 【MSG217 §2.3】payloads/batches 直读 @Observed 控制器（@ObjectLink）⇒ 状态变更必然驱动刷新，
      // 不再依赖 @Prop 数组快照（实测会出现 finished 后长时间停留在 0/1·0%「接收中」）
      controller: this.payloadController,
      onCancelPayload: (p: PayloadTransfer): void => {
        this.payloadController.cancelPayload(p);
      },
      // CCR-5：offer 模式待决条目
      onAcceptOffer: (p: PayloadTransfer): void => {
        this.payloadController.acceptOffer(p);
      },
      onRejectOffer: (p: PayloadTransfer): void => {
        this.payloadController.rejectOffer(p);
      },
      onOpenPayload: (tid: number): void => {
        this.payloadController.detailId = tid;
        this.payloadController.detailOpen = true;
      },
      onExportPayload: (p: PayloadTransfer): void => {
        this.payloadController.exportPayload(p);
      }
    })
  }

  @Builder
  settingsTabView() {
    SettingsTab({
      deviceId: this.deviceId,
      deviceName: this.settingsController.deviceName,
      systemName: this.systemName,
      statusText: this.status,
      themeMode: this.settingsController.themeMode,
      language: this.settingsController.language,
      immersive: this.immersiveSupported,
      settingsSection: this.drawerSectionByTab[2],
      onRenameDevice: (name: string): void => {
        this.settingsController.renameDevice(name);
      },
      onUseSystemName: (): void => {
        this.useSystemDeviceName();
      },
      pluginSwitchRows: this.pluginSwitchRows(),
      onTogglePlugin: (key: string, on: boolean): void => {
        this.settingsController.setPluginEnabled(key, on);
      },
      onThemeChange: (mode: number): void => {
        this.settingsController.applyTheme(mode, true);
      },
      onLanguageChange: (lang: string): void => {
        this.settingsController.applyLanguage(lang, true);
      }
    })
  }

  @Builder
  logsTabView() {
    LogsTab({
      logStore: this.notify.logStore,
      immersive: this.immersiveSupported
    })
  }

  private pickDrawerSection(index: number): void {
    this.rememberTabSection(index);
    if (!this.sideBySide) {
      this.closeDrawer();
    }
  }

  /**
   * 记住「当前页签最近一次分区选择」——**侧栏/抽屉选分区**与**打开设备详情**都必须写这里。
   * 2026-11-08 用户实测 bug：点「发现设备」后再点已连接设备（分区 0），切到文件/设置再切回设备页，
   * 分区被 `onChange` 用陈旧的 drawerSectionByTab[0]（=2）覆盖 ⇒ 跳回发现设备页。
   * 成因：`openDeviceDetail` 只改 deviceSection，没有同步这份映射。
   */
  /** 文件页侧边栏开关 → 同步控制器 + 持久化（AppStorage 是两侧共同真源） */
  onAutoSaveFilesChanged(): void {
    if (this.settingsController.autoSaveFiles === this.autoSaveFiles) {
      return;
    }
    this.settingsController.setAutoSaveFiles(this.autoSaveFiles);
  }

  /** CCR-5：文件页侧栏「接收前确认」开关 → 持久化 + 下发 native */
  onOfferModeChanged(): void {
    if (!this.settingsLoaded) {
      return;
    }
    this.settingsController.setAcceptSettings(this.offerMode ? 'offer' : 'spool', this.autoAcceptSec);
    this.applyAcceptMode();
  }

  /** CCR-5：自动接受超时（秒）变化 → 持久化 + 下发 native */
  onAutoAcceptSecChanged(): void {
    if (!this.settingsLoaded) {
      return;
    }
    this.settingsController.setAcceptSettings(this.offerMode ? 'offer' : 'spool', this.autoAcceptSec);
    this.applyAcceptMode();
  }

  /** CCR-5：把接收模式/自动接受超时下发给 native（必须在 start() 成功之后；false = 未启动/参数非法） */
  private applyAcceptMode(): void {
    const mode: string = this.settingsController.acceptMode === 'offer' ? 'offer' : 'spool';
    try {
      const modeOk: boolean = KcBridge.setAcceptMode(mode);
      const secOk: boolean = KcBridge.setAutoAcceptSec(this.settingsController.autoAcceptSec);
      this.notify.log(`accept mode=${mode} ok=${modeOk} autoAccept=${this.settingsController.autoAcceptSec}s ok=${secOk}`);
    } catch (e) {
      this.notify.log('apply accept mode failed: ' + (e instanceof Error ? e.message : 'unknown'));
    }
  }

  private rememberTabSection(index: number): void {
    this.drawerSectionByTab[this.currentTab] = index;
    this.deviceController.deviceSection = this.drawerSectionByTab[0];
    AppStorage.setOrCreate('sideSettingsSection', this.drawerSectionByTab[2]);
  }

  /** 打开设备详情 = 设备页签的分区归 0；无论当前在哪个页签，都要同步映射（否则切回设备页会跳错分区） */
  private rememberDeviceSection(): void {
    this.drawerSectionByTab[0] = 0;
    this.deviceController.deviceSection = 0;
  }

  private appVersion(): string {
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      return info.versionName;
    } catch (e) {
      return '0.1.0';
    }
  }

  @Builder
  sideBarPanel() {
    // 面板数据由宿主 SideBarPanelHost 通过 AppStorage（@StorageLink）订阅
    // （页面在 syncSideBarLists() 内写入 AppStorage）。
    SideBarPanelHost({
      // MSG236 ①：文件页侧栏「清除历史」——只清历史分区（payloads/批次不动），二次确认后回调
      onClearHistory: (): void => {
        this.payloadController.clearReceivedHistory();
        this.notify.toast(this.notify.resText($r('app.string.toast_history_cleared').id));
      },
      onClearLogs: (): void => {
        this.notify.logStore.clear();
      },
      settingsDeviceId: this.deviceId,
      settingsStatusText: this.status,
      settingsAppVersion: this.appVersion(),
      drawerExpanded: this.drawerExpanded,
      onClose: (): void => {
        if (!this.sideBySide) {
          this.closeDrawer();
        }
      },
      onOpenDevice: (d: DeviceItem): void => {
        this.actionController.openDeviceDetail(d);
        this.rememberDeviceSection();
        if (!this.sideBySide) {
          this.closeDrawer();
        }
      },
      onPairRequest: (d: DeviceItem): void => {
        this.deviceController.requestPairWith(d);
        if (!this.sideBySide) {
          this.closeDrawer();
        }
      },
      onPickSection: (index: number): void => {
        this.pickDrawerSection(index);
      },
      isPaired: (deviceId: string): boolean => {
        return this.deviceController.isPairedId(deviceId);
      }
    })
  }

  @Builder
  contentPanel() {
    // 背景层已上提到根 Stack（全屏共享）——本面板只承载标准 Navigation/Tabs 与弹窗。
    Stack({ alignContent: Alignment.TopStart }) {
      Tabs({ barPosition: BarPosition.End, controller: this.tabsController }) {
          TabContent() {
            // 方案 C（MSG183）：平板不再走 sideBySide 分支 —— 与手机共用「页面级 List + 内容高」单列布局。
            // 设备/分区选择由 SideBarContainer 承担，滚动由 deviceScroller 驱动。
            List({ scroller: this.deviceScroller }) {
              ListItem() {
                this.statusBar()
              }
              ListItem() {
                this.deviceTabView()
              }
            }
            .width('100%')
            .height('100%')
            .padding({ left: 16, right: 16 })
            .contentStartOffset(Index.TOP_INSET_VP)
            .onDidScroll((_offset: number, _state: ScrollState): void => {
              this.updateTopBand(this.deviceScroller);
            })
            .contentEndOffset(this.bottomAvoidVp())
            .edgeEffect(EdgeEffect.Spring)
            .scrollBar(BarState.Off)
            .clip(false)
            .cachedCount(3, true)
          }
          .tabBar(BottomTabBarStyle.of(
            {
              normal: this.tabIconModifier(0, false),
              selected: this.tabIconModifier(0, true)
            },
            this.tabs[0].label)
            .verticalAlign(VerticalAlign.Center))
          .clip(false)

          TabContent() {
            List({ scroller: this.filesScroller }) {
              ListItem() {
                this.filesTabView()
              }
            }
            .width('100%')
            .height('100%')
            .padding({ left: 16, right: 16 })
            .contentStartOffset(Index.TOP_INSET_VP)
            .onDidScroll((_offset: number, _state: ScrollState): void => {
              this.updateTopBand(this.filesScroller);
            })
            .contentEndOffset(this.bottomAvoidVp())
            .edgeEffect(EdgeEffect.Spring)
            .scrollBar(BarState.Off)
            .clip(false)
            .cachedCount(3, true)
          }
          .tabBar(BottomTabBarStyle.of(
            {
              normal: this.tabIconModifier(1, false),
              selected: this.tabIconModifier(1, true)
            },
            this.tabs[1].label)
            .verticalAlign(VerticalAlign.Center))
          .clip(false)

          TabContent() {
            List({ scroller: this.settingsScroller }) {
              ListItem() {
                this.settingsTabView()
              }
            }
            .width('100%')
            .height('100%')
            .padding({ left: 16, right: 16 })
            .contentStartOffset(Index.TOP_INSET_VP)
            .onDidScroll((_offset: number, _state: ScrollState): void => {
              this.updateTopBand(this.settingsScroller);
            })
            .contentEndOffset(this.bottomAvoidVp())
            .edgeEffect(EdgeEffect.Spring)
            .scrollBar(BarState.Off)
            .clip(false)
            .cachedCount(3, true)
          }
          .tabBar(BottomTabBarStyle.of(
            {
              normal: this.tabIconModifier(2, false),
              selected: this.tabIconModifier(2, true)
            },
            this.tabs[2].label)
            .verticalAlign(VerticalAlign.Center))
          .clip(false)

          TabContent() {
            List({ scroller: this.logsScroller }) {
              ListItem() {
                this.logsTabView()
              }
            }
            .width('100%')
            .height('100%')
            .padding({ left: 16, right: 16 })
            .contentStartOffset(Index.TOP_INSET_VP)
            .onDidScroll((_offset: number, _state: ScrollState): void => {
              this.updateTopBand(this.logsScroller);
            })
            .contentEndOffset(this.bottomAvoidVp())
            .edgeEffect(EdgeEffect.Spring)
            .scrollBar(BarState.Off)
            .clip(false)
            .cachedCount(3, true)
          }
          .tabBar(BottomTabBarStyle.of(
            {
              normal: this.tabIconModifier(3, false),
              selected: this.tabIconModifier(3, true)
            },
            this.tabs[3].label)
            .verticalAlign(VerticalAlign.Center))
          .clip(false)
        }
        .barPosition(BarPosition.End)
        .vertical(false)
        .barOverlap(true)
        .barMode(BarMode.Fixed)
        .barFloatingStyle({
          // 【用户 2026-11-07 裁决】平板胶囊不做加宽：固定 328vp，不随横屏变宽。
          barWidth: { largeBarWidth: 328 },
          // 手机抽屉打开时胶囊滑出；推挤模式常驻。保留系统沉浸材质（API 26 uiMaterial.ImmersiveMaterial）。
          barBottomMargin: this.drawerOpen && !this.sideBySide
            ? -160
            : this.getUIContext().px2vp(this.navBarHeightPx) + 28,
          // 按官方示例关闭底栏渐隐遮罩（maskHeight:0），避免暗色下出现灰/黑带。
          maskHeight: 0,
          systemMaterial: new uiMaterial.ImmersiveMaterial({
            style: this.capsuleStyle(),
            // 4% 白 tint：对齐 HDS 胶囊通透度（实测中位 (42,60,96)/lum61.8 vs HDS (39,62,104)/62.4）；
            // 旧 navy 20% 为 (31,47,81)/49.8（偏暗）。浅色主题沿用 25% 白（Pill 在亮底需要轻微提亮）。
            materialColor: $r('app.color.pill_tint'),
            applyShadow: true,
            interactive: true,
            // 官方示例4：光感交互反馈（默认白色光感）；null 可显式关闭。
            lightEffect: {}
          })
        })
        .animationDuration(300)
        // 【2026-11-07】官方动态模糊要求可滚动内容「穿透到标题栏下方」：
        // List.clip(false) 只放开列表自身，TabContent/Tabs 仍会裁剪 ⇒ 整条链一起放开。
        .clip(false)
        .width('100%')
        .onChange((index: number) => {
          this.currentTab = index;
          this.refreshTopBand();
          this.deviceController.deviceSection = this.drawerSectionByTab[index];
          // 平板 Embed：只更新侧栏内容，不改 drawerOpen（收起状态不自动展开）。
          if (this.sideBySide) {
            this.syncSideBarLists();
          }
          if (!this.sideBySide) {
            this.closeDrawer();
          }
          if (index === 0) {
            this.triggerDiscoveryBroadcast();
          }
          if (index === 3) {
            this.notify.flushLog();
          }
        })

      // TODO(2026-12-06, 用户标记): 顶带分割线问题暂用 C 方案(仅渐变遮罩/无模糊)。
      // 后续若引入 HDS Navigation 的 IMMERSIVE_GRADIENT_BLUR(需带 HDS 的真机验证),
      // 再替换为官方渐变模糊;方案对比见 devdocs/ARKTS_GUIDE.md。
      // 顶带（对齐 HDS：ace_engine_ext/framework/core/components/hds_nav 实现）：
      //   MaskBlur = Rosen 复合滤镜（半径渐变模糊 radius=16px, stops [[1,0],[0.6,0.6],[0,1]], direction=BOTTOM）
      //   Mask     = 线性渐变色遮罩（#99000000@0 → #8f@0.15 → #66@0.5 → #40@0.65 → #26@0.75 → #12@0.85 → 透明@1）
      //   maskExtraHeight = 32vp。
      // ArkTS 公开等价原语：linearGradientBlur + linearGradient（同一 Rosen RadiusGradientBlurPara）。
      // 真机实测：expandSafeArea 不会把模糊扩进状态栏，必须用负 y 让节点直接覆盖状态栏
      // （绘制可越界，模糊滤镜随之覆盖该区域）；静止 opacity=0 全透明，滚动 10vp 内渐显。
      Column()
        .width('100%')
        .height(this.getUIContext().px2vp(this.statusBarHeightPx) + Index.TITLE_BAR_VP + 32)
        .position({ x: 0, y: -this.getUIContext().px2vp(this.statusBarHeightPx) })
        .linearGradientBlur(16, {
          fractionStops: [[1, 0], [0.6, 0.6], [0, 1]],
          direction: GradientDirection.Bottom
        })
        .linearGradient({
          angle: 180,
          colors: [['#99000000', 0.0], ['#8F000000', 0.15], ['#66000000', 0.5], ['#40000000', 0.65],
            ['#26000000', 0.75], ['#12000000', 0.85], [Color.Transparent, 1.0]]
        })
        .opacity(this.topBandProgress)
        .hitTestBehavior(HitTestMode.None)

      // 标题栏覆盖层：只承载系统标题栏（材质/滚动模糊/两枚按钮），内容为空。
      // 让 Tabs 脱离 Navigation 是为了绕开 Navigation 内部 NavBar/NavBarContent 的
      // 强制裁剪（clip=true）——否则滚动内容到不了状态栏后面。
      // Transparent 命中：空白区域把点击/滚动透传给下层 Tabs，标题栏按钮仍优先响应。
      Navigation() {
      }
      .titleMode(NavigationTitleMode.Mini)
      .mode(NavigationMode.Stack)
      .hideBackButton(true)
      .hideToolBar(true)
      .title(this.titleBarContent, this.navTitleOptions())
      .width('100%')
      .height(56)

      if (this.pairSession.stage === 'prompt' || this.pairSession.stage === 'awaiting') {
        PairConfirmDialog({
          peerRequested: this.pairSession.peerRequested,
          peerName: this.pairSession.peerName,
          deviceId: this.pairSession.deviceId,
          deviceIdLabel: this.notify.resText($r('app.string.settings_device_id').id),
          code: this.pairSession.code,
          awaiting: this.pairSession.stage === 'awaiting',
          canConfirm: this.pairSession.stage === 'prompt',
          onConfirm: (): void => {
            this.pairSession.confirm();
          },
          onCancel: (): void => {
            this.pairSession.cancel();
          }
        })
      }

      if (this.mprisController.dialogOpen) {
        MprisDialog({
          mpris: this.mprisController,
          deviceName: this.deviceController.displayNameOf(this.mprisController.deviceId)
        })
      }

      if (this.runCommandDialogOpen) {
        RunCommandDialog({
          deviceName: this.deviceController.displayNameOf(this.runCommandDeviceId),
          commands: this.runCommands,
          onPick: (key: string): void => {
            this.actionController.runCommand(key);
          },
          onClose: (): void => {
            this.runCommandDialogOpen = false;
          }
        })
      }

      if (this.remoteInputOpen) {
        RemoteInputDialog({
          deviceName: this.deviceController.displayNameOf(this.remoteInputDeviceId),
          keyboardReady: this.remoteInputReady,
          onPanBegin: (): void => {
            const pipe: MousepadInputPipeline | undefined = this.remoteInputPipeline;
            if (pipe !== undefined) {
              pipe.beginDrag();
            }
          },
          onPanUpdate: (offsetX: number, offsetY: number): void => {
            const pipe: MousepadInputPipeline | undefined = this.remoteInputPipeline;
            if (pipe !== undefined) {
              pipe.dragTo(offsetX, offsetY, Date.now());
            }
          },
          onPanEnd: (): void => {
            const pipe: MousepadInputPipeline | undefined = this.remoteInputPipeline;
            if (pipe !== undefined) {
              pipe.endDrag(Date.now());
            }
          },
          onPanCancel: (): void => {
            const pipe: MousepadInputPipeline | undefined = this.remoteInputPipeline;
            if (pipe !== undefined) {
              pipe.cancelDrag();
            }
          },
          onTap: (button: MousepadButton): void => {
            const pipe: MousepadInputPipeline | undefined = this.remoteInputPipeline;
            if (pipe !== undefined) {
              pipe.tap(button);
            }
          },
          onScroll: (dx: number, dy: number): void => {
            const pipe: MousepadInputPipeline | undefined = this.remoteInputPipeline;
            if (pipe !== undefined) {
              pipe.scrollBy(dx, dy);
            }
          },
          onTypeText: (text: string): void => {
            const pipe: MousepadInputPipeline | undefined = this.remoteInputPipeline;
            if (pipe !== undefined) {
              pipe.typeText(text);
            }
          },
          onSpecialKey: (code: number): void => {
            const pipe: MousepadInputPipeline | undefined = this.remoteInputPipeline;
            if (pipe !== undefined) {
              pipe.typeSpecialKey(code);
            }
          },
          onClose: (): void => {
            this.closeRemoteInput();
          }
        })
      }

      if (this.payloadController.detailOpen) {
        PayloadDetailDialog({
          fileName: this.payloadController.payloadDetail().fileName.length > 0
            ? this.payloadController.payloadDetail().fileName : `#${this.payloadController.detailId}`,
          sizeText: this.payloadController.fmtBytes(this.payloadController.payloadDetail().size),
          timeText: this.payloadController.timeTextOf(this.payloadController.payloadDetail()),
          stateText: this.payloadController.payloadStateText(this.payloadController.payloadDetail()),
          dirText: this.notify.resText(this.payloadController.payloadDetail().direction === 'receive'
            ? $r('app.string.file_dir_receive').id : $r('app.string.file_dir_send').id),
          locationText: this.locationTextOf(this.payloadController.payloadDetail()),
          locationHint: this.payloadController.payloadDetail().settled
            && this.payloadController.payloadDetail().sandboxOnly === true
            ? this.notify.resText($r('app.string.file_location_hint').id) : '',
          actionMode: this.payloadController.detailActionMode(this.payloadController.payloadDetail()),
          onOpen: (): void => {
            this.payloadController.openPayload(this.payloadController.payloadDetail());
            this.payloadController.detailOpen = false;
          },
          onSave: (): void => {
            this.payloadController.savePayload(this.payloadController.payloadDetail());
            this.payloadController.detailOpen = false;
          },
          onSaveAs: (): void => {
            this.payloadController.saveAsPayload(this.payloadController.payloadDetail());
          },
          onDiscard: (): void => {
            this.payloadController.discardPayload(this.payloadController.payloadDetail());
            this.payloadController.detailOpen = false;
          },
          onClose: (): void => {
            this.payloadController.detailOpen = false;
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    .onAreaChange((_old: Area, area: Area) => {
      this.onRootArea(area);
    })
  }

  build() {
    Stack() {
      // 【层次】全屏共享背景（唯一一层）：平板 Embed 推挤模式下侧栏与主区看到同一张背景，
      // 不再被 contentPanel 的 60% 宽度裁切；侧栏容器叠加/推挤浮在其上。
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 160,
          colors: [[$r('app.color.bg_grad_top'), 0.0], [$r('app.color.bg_grad_mid'), 0.5],
            [$r('app.color.bg_grad_bottom'), 1.0]]
        })
      Column()
        .width(420)
        .height(420)
        .radialGradient({
          center: ['50%', '50%'],
          radius: '50%',
          colors: [[$r('app.color.glow_primary'), 0.0], ['rgba(56, 189, 248, 0.0)', 1.0]]
        })
        .position({ x: '60%', y: -90 })
      Column()
        .width(380)
        .height(380)
        .radialGradient({
          center: ['50%', '50%'],
          radius: '50%',
          colors: [[$r('app.color.glow_secondary'), 0.0], ['rgba(129, 140, 248, 0.0)', 1.0]]
        })
        .position({ x: -110, y: '76%' })

      SideBarContainer(SideBarContainerType.AUTO) {
        Column() {
          this.sideBarPanel()
        }
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
        // 侧栏材质对齐 HDS `HdsSideBar.isSideBarBlur`（真机实测基线，MatePad Mini + SpatialPhone）：
        //   HDS 面板中部 (6.5,23.1,55.0)/lum21.8、下部 (3.9,15.4,48.4)/lum15.7；
        //   旧 `backgroundBlurStyle(BACKGROUND_THIN)` 为 (18.6,26.6,44.7)/26.3 —— 明显偏灰偏亮、蓝色不足。
        // HDS 是「逐通道压暗 + 提饱和」的滤镜（R 压到 ~1/3、B 更高），叠色做不到 ⇒ 用 backgroundEffect：
        //   radius 30（模糊强度与 HDS 同量级：锐度 0.10~0.14）、saturation 1.15、brightness 0.93（非线性，见下）。
        // 实测结果 (5.5,22.2,57.8)/lum21.3 ⇒ 与 HDS 中部差 ≤3/通道。
        // 备注：brightness 非线性很强（0.95→lum26.0、0.88→12.6、0.93→21.3），调参时小步改。
        .backgroundEffect({ radius: 30, saturation: 1.15, brightness: 0.93 })
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
        Column() {
          this.contentPanel()
        }
        .width('100%')
        .height('100%')
        .padding({ top: this.getUIContext().px2vp(this.statusBarHeightPx) })
      }
      .showSideBar(this.drawerOpen)
      .showControlButton(false)
      .autoHide(false)
      .sideBarWidth(this.sideBySide ? '40%' : '80%')
      .minSideBarWidth(this.sideBySide ? 220 : '80%')
      .maxSideBarWidth(this.sideBySide ? 360 : '80%')
      .minContentWidth(360)
      .divider(null)
      .onChange((isShowSideBar: boolean): void => {
        // 状态单一真源:Embed 模式下侧栏可见性只由按钮/旋屏判定驱动,
        // 忽略容器内部回写(否则会与按钮切换互相覆盖,出现“图标变了但面板没动”)。
        if (this.sideBySide) {
          return;
        }
        this.setDrawerOpen(isShowSideBar);
      })

      if (!this.sideBySide && this.drawerOpen) {
        Row() {
          Column()
            .width('80%')
            .height('100%')
            .hitTestBehavior(HitTestMode.None)

          Column()
            .layoutWeight(1)
            .height('100%')
            .backgroundColor('#00000066')
            .onClick(() => {
              this.closeDrawer();
            })
        }
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.Transparent)
      }

      // 展开态的侧栏开关：侧栏面板会遮住标题栏内的材质圆片，故此处浮一个覆盖层按钮
      // （与闭合态同一位置/图标；材质作用域外无法生效，用系统半透明底保持旧版观感）。
      if (this.drawerOpen) {
        Button() {
          SymbolGlyph($r('sys.symbol.open_sidebar'))
            .fontSize(24)
            .fontColor([$r('sys.color.ohos_id_color_titlebar_icon')])
        }
        .width(40)
        .height(40)
        .borderRadius(20)
        .backgroundColor($r('sys.color.ohos_id_color_button_normal'))
        .position({
          x: 16,
          y: this.getUIContext().px2vp(this.statusBarHeightPx) + 8
        })
        .zIndex(999)
        .onClick(() => {
          const next: SideBarToggle = toggleSideBar(this.sideBySide, this.sidebarUserClosed, this.drawerOpen);
          this.sidebarUserClosed = next.userClosed;
          this.setDrawerOpen(next.open);
        })
      }

      // 设备详情弹窗（记住的设备行点击）：渲染在根 Stack ⇒ 平板下覆盖全屏，不被 contentPanel 裁切
      if (this.rememberedDetail !== undefined) {
        DeviceInfoDialog({
          deviceName: this.rememberedDetail.name,
          deviceId: this.rememberedDetail.id,
          deviceIdLabel: this.notify.resText($r('app.string.settings_device_id').id),
          paired: this.rememberedDetail.paired,
          pairedLabel: this.notify.resText($r('app.string.remembered_hint').id),
          unpairedLabel: this.notify.resText($r('app.string.remembered_unpaired').id),
          offlineLabel: this.notify.resText($r('app.string.device_offline').id),
          closeLabel: this.notify.resText($r('app.string.action_close').id),
          unpairLabel: this.notify.resText($r('app.string.unpair_action').id),
          unpairConfirmTitle: this.notify.resText($r('app.string.unpair_remembered_confirm_title').id),
          unpairConfirmMsg: this.notify.resText($r('app.string.unpair_remembered_confirm_msg').id),
          cancelLabel: this.notify.resText($r('app.string.action_cancel').id),
          onClose: (): void => {
            this.rememberedDetail = undefined;
          },
          onUnpairRemembered: (deviceId: string): void => {
            try {
              KcBridge.removeTrustedCertificate(deviceId);
              this.deviceController.setPairedFlag(deviceId, false);
              this.notify.toast(this.notify.resText($r('app.string.toast_unpair_remembered_ok').id));
              // 不关闭弹窗：onTrustChanged -> refreshRememberedDetail 会把状态刷新为「未配对」。
            } catch (e) {
              this.notify.toast(this.notify.resText($r('app.string.toast_unpair_remembered_fail').id));
            }
          }
        })
          .zIndex(1000)
      }

    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.bg_grad_bottom'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}

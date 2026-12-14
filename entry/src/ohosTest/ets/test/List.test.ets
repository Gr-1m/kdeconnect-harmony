// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//
// ohosTest 用例汇总入口（每个 *.test.ets 导出 default function 并在此登记）。
import packetRouterTest from './PacketRouter.test';
import pluginRegistryTest from './PluginRegistry.test';
import deviceControllerTest from './DeviceController.test';
import mousepadThrottleTest from './MousepadThrottle.test';
import mousepadInputTest from './MousepadInput.test';
import remoteInputKeymapTest from './RemoteInputKeymap.test';
import remoteInputPluginTest from './RemoteInputPlugin.test';
import notificationTest from './Notification.test';
import notificationPublishPlanTest from './NotificationPublishPlan.test';
import notificationPluginTest from './NotificationPlugin.test';
import payloadControllerTest from './PayloadController.test';
import trustCodecTest from './TrustCodec.test';
import payloadLogicTest from './PayloadLogic.test';
import pluginEventBusTest from './PluginEventBus.test';
import pluginDefaultsTest from './PluginDefaults.test';
import contractVersionTest from './ContractVersion.test';
import kcErrorTest from './KcError.test';
import layoutLogicTest from './LayoutLogic.test';
import trustLogicTest from './TrustLogic.test';
import connectTargetTest from './ConnectTarget.test';
import eventKindTest from './EventKind.test';
import shareIntentTest from './ShareIntent.test';
import kcBridgeContractTest from './KcBridgeContract.test';

export default function testsuite(): void {
  packetRouterTest();
  pluginRegistryTest();
  deviceControllerTest();
  mousepadThrottleTest();
  mousepadInputTest();
  remoteInputKeymapTest();
  remoteInputPluginTest();
  notificationTest();
  notificationPublishPlanTest();
  notificationPluginTest();
  payloadControllerTest();
  trustCodecTest();
  payloadLogicTest();
  pluginEventBusTest();
  pluginDefaultsTest();
  contractVersionTest();
  kcErrorTest();
  layoutLogicTest();
  trustLogicTest();
  connectTargetTest();
  eventKindTest();
  shareIntentTest();
  kcBridgeContractTest();
}

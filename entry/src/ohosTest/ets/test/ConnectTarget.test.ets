// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//
// 拨号目标解析回归（零 Kit 依赖 => 宿主 bun 与设备 hypium 双跑）。
import { describe, it, expect } from '@ohos/hypium';
import { resolveConnectTarget, ConnectTarget } from '../../../main/ets/common/ConnectTarget';
import { DeviceItem } from '../../../main/ets/model/DeviceModels';

function dev(id: string, host: string, port: number): DeviceItem {
  const d: DeviceItem = { id: id, name: 'd-' + id, host: host, tcpPort: port, deviceType: 'desktop', online: true };
  return d;
}

export default function connectTargetTest(): void {
  describe('ConnectTargetTest', () => {
    it('TestConnectTarget_explicitIdWins', 0, () => {
      const t: ConnectTarget | undefined = resolveConnectTarget('1.2.3.4', 1716, [dev('aaa', '1.2.3.4', 1716)], 'bbb');
      expect(t !== undefined).assertTrue();
      expect(t?.deviceId).assertEqual('bbb');
      expect(t?.protocolVersion).assertEqual(0);
    });

    it('TestConnectTarget_matchesDiscoveredByHostAndPort', 0, () => {
      const t: ConnectTarget | undefined = resolveConnectTarget('192.168.3.4', 1716,
        [dev('x', '192.168.3.5', 1716), dev('y', '192.168.3.4', 1716)], '');
      expect(t?.deviceId).assertEqual('y');
    });

    it('TestConnectTarget_portZeroAcceptsAnyKnownPort', 0, () => {
      const t: ConnectTarget | undefined = resolveConnectTarget('192.168.3.4', 0,
        [dev('y', '192.168.3.4', 1720)], '');
      expect(t?.deviceId).assertEqual('y');
    });

    it('TestConnectTarget_unknownHostOrPortMismatchReturnsUndefined', 0, () => {
      expect(resolveConnectTarget('10.0.0.9', 1716, [dev('y', '192.168.3.4', 1716)], '') === undefined)
        .assertTrue();
      expect(resolveConnectTarget('192.168.3.4', 1717, [dev('y', '192.168.3.4', 1716)], '') === undefined)
        .assertTrue();
      expect(resolveConnectTarget('  ', 1716, [], '') === undefined).assertTrue();
    });

    it('TestConnectTarget_singleKnownIdFallback', 0, () => {
      const t: ConnectTarget | undefined = resolveConnectTarget('192.168.3.4', 1716, [], '', ['peer-1']);
      expect(t?.deviceId).assertEqual('peer-1');
    });

    it('TestConnectTarget_multipleKnownIdsNoFallback', 0, () => {
      const t: ConnectTarget | undefined =
        resolveConnectTarget('192.168.3.4', 1716, [], '', ['peer-1', 'peer-2']);
      expect(t === undefined).assertTrue();
    });

    it('TestConnectTarget_explicitBeatsKnownFallback', 0, () => {
      const t: ConnectTarget | undefined =
        resolveConnectTarget('10.0.0.9', 1716, [], 'explicit', ['peer-1']);
      expect(t?.deviceId).assertEqual('explicit');
    });
  });
}

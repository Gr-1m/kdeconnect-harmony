// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//
// 信任状态纯逻辑回归（零 Kit 依赖 ⇒ 宿主 bun 与设备 hypium 双跑）。
import { describe, it, expect } from '@ohos/hypium';
import { applyPairedFlag, toRememberedDevices, PairedFlagResult } from '../../../main/ets/common/TrustLogic';
import { TrustedDevice } from '../../../main/ets/model/TrustModels';
import { RememberedDevice } from '../../../main/ets/model/DeviceModels';

function dev(id: string, paired: boolean, pairedAt: number): TrustedDevice {
  const d: TrustedDevice = { id: id, name: 'PC-' + id, certPem: 'PEM-' + id, pairedAt: pairedAt, paired: paired };
  return d;
}

export default function trustLogicTest(): void {
  describe('TrustLogicTest', () => {
    it('TestTrustLogic_unpairFlipsFlagAndKeepsIdentity', 0, () => {
      const src: TrustedDevice[] = [dev('a', true, 111), dev('b', true, 222)];
      const res: PairedFlagResult = applyPairedFlag(src, 'a', false, 999);
      expect(res.changed).assertTrue();
      expect(res.trusted[0].paired).assertFalse();
      // 解除配对保留 pairedAt / 证书 / 名称
      expect(res.trusted[0].pairedAt).assertEqual(111);
      expect(res.trusted[0].certPem).assertEqual('PEM-a');
      expect(res.trusted[0].name).assertEqual('PC-a');
      // 其它条目不受影响，且原数组未被就地修改
      expect(res.trusted[1].paired).assertTrue();
      expect(src[0].paired).assertTrue();
    });

    it('TestTrustLogic_pairSetsPairedAtNow', 0, () => {
      const res: PairedFlagResult = applyPairedFlag([dev('a', false, 111)], 'a', true, 777);
      expect(res.changed).assertTrue();
      expect(res.trusted[0].paired).assertTrue();
      expect(res.trusted[0].pairedAt).assertEqual(777);
    });

    it('TestTrustLogic_idempotentKeepsSameReference', 0, () => {
      const src: TrustedDevice[] = [dev('a', false, 111)];
      const res: PairedFlagResult = applyPairedFlag(src, 'a', false, 999);
      expect(res.changed).assertFalse();
      expect(res.trusted === src).assertTrue();
    });

    it('TestTrustLogic_unknownDeviceIsNoOp', 0, () => {
      const src: TrustedDevice[] = [dev('a', true, 111)];
      const res: PairedFlagResult = applyPairedFlag(src, 'zzz', false, 999);
      expect(res.changed).assertFalse();
      expect(res.trusted.length).assertEqual(1);
      expect(res.trusted[0].paired).assertTrue();
    });

    it('TestTrustLogic_rememberedProjectionMirrorsOrderAndFlags', 0, () => {
      const src: TrustedDevice[] = [dev('a', true, 1), dev('b', false, 2)];
      const rem: RememberedDevice[] = toRememberedDevices(src);
      expect(rem.length).assertEqual(2);
      expect(rem[0].id).assertEqual('a');
      expect(rem[0].paired).assertTrue();
      expect(rem[1].id).assertEqual('b');
      expect(rem[1].paired).assertFalse();
    });
  });
}

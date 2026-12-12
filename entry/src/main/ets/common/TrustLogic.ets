// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//
// 信任状态纯逻辑（零 Kit 依赖 => 宿主 bun + 设备 hypium 双跑）。
// 目的：把「配对标志变更」从 DeviceController 中抽成可测函数，避免「数组已更新但 UI 快照未刷新」这类分叉。

import { TrustedDevice } from '../model/TrustModels';
import { RememberedDevice } from '../model/DeviceModels';

export interface PairedFlagResult {
  trusted: TrustedDevice[];
  changed: boolean;
}

/** 置配对标志；未命中/已是目标值时不改数组（changed=false，返回原引用）。 */
export function applyPairedFlag(trusted: TrustedDevice[], deviceId: string, paired: boolean,
  now: number): PairedFlagResult {
  let changed: boolean = false;
  const next: TrustedDevice[] = trusted.map((t: TrustedDevice): TrustedDevice => {
    if (t.id !== deviceId || t.paired === paired) {
      return t;
    }
    changed = true;
    const item: TrustedDevice = {
      id: t.id,
      name: t.name,
      certPem: t.certPem,
      pairedAt: paired ? now : t.pairedAt,
      paired: paired
    };
    return item;
  });
  return { trusted: changed ? next : trusted, changed: changed };
}

/** 信任表 -> 侧栏「记住的设备」投影（顺序与字段一一对应）。 */
export function toRememberedDevices(trusted: TrustedDevice[]): RememberedDevice[] {
  return trusted.map((t: TrustedDevice): RememberedDevice => {
    const r: RememberedDevice = { id: t.id, name: t.name, paired: t.paired };
    return r;
  });
}

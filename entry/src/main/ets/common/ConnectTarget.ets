// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//
// 拨号目标解析（零 Kit 依赖 => 宿主 bun 与设备 hypium 双跑）。
// 背景：KDE Connect 26.12 起，TCP 前置包必须是 connection packet（带 targetDeviceId）。
// 已知目标 id 时优先走 targeted 连接；未知时回退旧 API（旧桌面/Android 仍兼容）。

import { DeviceItem } from '../model/DeviceModels';

export interface ConnectTarget {
  deviceId: string;
  // 0 = 未知；native 侧会填本端协议版本（当前 8）。
  protocolVersion: number;
}

/**
 * 解析拨号目标：
 * 1. 调用方显式给出 id（已连接设备/配对会话）→ 直接使用；
 * 2. 否则在已发现列表里按 host（+ 可选 port）匹配；
 * 3. 未命中 → undefined（由调用方回退旧 connectToPeer）。
 */
export function resolveConnectTarget(host: string, port: number, discovered: DeviceItem[],
  explicitId: string, knownIds: string[] = []): ConnectTarget | undefined {
  if (explicitId.length > 0) {
    const t: ConnectTarget = { deviceId: explicitId, protocolVersion: 0 };
    return t;
  }
  const h: string = host.trim();
  if (h.length === 0) {
    return undefined;
  }
  for (const d of discovered) {
    if (d.id.length === 0 || d.host !== h) {
      continue;
    }
    if (port > 0 && d.tcpPort > 0 && d.tcpPort !== port) {
      continue;
    }
    const t: ConnectTarget = { deviceId: d.id, protocolVersion: 0 };
    return t;
  }
  // 记住的设备回退：仅当候选唯一时采用。26.12 下未知 target 必然被对端 abort；
  // 若候选错配，对端会以 targetDeviceId 不符拒绝（安全失败），不会被误连。
  const candidates: string[] = knownIds.filter((id: string): boolean => id.length > 0);
  if (candidates.length === 1) {
    const t: ConnectTarget = { deviceId: candidates[0], protocolVersion: 0 };
    return t;
  }
  return undefined;
}

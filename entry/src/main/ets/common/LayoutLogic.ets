// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//
// 响应式布局 / 侧栏状态判定（零 Kit 依赖 ⇒ 宿主 bun 与设备 hypium 双跑）。
// 从 Index 页面抽出的纯判定，避免「UI 代码里散落魔法数字」且可回归。
//
// 判定口径（与既有实现一致）：
//   · 宽屏：宽度 ≥ 600vp；
//   · 横屏：宽 > 高；
//   · 并排侧栏（平板 Embed 推挤）：宽屏 && 横屏；
//   · 侧栏「强制展开」：并排模式 && 用户未主动收起（用于对抗 SideBarContainer 内部回写）。

export interface LayoutMode {
  isWide: boolean;
  isLandscape: boolean;
  sideBySide: boolean;
}

/** 无效尺寸（0/负/非有限数）返回 undefined，调用方应忽略本次测量。 */
export function computeLayoutMode(widthVp: number, heightVp: number): LayoutMode | undefined {
  if (!Number.isFinite(widthVp) || !Number.isFinite(heightVp) || widthVp <= 0 || heightVp <= 0) {
    return undefined;
  }
  const isWide: boolean = widthVp >= 600;
  const isLandscape: boolean = widthVp > heightVp;
  return { isWide: isWide, isLandscape: isLandscape, sideBySide: isWide && isLandscape };
}

/** 侧栏开关的单次点击结果（单一状态机，避免按钮与容器回写互相覆盖）。 */
export interface SideBarToggle {
  open: boolean;
  userClosed: boolean;
}

/**
 * 计算点击侧栏按钮后的状态。
 * · 并排/Embed：直接按当前可见状态取反，userClosed 与 open 保持一致；
 * · 抽屉/Overlay：只切 open，userClosed 不参与（保持原值）。
 */
export function toggleSideBar(sideBySide: boolean, userClosed: boolean, drawerOpen: boolean): SideBarToggle {
  if (sideBySide) {
    const open: boolean = !drawerOpen;
    return { open: open, userClosed: !open };
  }
  return { open: !drawerOpen, userClosed: userClosed };
}

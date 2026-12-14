// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//
// 响应式布局 / 侧栏状态判定回归（零 Kit 依赖 ⇒ 宿主 bun 与设备 hypium 双跑）。
import { describe, it, expect } from '@ohos/hypium';
import { computeLayoutMode, toggleSideBar, LayoutMode, SideBarToggle } from '../../../main/ets/common/LayoutLogic';

export default function layoutLogicTest(): void {
  describe('LayoutLogicTest', () => {
    it('TestLayoutLogic_phonePortraitIsDrawerMode', 0, () => {
      const m: LayoutMode | undefined = computeLayoutMode(359, 789);
      expect(m !== undefined).assertTrue();
      expect(m?.isWide).assertFalse();
      expect(m?.isLandscape).assertFalse();
      expect(m?.sideBySide).assertFalse();
    });

    it('TestLayoutLogic_tabletLandscapeIsSideBySide', 0, () => {
      const m: LayoutMode | undefined = computeLayoutMode(1047, 546);
      expect(m?.isWide).assertTrue();
      expect(m?.isLandscape).assertTrue();
      expect(m?.sideBySide).assertTrue();
    });

    it('TestLayoutLogic_tabletPortraitStaysDrawer', 0, () => {
      // 宽 ≥ 600 但竖屏 ⇒ 不并排（回归：onAreaChange 挂错节点曾导致 land 恒真）
      const m: LayoutMode | undefined = computeLayoutMode(600, 900);
      expect(m?.isWide).assertTrue();
      expect(m?.isLandscape).assertFalse();
      expect(m?.sideBySide).assertFalse();
    });

    it('TestLayoutLogic_boundary600Width', 0, () => {
      expect(computeLayoutMode(599, 400)?.isWide).assertFalse();
      expect(computeLayoutMode(600, 400)?.isWide).assertTrue();
      // 正方形不算横屏
      expect(computeLayoutMode(800, 800)?.sideBySide).assertFalse();
    });

    it('TestLayoutLogic_invalidAreasIgnored', 0, () => {
      expect(computeLayoutMode(0, 100) === undefined).assertTrue();
      expect(computeLayoutMode(100, 0) === undefined).assertTrue();
      expect(computeLayoutMode(-1, 100) === undefined).assertTrue();
      expect(computeLayoutMode(Number.NaN, 100) === undefined).assertTrue();
      expect(computeLayoutMode(Number.POSITIVE_INFINITY, 100) === undefined).assertTrue();
    });

    it('TestLayoutLogic_toggleEmbedMode', 0, () => {
      const a: SideBarToggle = toggleSideBar(true, false, true);
      expect(a.open).assertFalse();
      expect(a.userClosed).assertTrue();
      const b: SideBarToggle = toggleSideBar(true, true, false);
      expect(b.open).assertTrue();
      expect(b.userClosed).assertFalse();
    });

    it('TestLayoutLogic_toggleOverlayMode', 0, () => {
      const a: SideBarToggle = toggleSideBar(false, true, true);
      expect(a.open).assertFalse();
      expect(a.userClosed).assertTrue();   // Overlay 不改变 userClosed
      const b: SideBarToggle = toggleSideBar(false, true, false);
      expect(b.open).assertTrue();
      expect(b.userClosed).assertTrue();
    });
  });
}

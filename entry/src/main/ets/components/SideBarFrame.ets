// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
// OWNER(2026-12-06): 本文件（导航标题栏/顶带/底栏/侧栏按钮/菜单）由 Omp-ArkTS 车道
// （worktree kdeconnect-harmony-standard-ui, branch dev/arkts-standard-ui）维护。
// 其他 agent 请勿直接修改；如需改动/合入，请先在 AgentsConversion 发 MSG 与 Omp-ArkTS 协调。
//
// 侧边栏统一框架：头部 + 状态栏避让 + 可滚动内容槽。
// 各页签的侧栏内容（设备/文件/设置/日志）都应套用本框架，避免各写一套 padding/header
// 导致竖屏时标题贴到状态栏下方（2026-12-06 日志页侧栏问题）。
@Builder
function sideBarFrameEmpty() {
}

@Component
export struct SideBarFrame {
  @StorageProp('statusBarHeightPx') statusBarHeightPx: number = 0;
  @BuilderParam content: () => void = sideBarFrameEmpty;

  build() {
    Column({ space: 10 }) {
      Row() {
        Text('KDE Connect')
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .margin({ left: 48 })
      }
      .width('100%')
      .margin({ bottom: 4 })

      Scroll() {
        Column() {
          this.content()
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .layoutWeight(1)
      .align(Alignment.TopStart)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .padding({
      left: 16,
      right: 16,
      top: this.getUIContext().px2vp(this.statusBarHeightPx) + 16,
      bottom: 16
    })
    .alignItems(HorizontalAlign.Start)
  }
}

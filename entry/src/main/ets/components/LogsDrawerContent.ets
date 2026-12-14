// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
// OWNER(2026-12-06): 本文件（导航标题栏/顶带/底栏/侧栏按钮/菜单）由 Omp-ArkTS 车道
// （worktree kdeconnect-harmony-standard-ui, branch dev/arkts-standard-ui）维护。
// 其他 agent 请勿直接修改；如需改动/合入，请先在 AgentsConversion 发 MSG 与 Omp-ArkTS 协调。
//
// 日志页侧栏：套用统一的 SideBarFrame（原框架：头部 + 状态栏避让 + 滚动内容槽）。
import { SideBarFrame } from './SideBarFrame';

@Component
export struct LogsDrawerContent {
  onClearLogs: () => void = () => {};

  build() {
    SideBarFrame() {
      Column({ space: 12 }) {
        Text($r('app.string.log_title'))
          .fontSize(12)
          .fontColor($r('app.color.text_muted'))
          .width('100%')
          .padding({ left: 12, top: 8 })

        Column({ space: 10 }) {
          Text($r('app.string.logs_drawer_hint'))
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .width('100%')
          Button($r('app.string.logs_clear'))
            .fontSize(13)
            .height(36)
            .width('100%')
            .backgroundColor($r('app.color.chip_bg'))
            .fontColor($r('app.color.text_primary'))
            .borderRadius(10)
            .onClick(() => {
              this.onClearLogs();
            })
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 12, bottom: 12 })
        .borderRadius(14)
        .backgroundColor($r('app.color.card_bg'))
        .border({ width: 1, color: $r('app.color.card_border') })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
  }
}

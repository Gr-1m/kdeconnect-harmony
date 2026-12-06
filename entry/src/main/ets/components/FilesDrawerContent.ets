// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
import { GlassCard } from './GlassCard';
import { OptionPill } from './OptionPill';

@Component
export struct FilesDrawerContent {
  @StorageProp('statusBarHeightPx') statusBarHeightPx: number = 0;
  // S2 §3.5：接收文件自动保存开关（由页面写入 AppStorage，面板被 HdsSideBar 缓存也不会失联）
  @StorageLink('autoSaveFiles') autoSaveFiles: boolean = true;
  // CCR-5：接收前确认（offer 模式）+ 自动接受超时；页面 @Watch 负责持久化并调用 native
  @StorageLink('offerMode') offerMode: boolean = false;
  @StorageLink('autoAcceptSec') autoAcceptSec: number = 10;
  // MSG236 ①：清除接收历史（由页面持有实现；本组件只做二次确认 + 回调）
  onClearHistory: () => void = () => {
  };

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

      Column({ space: 16 }) {
        Row({ space: 12 }) {
          Text($r('app.string.file_notify_toggle'))
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
            .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: true })
            .enabled(false)
            .onChange(() => {})
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 12, bottom: 12 })
        .borderRadius(14)
        .backgroundColor($r('app.color.card_bg'))
        .border({ width: 1, color: $r('app.color.card_border') })

        Row({ space: 12 }) {
          Text($r('app.string.file_autosave_toggle'))
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
            .layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.autoSaveFiles })
            .enabled(true)
            .onChange((isOn: boolean) => {
              // 写 AppStorage → 页面 @Watch 负责持久化与门控
              this.autoSaveFiles = isOn;
            })
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 12, bottom: 12 })
        .borderRadius(14)
        .backgroundColor($r('app.color.card_bg'))
        .border({ width: 1, color: $r('app.color.card_border') })

        // CCR-5：接收前确认（offer 模式）——native setAcceptMode/setAutoAcceptSec
        Column({ space: 8 }) {
          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text($r('app.string.file_offer_mode'))
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
              Text($r('app.string.file_offer_mode_desc'))
                .fontSize(10)
                .fontColor($r('app.color.text_muted'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.offerMode })
              .enabled(true)
              .onChange((isOn: boolean) => {
                // 写 AppStorage → 页面 @Watch 负责持久化并调用 native
                this.offerMode = isOn;
              })
          }
          .width('100%')

          if (this.offerMode) {
            Text($r('app.string.file_offer_auto_accept'))
              .fontSize(11)
              .fontColor($r('app.color.text_muted'))
              .width('100%')
            Row({ space: 8 }) {
              OptionPill({
                label: '10s',
                active: this.autoAcceptSec === 10,
                onPick: (): void => {
                  this.autoAcceptSec = 10;
                }
              })
              OptionPill({
                label: '30s',
                active: this.autoAcceptSec === 30,
                onPick: (): void => {
                  this.autoAcceptSec = 30;
                }
              })
              OptionPill({
                label: '60s',
                active: this.autoAcceptSec === 60,
                onPick: (): void => {
                  this.autoAcceptSec = 60;
                }
              })
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 12, bottom: 12 })
        .borderRadius(14)
        .backgroundColor($r('app.color.card_bg'))
        .border({ width: 1, color: $r('app.color.card_border') })

        Row({ space: 12 }) {
          Text($r('app.string.files_history_clear'))
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
            .layoutWeight(1)
          Button($r('app.string.files_history_clear'))
            .fontSize(12)
            .height(32)
            .backgroundColor($r('app.color.danger_bg'))
            .fontColor($r('app.color.danger_text'))
            .borderRadius(8)
            .onClick((): void => {
              AlertDialog.show({
                title: $r('app.string.files_history_clear'),
                message: $r('app.string.files_history_clear_confirm'),
                primaryButton: {
                  value: $r('app.string.action_cancel'),
                  action: (): void => {
                  }
                },
                secondaryButton: {
                  value: $r('app.string.files_history_clear'),
                  fontColor: $r('app.color.danger_text'),
                  action: (): void => {
                    this.onClearHistory();
                  }
                }
              });
            })
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 12, bottom: 12 })
        .borderRadius(14)
        .backgroundColor($r('app.color.card_bg'))
        .border({ width: 1, color: $r('app.color.card_border') })

        Text($r('app.string.coming_soon'))
          .fontSize(12)
          .fontColor($r('app.color.text_muted'))
          .width('100%')
          .textAlign(TextAlign.Center)
      }
      .width('100%')
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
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

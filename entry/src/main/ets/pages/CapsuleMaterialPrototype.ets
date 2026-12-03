// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
import uiMaterial from '@ohos.arkui.uiMaterial';
import { CommonModifier } from '@ohos.arkui.modifier';

class CapsuleBarModifier extends CommonModifier {
  private style: uiMaterial.ImmersiveStyle;

  constructor(style: uiMaterial.ImmersiveStyle) {
    super();
    this.style = style;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    instance.margin({ left: 16, right: 16, bottom: 16 });
    instance.height(68);
    instance.borderRadius(34);
    instance.backgroundColor(Color.Transparent);
    instance.systemMaterial(new uiMaterial.ImmersiveMaterial({
      style: this.style,
      materialColor: '#33000000',
      applyShadow: true,
      interactive: true
    }));
  }
}

@Entry
@Component
struct CapsuleMaterialPrototype {
  @State styleIndex: number = 0;
  @State immersiveSupported: boolean = false;
  private styles: Array<uiMaterial.ImmersiveStyle> = [
    uiMaterial.ImmersiveStyle.ULTRA_THIN,
    uiMaterial.ImmersiveStyle.THIN,
    uiMaterial.ImmersiveStyle.REGULAR,
    uiMaterial.ImmersiveStyle.THICK
  ];
  private styleNames: Array<string> = ['Ultra Thin', 'Thin', 'Regular', 'Thick'];

  aboutToAppear(): void {
    try {
      this.immersiveSupported = uiMaterial.isImmersiveMaterialSupported();
    } catch (e) {
      this.immersiveSupported = false;
    }
  }

  private makeBarModifier(): CommonModifier {
    return new CapsuleBarModifier(this.styles[this.styleIndex]);
  }
  @Builder
  pageContent(title: string, color: string) {
    Column({ space: 10 }) {
      Text(title)
        .fontSize(26)
        .fontWeight(FontWeight.Bold)
        .fontColor('#EAF2FF')
      Text('standard Tabs + barFloatingStyle → material must be in TabBar region')
        .fontSize(12)
        .fontColor('#9FB0CC')
        .width('80%')
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor(Color.Transparent)
  }

  @Builder
  tabItem(icon: Resource, label: string) {
    Column({ space: 3 }) {
      SymbolGlyph(icon)
        .fontSize(24)
        .fontColor(['#7DD3FC'])
      Text(label)
        .fontSize(10)
        .fontColor('#EAF2FF')
    }
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column()
        .width('100%')
        .height(310)
        .linearGradient({
          angle: 0,
          colors: [['#1B4D7A', 0.0], ['#D88A55', 0.45], ['#E8D8C8', 0.75], ['#6B8EAE', 1.0]]
        })
        .position({ x: 0, y: '68%' })

      Tabs({ barPosition: BarPosition.End, barModifier: this.makeBarModifier() }) {
        TabContent() {
          this.pageContent('Devices', '#101A33')
        }
        .tabBar(this.tabItem($r('sys.symbol.house'), 'Devices'))

        TabContent() {
          this.pageContent('Files', '#101A33')
        }
        .tabBar(this.tabItem($r('sys.symbol.folder'), 'Files'))

        TabContent() {
          this.pageContent('Settings', '#101A33')
        }
        .tabBar(this.tabItem($r('sys.symbol.gearshape'), 'Settings'))

        TabContent() {
          this.pageContent('Logs', '#101A33')
        }
        .tabBar(this.tabItem($r('sys.symbol.text_alignleft'), 'Logs'))
      }
      .barPosition(BarPosition.End)
      .barMode(BarMode.Fixed)
      .barOverlap(true)
      .barBackgroundColor(Color.Transparent)
      .barBackgroundBlurStyle(BlurStyle.NONE)
      .width('100%')
      .height('100%')

      Column({ space: 10 }) {
        Text('uiMaterial.ImmersiveMaterial')
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor('#EAF2FF')
        Text('style = ' + this.styleNames[this.styleIndex])
          .fontSize(12)
          .fontColor('#7DD3FC')
        Row({ space: 8 }) {
          ForEach(this.styleNames, (name: string, index: number) => {
            Button(name)
              .fontSize(11)
              .height(30)
              .backgroundColor(index === this.styleIndex ? '#330A84D8' : '#14FFFFFF')
              .fontColor('#EAF2FF')
              .borderRadius(15)
              .onClick(() => {
                this.styleIndex = index;
              })
          })
        }
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 52 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .linearGradient({
      angle: 160,
      colors: [['#0B1026', 0.0], ['#111C3E', 0.5], ['#0D2B4D', 1.0]]
    })
  }
}

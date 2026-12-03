// SPDX-FileCopyrightText: 2026 KDE Connect HarmonyOS contributors
// SPDX-License-Identifier: GPL-2.0-or-later
//
// 底栏材质对照页（实验用，不入产品路由）。同一背景/内容/图标文案，只换底栏实现：
//   A 自绘胶囊：Tabs(barHeight 0) + 自绘 Row + 毛玻璃（不接受系统材质）
//   B 标准 Tabs + barFloatingStyle({ systemMaterial })        ← 官方材质生效区域
//   C HdsTabs + barFloatingStyle({ systemMaterialEffect })    ← 产品当前路径
//   D 标准 Tabs + CommonModifier(systemMaterial)              ← 上一轮原型路径
// 顶部按钮切换变体；「blur」按钮切换 barBackgroundBlurStyle（Regular/NONE），用于验证它是否盖住材质。
import uiMaterial from '@ohos.arkui.uiMaterial';
import { CommonModifier } from '@ohos.arkui.modifier';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { HdsTabs, HdsTabsController, hdsMaterial } from '@kit.UIDesignKit';

class BarCapsuleModifier extends CommonModifier {
  private materialStyle: uiMaterial.ImmersiveStyle;

  constructor(style: uiMaterial.ImmersiveStyle) {
    super();
    this.materialStyle = style;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    instance.margin({ left: 16, right: 16, bottom: 16 });
    instance.height(64);
    instance.borderRadius(32);
    instance.backgroundColor(Color.Transparent);
    instance.systemMaterial(new uiMaterial.ImmersiveMaterial({
      style: this.materialStyle,
      materialColor: $r('app.color.pill_material'),
      applyShadow: true,
      interactive: true
    }));
  }
}

@Entry
@Component
struct CapsuleBarCompare {
  @State variantIndex: number = 1;
  @State currentTab: number = 0;
  @State barBlurRegular: boolean = false;
  @State hdsLevelIndex: number = 0;
  private tabsController: TabsController = new TabsController();
  private hdsController: HdsTabsController = new HdsTabsController();
  private variantNames: string[] = ['A 自绘', 'B Tabs', 'C HDS', 'D Mod'];
  private levelNames: string[] = ['ADAPTIVE', 'EXQUISITE', 'GENTLE', 'SMOOTH'];
  private levels: Array<hdsMaterial.MaterialLevel> = [
    hdsMaterial.MaterialLevel.ADAPTIVE,
    hdsMaterial.MaterialLevel.EXQUISITE,
    hdsMaterial.MaterialLevel.GENTLE,
    hdsMaterial.MaterialLevel.SMOOTH
  ];
  private tabLabels: string[] = ['设备', '文件', '设置', '日志'];
  private tabIndexes: number[] = [0, 1, 2, 3];
  private listRows: number[] = [0, 1, 2, 3, 4, 5, 6, 7];

  private iconOf(index: number): Resource {
    if (index === 0) {
      return $r('sys.symbol.house');
    }
    if (index === 1) {
      return $r('sys.symbol.folder');
    }
    if (index === 2) {
      return $r('sys.symbol.gearshape');
    }
    return $r('sys.symbol.text_alignleft');
  }

  private blurStyle(): BlurStyle {
    return this.barBlurRegular ? BlurStyle.Regular : BlurStyle.NONE;
  }

  aboutToAppear(): void {
    // 对照实验固定在暗色主题（用户反馈的场景），避免模拟器亮色模式干扰判定
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      ctx.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
    } catch (e) {
      console.warn('setColorMode failed: ' + (e instanceof Error ? e.message : 'unknown'));
    }
  }

  @Builder
  tabItem(index: number) {
    Column({ space: 3 }) {
      SymbolGlyph(this.iconOf(index))
        .fontSize(22)
        .fontColor([index === this.currentTab ? $r('app.color.accent_text') : $r('app.color.text_secondary')])
      Text(this.tabLabels[index])
        .fontSize(10)
        .fontColor(index === this.currentTab ? $r('app.color.accent_text') : $r('app.color.text_secondary'))
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  pageBody(title: string) {
    Column() {
      Text(title)
        .fontSize(28)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))
        .margin({ top: this.variantIndex === 2 ? 152 : 104, bottom: 16 })
      List({ space: 12 }) {
        ForEach(this.listRows, (row: number): void => {
          ListItem() {
            Row() {
              Column({ space: 4 }) {
                Text('设备 ' + (row + 1).toString())
                  .fontSize(16)
                  .fontColor($r('app.color.text_primary'))
                Text('kdeconnect · 已连接')
                  .fontSize(12)
                  .fontColor($r('app.color.text_secondary'))
              }
              .alignItems(HorizontalAlign.Start)
              Blank()
              Text(row % 2 === 0 ? '82%' : '--')
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
            }
            .width('100%')
            .height(76)
            .padding(16)
            .backgroundColor($r('app.color.card_bg'))
            .borderRadius(18)
            .border({ width: 1, color: $r('app.color.card_border') })
          }
        }, (row: number): string => row.toString())
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, bottom: 120 })
  }

  @Builder
  tabContents() {
    TabContent() {
      this.pageBody('设备')
    }
    .tabBar(this.tabItem(0))

    TabContent() {
      this.pageBody('文件')
    }
    .tabBar(this.tabItem(1))

    TabContent() {
      this.pageBody('设置')
    }
    .tabBar(this.tabItem(2))

    TabContent() {
      this.pageBody('日志')
    }
    .tabBar(this.tabItem(3))
  }

  // A：系统 TabBar 高度压到 0，胶囊纯自绘（毛玻璃，无系统材质）
  @Builder
  selfDrawnTabContent() {
    Tabs({ barPosition: BarPosition.End, controller: this.tabsController }) {
      this.tabContents()
    }
    .barHeight(0)
    .barMode(BarMode.Fixed)
    .width('100%')
    .height('100%')
    .barBackgroundColor(Color.Transparent)
    .onChange((index: number): void => {
      this.currentTab = index;
    })
  }

  @Builder
  capsuleOverlay() {
    Column() {
      Row({ space: 4 }) {
        ForEach(this.tabIndexes, (index: number): void => {
          Column({ space: 3 }) {
            SymbolGlyph(this.iconOf(index))
              .fontSize(22)
              .fontColor([index === this.currentTab ? $r('app.color.accent_text') : $r('app.color.text_secondary')])
            Text(this.tabLabels[index])
              .fontSize(10)
              .fontColor(index === this.currentTab ? $r('app.color.accent_text') : $r('app.color.text_secondary'))
          }
          .layoutWeight(1)
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .borderRadius(26)
          .backgroundColor(index === this.currentTab ? $r('app.color.accent_soft') : Color.Transparent)
          .onClick((): void => {
            this.currentTab = index;
            this.tabsController.changeIndex(index);
          })
        }, (index: number): string => index.toString())
      }
      .width('100%')
      .height(64)
      .padding({ left: 6, right: 6 })
      .backgroundColor($r('app.color.pill_material'))
      .backgroundBlurStyle(BlurStyle.BACKGROUND_THIN)
      .border({ width: 1, color: $r('app.color.bar_border') })
      .borderRadius(32)
      .shadow({ radius: 24, color: '#40000000', offsetY: 8 })
    }
    .width('100%')
    .padding({ left: 16, right: 16, bottom: 16 })
    .hitTestBehavior(HitTestMode.Transparent)
  }

  // B：标准 Tabs + barFloatingStyle.systemMaterial（官方材质生效区域）
  @Builder
  floatingStyleTabs() {
    Tabs({ barPosition: BarPosition.End, controller: this.tabsController }) {
      this.tabContents()
    }
    .barPosition(BarPosition.End)
    .barMode(BarMode.Fixed)
    .barOverlap(true)
    .barBackgroundColor(Color.Transparent)
    .barBackgroundBlurStyle(this.blurStyle())
    .barFloatingStyle({
      barSideMargin: 16,
      barBottomMargin: 16,
      maskColor: '#00000000',
      maskHeight: 96,
      systemMaterial: new uiMaterial.ImmersiveMaterial({
        style: uiMaterial.ImmersiveStyle.REGULAR,
        materialColor: $r('app.color.pill_material'),
        applyShadow: true,
        interactive: true
      })
    })
    .width('100%')
    .height('100%')
    .onChange((index: number): void => {
      this.currentTab = index;
    })
  }

  // C：HdsTabs + ADAPTIVE 系统材质（产品当前配置）
  @Builder
  hdsTabs() {
    HdsTabs({ controller: this.hdsController }) {
      this.tabContents()
    }
    .barPosition(BarPosition.End)
    .barMode(BarMode.Fixed)
    .barOverlap(true)
    .barBackgroundColor(Color.Transparent)
    .barBackgroundBlurStyle(this.blurStyle())
    .barFloatingStyle({
      barBottomMargin: 16,
      gradientMask: { maskColor: '#00000000', maskHeight: 96 },
      systemMaterialEffect: {
        materialType: hdsMaterial.MaterialType.ADAPTIVE,
        materialLevel: this.levels[this.hdsLevelIndex]
      }
    })
    .width('100%')
    .height('100%')
    .onChange((index: number): void => {
      this.currentTab = index;
    })
  }

  // D：标准 Tabs + CommonModifier 给整条 TabBar 设材质（上一轮原型）
  @Builder
  modifierTabs() {
    Tabs({
      barPosition: BarPosition.End,
      controller: this.tabsController,
      barModifier: new BarCapsuleModifier(uiMaterial.ImmersiveStyle.REGULAR)
    }) {
      this.tabContents()
    }
    .barPosition(BarPosition.End)
    .barMode(BarMode.Fixed)
    .barOverlap(true)
    .barBackgroundColor(Color.Transparent)
    .barBackgroundBlurStyle(this.blurStyle())
    .width('100%')
    .height('100%')
    .onChange((index: number): void => {
      this.currentTab = index;
    })
  }

  @Builder
  controlBar() {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        ForEach(this.tabIndexes, (index: number): void => {
          Button(this.variantNames[index])
            .fontSize(11)
            .height(30)
            .padding({ left: 10, right: 10 })
            .backgroundColor(index === this.variantIndex
              ? $r('app.color.accent_soft')
              : $r('app.color.chip_bg'))
            .fontColor($r('app.color.text_primary'))
            .borderRadius(15)
            .onClick((): void => {
              this.variantIndex = index;
            })
        }, (index: number): string => index.toString())
        Blank()
        Button(this.barBlurRegular ? 'blur R' : 'blur N')
          .fontSize(10)
          .height(30)
          .padding({ left: 8, right: 8 })
          .backgroundColor($r('app.color.chip_bg'))
          .fontColor($r('app.color.text_primary'))
          .borderRadius(15)
          .onClick((): void => {
            this.barBlurRegular = !this.barBlurRegular;
          })
      }
      .width('100%')

      if (this.variantIndex === 2) {
        Row({ space: 6 }) {
          Text('HDS level')
            .fontSize(10)
            .fontColor($r('app.color.text_muted'))
          ForEach(this.tabIndexes, (index: number): void => {
            Button(this.levelNames[index])
              .fontSize(10)
              .height(26)
              .padding({ left: 8, right: 8 })
              .backgroundColor(index === this.hdsLevelIndex
                ? $r('app.color.accent_soft')
                : $r('app.color.chip_bg'))
              .fontColor($r('app.color.text_primary'))
              .borderRadius(13)
              .onClick((): void => {
                this.hdsLevelIndex = index;
              })
          }, (index: number): string => index.toString())
          Blank()
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 52 })
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 160,
          colors: [[$r('app.color.bg_grad_top'), 0.0], [$r('app.color.bg_grad_mid'), 0.5],
            [$r('app.color.bg_grad_bottom'), 1.0]]
        })
      Column()
        .width(420)
        .height(420)
        .radialGradient({
          center: ['50%', '50%'],
          radius: '50%',
          colors: [[$r('app.color.glow_primary'), 0.0], ['rgba(56, 189, 248, 0.0)', 1.0]]
        })
        .position({ x: '60%', y: -90 })
      Column()
        .width(380)
        .height(380)
        .radialGradient({
          center: ['50%', '50%'],
          radius: '50%',
          colors: [[$r('app.color.glow_secondary'), 0.0], ['rgba(129, 140, 248, 0.0)', 1.0]]
        })
        .position({ x: -110, y: '76%' })

      if (this.variantIndex === 0) {
        Stack({ alignContent: Alignment.Bottom }) {
          this.selfDrawnTabContent()
          this.capsuleOverlay()
        }
        .width('100%')
        .height('100%')
      } else if (this.variantIndex === 1) {
        this.floatingStyleTabs()
      } else if (this.variantIndex === 2) {
        this.hdsTabs()
      } else {
        this.modifierTabs()
      }

      this.controlBar()
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.bg_grad_bottom'))
  }
}

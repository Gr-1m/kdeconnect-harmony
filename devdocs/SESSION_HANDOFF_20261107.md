# Session Handoff — 2026-11-07

> 本会话即将删除；新会话建议一个 Native、一个 ArkTS。本文记录当前结论、实验证据、代码状态、未决问题与分线建议。
> 本文是工作区交接文档，不是已提交仓库内容。

## 1. 当前仓库 / 设备状态

- 仓库：`/home/cagp/WorkSpace2/kdeconnect-harmony`
- 当前分支：`exp/uiMaterial-capsule`
- HEAD：`c12c1ee fix(ui): 恢复透明 gradientMask，消除抽屉动画底部黑区`
- `origin/main`：`c683d29`；本地领先 **1** 个提交（`c12c1ee` 未 push）
- `main` 也指向 `c12c1ee`（gradientMask 修复已提交，未 push）
- 工作区未提交：
  - `M entry/src/main/ets/entryability/EntryAbility.ets` — 临时启动 `pages/CapsuleMaterialPrototype`
  - `M entry/src/main/resources/base/profile/main_pages.json` — 注册原型页
  - `?? entry/src/main/ets/pages/CapsuleMaterialPrototype.ets` — 标准 Tabs + CommonModifier + ImmersiveMaterial 原型
  - `M tools/build-both.sh` — 本地只部署手机（非本会话意图，不要擅自回退）
- Stash：
  - `stash@{0}`：`bg/capsule experiments 2026-11-07 before uiMaterial`（背景层实验）
  - `stash@{1}`：更早的 WIP
- 5559 当前安装的是 **CapsuleMaterialPrototype 原型**，不是产品 `Index`。
- 产品版本号：`0.8.3` / versionCode `7`。

## 2. 本会话核心问题

用户反馈：暗色主题下底部导航胶囊有灰带；亮色主题不明显；手机（Strong）比双折叠（Balanced）严重；抽屉动画时曾出现黑色层。

目标是找到 UI 层级/材质/背景中的真实来源，并评估标准 `uiMaterial.ImmersiveMaterial` 是否能替代 HdsTabs 胶囊。

## 3. 已确认结论

### 3.1 Black layer（抽屉动画）

- 根因：`gradientMask` 缺失时，HdsTabs 默认底部渐隐遮罩在暗色下形成黑/灰层。
- 修复：恢复
  ```typescript
  gradientMask: { maskColor: '#00000000', maskHeight: 96 }
  ```
- 用户已确认：黑层消失。
- 已提交：`c12c1ee`（未 push）。

### 3.2 card_bg 已排除

- 将 `base`/`dark` 的 `card_bg` 改为 `#00000000` 后：
  - 卡片区域背景变化；
  - **胶囊区域像素 diff 仅 0.13**；
  - 用户确认灰带仍在。
- 结论：灰带不是 `card_bg` 内容透过造成。

### 3.3 barBackgroundBlurStyle 有强相关，但不是唯一解释

- `BlurStyle.Regular → NONE` 后，在“深色主题 + 底部有内容”的状态下灰带明显减弱/消失（截图与像素差异）。
- 但后续背景层与材质实验显示：
  - 系统 Strong/Balanced/Soft 会改变材质表现；
  - 暗色平坦背景本身会让材质呈灰；
  - 因此不能把它简单归因于单一属性。
- CodeArts MSG192 复核：`Regular → NONE` 有证据，通过；`barBackgroundColor → bar_bg` 属补偿改动，需确认意图。
- 注意：当前 `exp/uiMaterial-capsule` 分支的 `Index.ets` 仍是 `c12c1ee` 基线（Regular + Transparent + root bg），并未包含之前实验的 NONE/bar_bg/root transparent；那些在 `stash@{0}`。

### 3.4 背景层实验

`contentPanel` 实际有 4 个绘制层：

1. 根 Stack `backgroundColor(bg_grad_bottom)`
2. 全屏 `linearGradient(bg_grad_top/mid/bottom)`
3. 420×420 顶部 `radialGradient(glow_primary)`
4. 380×380 底部 `radialGradient(glow_secondary)`，位于 `y:76%`，正好在胶囊后方

实验截图目录：`/home/cagp/WorkSpace2/bg-experiment/`

- `all.jpeg`：全部层
- `no_glows.jpeg`：隐藏两个 radial glow
- `solid_only.jpeg`：仅根底色
- `bottom_only.jpeg`：只保留底部 glow
- `top_only.jpeg`：只保留顶部 glow
- `no_root_color.jpeg`：根底色透明，其他层保留
- `contact_sheet_all.jpeg`：汇总

结果：截图层面胶囊灰带不够可辨；用户口头反馈“仍有”。背景层不是唯一决定因素，但底部亮色内容会显著影响材质观感（参考“我的华为”）。

### 3.5 标准 uiMaterial 实验

#### 自绘 Row（不在支持区域）

- `CapsuleMaterialPrototype` 最初使用自定义 `Row().systemMaterial(...)`。
- 官方限制：`systemMaterial` 仅在 Navigation/NavDestination 标题栏，或横向 Tabs 的 `barPosition=End` 底部 TabBar 内生效；范围外材质失活。
- 因此：
  - 四个 style 点击后 **胶囊像素不变**；
  - 不跟随系统 Strong/Balanced/Soft；
  - 视觉上“清透好看”主要是透明背景 + 下方亮色内容，而不是真实材质。

#### 标准 Tabs + `barFloatingStyle`

- 使用 `Tabs(barPosition: End)` + `barFloatingStyle({ systemMaterial, ... })`。
- 四个 style 出现实际像素变化（Regular/Thick 明显）。
- 属于官方支持区域，理论/实测上可跟随系统沉浸设置。
- 但视觉偏灰，原因是底部内容平坦深色；补亮色渐变带后会好很多。

#### 标准 Tabs + `CommonModifier`

- 当前原型最后一版：`Tabs({ barPosition: End, barModifier })`，在 `CommonModifier.applyNormalAttribute` 中设置 margin/height/borderRadius/backgroundColor/systemMaterial。
- 构建/安装成功，5559 当前即该原型。
- 截图：`/home/cagp/WorkSpace2/commonmodifier_proto.jpeg`
- 视觉仍不如之前自绘版通透，但它是官方支持区域，具备系统跟随能力。

### 3.6 系统 Strong / Balanced / Soft

- 系统“我的华为”设置页占用截图中可见：Strong / Balanced / Soft，当前为 Balanced。
- 用户实测：手机 Strong、灰带明显；双折叠 Balanced、观感更好。
- HDS `ADAPTIVE` 会随系统策略/设备表现变化；`getGlobalMaterialLevel()` 返回设备算力（两台均返回 0 = EXQUISITE），**不代表系统三档设置**。
- 强行用全局 level 0 会让双折叠也进入最高档，灰带变严重；已回退为 `ADAPTIVE/ADAPTIVE`。

## 4. docs1105 关键参考

> 本地文档库 `docs1105/`，不入 git，只读参考。

- `docs1105/ArkTS-doc/chunks/09-arkui-tabs-bottom-navigation.md`
  - 官方底部导航：`Tabs` + 自定义 `tabBar`。
  - 浮动胶囊常见方案：`Tabs(barHeight(0))` 隐藏系统 tabBar + 自绘胶囊覆盖层 + 控制器切换。
  - 代价：自绘栏不在沉浸材质支持区域。
- `docs1105/ArkTS-doc/chunks/13-design-tokens.md`
  - 官方颜色/圆角/尺寸/动效 token；自绘降级时可参考。
- `devdocs/ARKTS_GUIDE.md` / `docs/MyResearch/harmony-UI-API.md`
  - `systemMaterial` 只支持 Navigation 标题栏或横向 Tabs 底部栏；
  - `backgroundColor` 不透明或 `backgroundBlurStyle` 会盖住材质；
  - `materialColor` 必须带透明度；
  - 范围外会打印 `Material inactive: out of scope`。
- `docs1105/omp-builtin-commands.zh.md`：Omp 命令手册。

## 5. 当前两条技术路线与取舍

| 路线 | 实现 | 视觉 | 系统跟随 |
|---|---|---|---|
| A. 自绘胶囊 | `Tabs(barHeight 0)` + 自绘 `Row` 胶囊 | 更通透、接近“我的华为”静态观感 | ❌ 不支持 |
| B. 标准 Tabs 材质 | `Tabs(barPosition End)` + `barFloatingStyle` 或 `CommonModifier` | 偏灰、更“实” | ✅ 支持 |
| C. HDS HdsTabs | `HdsTabs` + `barFloatingStyle.systemMaterialEffect` | 当前产品路径；悬浮胶囊 + 材质 | ✅ 支持（ADAPTIVE） |

关键结论：**不能既用自绘胶囊，又指望 `systemMaterial` 跟随系统**。若要系统跟随，必须把材质放在标准 Tabs 底部栏/Navigation 标题栏；胶囊形态要靠 Tabs 的 bar style 或 HDS。

## 6. 当前未决问题

1. 产品最终走哪条：**已定（2026-11-07 用户裁决）——C（`HdsTabs`），材质档显式 `GENTLE`**。灰带根因是 `ADAPTIVE` 被解析为 `SMOOTH` 档；代价是通透感下降，保留为后续优化项（详见 `devdocs/DECISION_TABBAR_MATERIAL_20261107.md`）。
   - 备选未采纳：自绘胶囊（A，通透最好但不跟随系统）；标准 Tabs（B）。
6. `barBackgroundBlurStyle` / `barBackgroundColor` 的最终组合（CodeArts MSG192 仍需确认）。→ **2026-11-07 实测已澄清**：材质生效后 `barBackgroundBlurStyle(Regular↔NONE)` 像素零差异，不是灰带来源。
3. 背景层是否保留底部 radial glow/亮色内容，以改善材质折射。
4. `c12c1ee` 需要 AtomCode push 双远端。
5. `entry/src/main/ets/entryability/EntryAbility.ets` 当前指向原型，产品测试前必须恢复 `pages/Index`。→ **2026-11-07 已恢复**：`EntryAbility` 与 `main_pages.json` 均回到 `pages/Index`；两个原型页（`CapsuleMaterialPrototype` / `CapsuleBarCompare`）为未跟踪实验文件，不注册路由。

## 7. 新会话分线建议

推荐 **两个独立会话**，不要用子 agent 做长期车道：

- Native 会话：独立 worktree / 分支，只碰 `entry/src/main/cpp/**`、NAPI、native tests。
- ArkTS 会话：当前 worktree 继续（保留未提交原型），只碰 `entry/src/main/ets/**`、资源、`EntryAbility`、页面。
- 不要两个会话共用一个 worktree；构建/安装串行或使用不同模拟器目标（5559 / 5557 / 5555）。
- commit/push 仍由 AtomCode 统一执行；两个会话不直接 push。
- 子 agent 只用于一次性 review/scout/文档检索。

建议 worktree：

```bash
git worktree add ../kdeconnect-harmony-native -b dev/native-lane main
# ArkTS 留在当前 worktree，避免丢失未提交的 CapsuleMaterialPrototype
```

Native 会话开始前先读 `AGENTS.md`、`devdocs/CPP_GUIDE.md`、`devdocs/PROCESS.md`。

## 8. 关于“声明式后端引擎能否替代 C++/Rust”

- ArkTS 的“声明式前端/后端引擎”属于 **ArkUI/ArkCompiler 的 UI 运行时**：负责声明式 UI 的解析、布局、渲染、状态管理、动画、事件分发。
- 它不是通用应用后端/服务端引擎，不能替代 C++/Rust 做：
  - socket / UDP / TCP / TLS / 证书 / 加密
  - 二进制协议解析、文件传输、性能敏感路径
  - NAPI / native 扩展、系统底层能力
- ArkTS 可以调用 Native（C/C++ NAPI）；Rust 也可编译成 native `.so` 再通过 NAPI 暴露（本仓库 R1 已做），但仍属于 Native 层。
- 所以：**UI/状态/业务编排归 ArkTS；网络/协议/加密/性能敏感/系统能力归 Native（C++/Rust）**。声明式 UI 引擎不会取代 Native 后端。

## 9. 证据文件

- `/home/cagp/WorkSpace2/commonmodifier_proto.jpeg`
- `/home/cagp/WorkSpace2/tabs_bright_ultra.jpeg`
- `/home/cagp/WorkSpace2/ui_material_proto.jpeg`
- `/home/cagp/WorkSpace2/bg-experiment/contact_sheet_all.jpeg`
- `/home/cagp/WorkSpace2/gradientMask_before.jpeg`
- `/home/cagp/WorkSpace2/gradientMask_after.jpeg`
- `/home/cagp/WorkSpace2/blur_band_regular.jpeg`
- `/home/cagp/WorkSpace2/blur_band_none.jpeg`

## 10. 交接检查清单

- [x] 决定 A/B/C 路线 → C + `materialLevel: GENTLE`（`devdocs/DECISION_TABBAR_MATERIAL_20261107.md`）
- [x] 恢复 `EntryAbility.loadContent` 到 `pages/Index`（如果不再需要看原型）
- [ ] `c12c1ee` push 双远端（AtomCode）
- [x] CodeArts 确认 `barBackgroundBlurStyle` / `barBackgroundColor` 组合 → 实测：材质生效后 Regular↔NONE 像素零差异
- [ ] Native 会话只改 cpp/NAPI
- [ ] ArkTS 会话只改 ets/资源
- [ ] 不把 `docs1105/` 加入 git

—— 2026-11-07 会话交接

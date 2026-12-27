# Flutter 端 Android TV 遥控全量覆盖 + 打字/数字输入 修复开发方案

> 版本：v1.1（新增 §三·五 焦点视觉规范；规划稿，待开发）
> 日期：2026-12-24
> 适用：`hf805864818/vbox-ios` 仓库 Flutter 侧（Android / Android TV；Windows/macOS 键盘为附带收益）
> 输入依据：`lib/presentation` 全量静态扫描（146 文件 / 63,325 行）、`docs/真机验收清单_G09_G10.md` §3 G-10、`android/app/build.gradle.kts`、`android/.../SystemPlugin.kt`、`lib/presentation/ui_mode/*`、`lib/presentation/widgets/input/*`
> 现状一句话：**触摸一切正常，遥控几乎不可用**——全站只有 `detail_page.dart`（5 处 `FocusableTap`）与插画页（左右键）做了遥控适配；底栏、首页 Banner/横排/海报卡、短剧卡、频道卡、推送播放列表、我的页横排仍是 `GestureDetector`（不可聚焦）；`FocusRing` 写好了全仓 0 处使用；列表不响应方向键滚动；全局只有 1 处 `onKeyEvent`；`InputModality.remote` 仅靠 `UiModeManager` 判定，国产 ROM（KKTV/康佳系）易误判为 touch；42 个 `TextField` 没有统一的“OK 进入编辑 → 提交后焦点归位”的遥控输入方案。

---

## 一、问题复现与根因（已定位）

### 1.1 真机现象
- KKTV 电视（Android 9，软件版本 5.349114.01）安装 `vbox-v7a.apk`（v3.1660）后可启动，首页正常渲染；
- 遥控器方向键 / OK / 返回按了没反应，无法切底栏、无法进任何卡片。

### 1.2 源码根因链（按影响排序）

| # | 根因 | 证据 | 后果 |
|---|---|---|---|
| R1 | 底栏 Tab 只有 `GestureDetector` | `widgets/vbox/vbox_nav.dart:150` `_tab()` → `Semantics → GestureDetector(onTap) → Column`；全文件 `gd=1 ink=0 btn=0 focus=0` | 遥控永远到不了底栏 → 不能切页 |
| R2 | 首页主内容全是 `GestureDetector` | ①`pages/douban/douban_home_page.dart:422` Banner 页卡；②`pages/douban/douban_widgets.dart:289` `_SubjectRowCard`；③`widgets/vbox/vbox_poster_card.dart:51` 整卡 | 首页无可聚焦目标 → 方向键无目标、OK 无对象 |
| R3 | 壳层只包了一个**空 Focus** | `shell/home_shell_page.dart:118-125`：`TenFootScaler → FocusTraversalGroup(WidgetOrderTraversalPolicy) → Focus(autofocus:true, child: shell)`；`autofocus` 落在无 `onKey` 的空节点 | 初始焦点“存在但不可见、不可用”；顺序遍历不是 2D；没有 `traversalEdgeBehavior`（行末焦点会逃逸消失） |
| R4 | 列表/网格不响应 D-pad 上下 | Flutter `ListView/GridView/PageView` 默认不绑定 `ScrollIntent` 到方向键（仅触摸滚轮）；全仓 `ScrollController(` 仅 6 处、无任何 `ScrollAction` | 即使有焦点也被“卡”在当前屏；PageView Banner 不能左右翻页 |
| R5 | 焦点环空转 | `widgets/input/focus_ring.dart` 定义完整（主色描边 2.5px + 1.04 放大 + 阴影，仅 `remote` 显示），全仓引用 **0**；`FocusableTap` 只在 `detail_page.dart` 5 处 + 定义；`HoverAffordance` 0 处使用 | 即使焦点落到 InkWell 上也只有很淡的 Material focusColor，肉眼“看不到焦点” |
| R6 | `remote` 模态判定单点 | `ui_mode_resolver.dart:173` `resolveModality`: `isTv || (hasDpad && !hasTouch)`；`resolveWithBridge` 里 `hasDpad: isTv` 且只在 `app.dart:296` 开机跑一次；`isTv` 来自 `SystemPlugin.kt:46` `UiModeManager.currentModeType == UI_MODE_TYPE_TELEVISION` 或 `hasLeanbackFeature()` | KKTV 类 ROM 若 `currentModeType` 返 `NORMAL` 或未声明 leanback → `modality=touch` → `TenFootScaler`、`FocusTraversalGroup` 全部不启用，退化为纯触摸 UI |
| R7 | 没有按键处理层 | 全仓 `onKeyEvent/onKey` 仅 `detail_page.dart:2740`（插画页左右/back）；`InputShortcuts`（`input_shortcuts.dart`）只在 `mouseKeyboard` 生效且全仓 **0 处调用**；`MainActivity.kt` 无 `dispatchKeyEvent/onKeyDown`；`SystemPlugin` 无键值通道；无 `Shortcuts/Actions` 全局注册 | OK/Enter 只能激活 InkWell/IconButton；`DismissIntent`、媒体键（PlayPause/Next/Prev）、`KEYCODE_MENU` 全无映射；Back 只靠系统默认 pop（弹层直接 pop 整个页面） |
| R8 | 42 个 `TextField` 无遥控输入流程 | 只有 7 处 `autofocus:true`（4 处在弹窗：`player_page:540/864`、`profile_page:648`、`live_tv_page:717`、`auth_center:108`、`update_sheet:324`、`detail_page:2777`）；`textInputAction` 仅 5 处；无 `onEditingComplete/onSubmitted` 后焦点归位约定 | 电视上“谁都能聚焦，但没有人能打字”：OK 只是 `done` 或没反应；弹软键盘后方向键与焦点管理未知；长 URL 无法输入 |
| R9 | 弹层缺少统一的返回/Dismiss 约定 | `PopScope` 仅 `player_page.dart:2023` 一处（且 `canPop:true` → 先退页面而非先关控制栏）；95 处 `showDialog/showModalBottomSheet` 均无遥控关闭约定 | 弹层内按 Back 行为不可控；与 G-10 10-5 冲突 |
| R10 | TV 细节缺失 | `AndroidManifest.xml` `<application>` 无 `android:banner`；主 Activity 无 `android:screenOrientation` 约束（非必须）；无 `PlayPauseIntent` 等媒体键处理；`player_error_view.dart` 整层 `GestureDetector` | TV Leanback Launcher 展示、播放器远控媒体键全缺 |
| R11 | 测试盲区 | `test/presentation/shell/home_shell_page_test.dart:294` T.7 只断言 `FocusTraversalGroup` 存在、`TenFootScaler` 存在、`primaryFocus != null`——**没有一次 `sendKeyEvent`**；`input_test.dart` 只测孤立组件 `FocusRing/FocusInterceptor/InputShortcuts/TenFootScaler` | CI 全绿 ≠ 遥控可用；`docs/真机验收清单_G09_G10.md` G-10 的 17 项全部 `☐` |

### 1.3 为什么手机/平板不受影响
触摸直接命中 `GestureDetector.onTap`，不依赖焦点系统；所以同一套 UI 触摸路径完全正常，只有“无触摸、只有 D-pad/OK/Back”的电视暴露全部问题。

---

## 二、现状数据（全量扫描基线）

扫描对象：`lib/presentation/**/*.dart`=146 个文件、63,325 行（结果落盘 `flutter_input_audit.json`，可作为改造后“归零”对照）。

| 指标 | 当前值 | 目标值 |
|---|---:|---:|
| `GestureDetector(`（可交互用途） | **52**（33 文件） | 0（可交互全部换 Focusable/InkWell；纯手势区域允许保留并标注） |
| `InkWell(` | 106 | 保留 + 统一包 `FocusRing`/焦点样式 |
| Material 按钮（IconButton/TextButton/FilledButton/…） | 257 | 保留，补统一焦点态 |
| `ListTile` 家族 | 48 | 保留（自带聚焦），补焦点环样式 |
| `FocusableTap(` | 6（`detail_page.dart` 5 + 定义 1） | 所有自定义点击区复用 |
| `FocusRing(` | **0 使用** | 所有可聚焦交互项启用（remote 模态门控） |
| `Focus/FocusableActionDetector/FocusTraversalGroup` | 6 | 壳层+每页分组齐备 |
| `autofocus: true` | 7 | 保留弹窗输入；首页首项显式初始焦点 |
| `TextField` / `TextFormField` | **42 / 0**（33 文件） | 全部走统一 `RemoteTextField` 封装 |
| `TextEditingController` | 60 | — |
| `keyboardType:` 显式 | 14 | 数字/手机号/URL 补齐 |
| `textInputAction:` | 5 | 搜索类/URL 类/数字类补齐 |
| `onKeyEvent/onKey` | 1 | 壳层统一 + 页面级特例 |
| `PopScope` | 1 | 所有二级页/弹层统一 |
| `ScrollController(` | 6 | 每个主列表/网格都要有（供遥控滚动） |
| `Slider` | 5 | 全部支持左右键步进+焦点环 |
| `showDialog/showModalBottomSheet` | 95 | 统一 DismissIntent/Back 行为 |
| `ListView / GridView / PageView` | 73 / 31 / 18 | 主内容滚动容器注入遥控滚动 |
| `TabBar/DefaultTabController` | 5 文件 | 左右键切 Tab（可聚焦） |

不在范围（不纳入本次“交互覆盖”计数）：`docs/`、`test/`、`lib/domain|data|platform` 非 UI、`presentation` 里纯展示/动画类（splash、async image 等）。

---

## 三、设计原则与总体架构

### 3.1 原则
1. **不另做一套 TV UI**：同一页树、同一组件，仅在 `InputModality.remote` 下叠加“焦点态 + 键位行为”；触摸/鼠标键盘路径保持不变（对齐 `docs/第2轮开发计划_功能补全_v2.6.md` §3.4“只加反馈层，不改版式”）。
2. **交互元素一律可聚焦**：任何 `onTap` 的东西必须有对应的焦点节点（`FocusableActionDetector`/`InkWell`/`IconButton` 等），不用裸 `GestureDetector` 承载点击。
3. **焦点可见**：remote 下焦点态 = 主色描边 + 轻微放大 + 阴影（复用 `FocusRing` 视觉），不允许“有焦点但看不出来”。
4. **键位集中定义、页面按需声明**：全局一套 `TvKeyMap`（Intent/Action 绑定），页面只需要暴露“当前可选列表/当前滚动容器/当前弹层”。
5. **有进有出**：进入任何二级页/弹层后，Back 逐层关闭（弹层 → 页面 → 首页才退出 App）；关闭后焦点回到触发元素。
6. **可回归**：每个改动配 widget 测试（真实 `sendKeyEvent`），并把 G-10 17 项转成可执行清单。

### 3.2 新增/改造的公共基础设施（全部放在现有 `widgets/input/`，不新增目录层级）

| 组件/文件 | 作用 | 关键接口（建议） |
|---|---|---|
| `widgets/input/remote_scope.dart`（新，或并入 `home_shell_page.dart`） | 壳层遥控作用域：全局 `Shortcuts` + `Actions` + FocusTraversalGroup + 初始焦点 + 键值事件转 Intent | `RemoteScope(child:`；内部注册：`ArrowUp/Down/Left/Right → DirectionalFocusIntent`（默认已有，但需配合 `traversalEdgeBehavior: closedLoop`）、`Select/Enter/GameButtonA → ActivateIntent`、`Back/Escape/BrowserBack → DismissIntent`（若当前 `Navigator.canPop` 则 pop，否则 `SystemNavigator.pop` 仅在首页）、`MediaPlayPause → PlayPauseIntent`、`MediaPlay/Pause/Stop → 对应 Intent`、`MediaNext/Previous → NextFocus/PreviousFocusIntent` 或自定义 `MediaSeekIntent`、`Menu/Info → OpenToolsMenuIntent`；**另外** `onKeyEvent` 监听方向键在 `Scrollable` 且焦点无可移动目标时执行滚动（见 `RemoteScrollable`） |
| `widgets/input/hardware_input_detector.dart`（新） | 首键升级：开机若 `modality==touch`，一旦收到 `arrow*/select/enter/goBack` 等硬件键（或 Android `InputDevice.SOURCE_DPAD`），立即 `UiFormController.promoteToRemote()`，使 `TenFootScaler/FocusRing/RemoteScope` 全量生效并持久化 `app_last_input_modality=remote`（下次冷启动直接 remote） | 混入 `WidgetsBindingObserver` 或 `HardwareKeyboard.instance.addHandler`；由 `app.dart` 装配 |
| `widgets/input/focus_ring.dart`（改造） | 保持现有 API；`FocusRing` 需支持“子项自身聚焦时自动显示”（当前通过外部 `focusNode` 监听，需允许不传 `focusNode` 时监听子树 `Focus.of(context).hasFocus`，或用 `Focus(onFocusChange)` 包裹） | 另增 `FocusRing.wrap` 便捷或 `RemoteFocusOutline` 装饰给 Material 按钮/InkWell 统一使用 |
| `widgets/input/focus_affordance.dart`（增强） | `FocusableTap` 增加 `onLongPress`、`onFocusChange`、`focusNode`、`autofocus`、`scrollIntoViewOnFocus`（获得焦点时 `Scrollable.ensureVisible`）；并把 `FocusRing` 视觉合入（或可组合） | 替换全站可交互 `GestureDetector` |
| `widgets/input/remote_scrollable.dart`（新） | 包在 `ListView/GridView/PageView` 外：把 D-pad 上下（列表）/左右（PageView、横向列表）转成滚动；`ensureVisible` 当前焦点 | `RemoteScrollable(scrollController:, axis:, child:)`，内部 `Actions(ScrollIntent)`，支持“一屏/一行/单页”步长 |
| `widgets/input/remote_text_field.dart`（新） | 统一遥控输入框：可聚焦 + 焦点环（已聚焦编辑态用主色下边线）+ 显示 `TextInputAction` 标签（搜索/完成/下一项）+ `onSubmitted` 提交后 `requestFocus` 回提交前节点 + 支持粘贴入口 | 包装 `TextField`；提供 `RemoteTextField.search/url/number/password(...)` 工厂；`keyboardType`、`inputFormatters`、`maxLength`、`focusNode` 透传 |
| `widgets/input/tv_keys.dart`（新） | 键位常量与 Intent 定义（`OpenToolsMenuIntent`、`MediaSeekIntent` 等） | 被 `RemoteScope` 与播放器共用 |
| `widgets/adaptive/adaptive_dialog.dart` / 各 `showDialog/showModalBottomSheet` 调用点 | 统一弹层遥控行为：打开时 `autofocus` 首项；Back=`DismissIntent` 关闭当前弹层；关闭后焦点回触发点（`FocusScope.of(context).requestFocus(prev)`） | 提供 `showRemoteSheet/showRemoteDialog` 包装或统一 `PopScope` |
| `platform/system/system_bridge.dart` + `SystemPlugin.kt` | 增加 `isTelevisionConfig`（读 `Resources.configuration.uiMode & UI_MODE_TYPE_MASK == UI_MODE_TYPE_TELEVISION`）与 `isDpadCapable`（`PackageManager.FEATURE_TELEVISION`/`FEATURE_LEANBACK`/`Configuration.UI_MODE_TYPE_TELEVISION` 任一） | `UiFormController.resolveWithBridge` 的 `_defaultTvJudge` 增补：`getUiModeType() || isTelevisionConfig() || hasLeanbackFeature()` |
| `android/app/src/main/AndroidManifest.xml` | `<application android:banner="@drawable/tv_banner">`；新增 `res/drawable-xhdpi/tv_banner.png`（320×180）或矢量 `tv_banner.xml` | 不动其他 |

### 3.3 焦点初始位置规则（解决“冷启动无焦点”）
- 首页：首个可交互项 = 顶栏搜索入口（或首屏第一张 Banner）显式 `autofocus:true`；同时 `HomeShellPage` 的 `Focus(autofocus:true)` 保留但改为 `onKeyEvent` 处理“无焦点时按任意方向键 → 落到默认焦点”。
- 二级页打开：`Navigator.push` 后新页第一可交互项 `autofocus`（AppBar 返回按钮不算焦点目标，退到页面最后）。
- 弹层/面板：首个输入项或首个选项 `autofocus`。

### 3.4 遍历与回绕
- 壳层 `FocusTraversalGroup(policy: ReadingOrderTraversalPolicy())`（按阅读顺序：顶栏 → Banner → 快捷分类 → 各分区行 → 底栏浮层）；**底栏用单独的 `FocusTraversalGroup(order: NumericFocusOrder(…)` 或 `FocusTraversalOrder` 固定到“内容之后、浮层之前”**，或用 `traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop` 保证不丢焦点。
- 横向滚动行/网格：每个条目一个焦点节点；行末按右 → 下一行首/或环绕（由 `ReadingOrderTraversalPolicy` 默认行为决定，需真机验证）；用 `DirectionalFocusTraversalPolicyMixin` 的空格导航可能更贴 TV 遥控（可在 `RemoteScope` 提供 `OrderedTraversalPolicy` 选项，真机对比后定）。
- 焦点不丢：页面切换/弹层关闭/列表刷新后，重新 `requestFocus` 到“触发元素或首个可交互项”；被 `setState` 重建时用稳定 `FocusNode` 持有。

---

## 三·五、焦点视觉规范（遥控聚焦必须有肉眼可见的反馈）

> 结论：**能体现，且属于 P0 必做项**。当前 `FocusRing` 已实现（主色 2.5px 描边 + 1.04 倍放大 + 主色阴影，仅 `remote` 显示）但全仓 0 处使用；`FocusableTap` 已有焦点描边但写死 `Colors.white`，在浅色皮肤（白底）上不可见；`InkWell/IconButton` 只有很淡的 Material `focusColor`，10 尺距离几乎不可见。

### 视觉规格（统一常量，放 `widgets/input/tv_focus_style.dart`）

| 元素 | 焦点态视觉 | 说明 |
|---|---|---|
| 通用卡片 / 底栏 Tab / 列表行 | 主色 3px 描边（圆角跟随组件）+ 1.05× `AnimatedScale`（120ms easeOut）+ 主色 0.35 阴影 | 复用 `FocusRing`，`strokeWidth: 3, scaleOnFocus: 1.05` |
| 海报卡 / Banner（大元素） | 描边 3px + 1.03× + 更强阴影（`VboxShadows.accentStrong` 0.40 / blur 16） | 大卡片放大过度会抖，略降 |
| 小图标按钮（顶栏 18px、播放器控制栏） | 主色圆角底块（`primary.withValues(alpha:0.18)`）+ 主色 2.5px 描边 + 1.08× 放大 | 18px 图标太小，单靠描边不够 |
| 输入框（`RemoteTextField`） | 焦点/编辑态：主色 2.5px 描边（或 2px 下划线）+ 右侧动作提示（“OK 输入 / 搜索 / 完成”） | 提示“按 OK 可打字” |
| Slider | 焦点时轨道/滑块主色加粗 + 外圈描边 + 当前值气泡（`1.0x / 00:45 / 50%`） | 左右键步进时数值实时更新 |
| 弹层选项 | 同列表行；首项默认焦点 | 进入弹层即有可见焦点 |
| 禁用项 | 不参与焦点遍历（`FocusableTap(enabled:false)` 自动跳过） | 焦点不落死元素 |

```dart
// widgets/input/tv_focus_style.dart（新增）
class TvFocusStyle {
  static const double stroke = 3.0;        // 卡片 / Tab
  static const double strokeSmall = 2.5;   // 小图标按钮 / 输入框
  static const double scale = 1.05;        // 卡片 / Tab
  static const double scaleSmall = 1.08;   // 小图标
  static const double scaleLarge = 1.03;   // 海报卡 / Banner
  static const Duration duration = Duration(milliseconds: 120);
  static Color ring(ColorScheme s) => s.primary;
  static Color ringSoft(ColorScheme s) => s.primary.withValues(alpha: 0.18);
}
```

### 颜色规则（必须遵守）
- 描边/阴影/底块一律用 **`Theme.of(context).colorScheme.primary`**（四皮肤自动适配：默认 light/dark → 玫红 `#E11D48`；frosted → 紫 `#7C3AED`；liquid → 天蓝 `#38BDF8`），**不得写死 `Colors.white`**。
- 改造点：`focus_affordance.dart:88` 的 `Colors.white` → 主题主色（或新增可选 `focusColor` 默认取 `scheme.primary`）；`FocusRing` 已用 `scheme.primary` + `VboxShadows.accent`，`strokeWidth` 默认值由 2.5 提到 3.0、`scaleOnFocus` 保持 1.04（按元素类型传参）。
- 圆角使用 `VboxRadii` 档位（不引入新数值，过 `check_ui_tokens.py`）。

### 有效前提（缺一不可）
1. `InputModality.remote` 必须判定正确（`FocusRing` 门控 `modality == remote`）；KKTV 类 ROM 需 P0-5 的 `isTelevisionConfig` + 首键升级兜底，否则视觉层做了也不会亮。
2. `HomeShellPage` 的 `autofocus` 不能挂在空 `Focus` 节点上，必须落到首屏首个可交互元素，否则“有焦点但无视觉”。
3. 可交互元素必须真的可聚焦（`GestureDetector` 换成 `FocusableTap`/`InkWell`），否则 `FocusRing` 永不显示。
4. 焦点移出视口需 `RemoteScrollable` 带动滚动（`Scrollable.ensureVisible`），否则焦点“看得见但停在屏外”。

### 真机预期（KKTV、浅色皮肤白底）
- 首页：初始焦点落搜索胶囊 → 玫红 3px 描边 + 微放大；↓ 到 Banner → 整块描边 + 阴影；↓ 到快捷分类胶囊点亮；↓ 到“影院热映”横排首张海报 → 整卡描边 + 1.03×；→ 同排移动，行末跳下一行首；↑/↓ 进出底部胶囊 TabBar，当前 Tab 描边加高亮，OK 切页。
- 播放页：任意方向键/OK → 控制栏浮现并聚焦“播放/暂停”按钮（底块+描边+1.08×）；左右键在进度条 ±5s 并显示数值；Back 先收控制栏（焦点环消失）再按一次退出。
- 输入：OK 进入“搜索影片、剧集”输入框 → 变主色描边 + 右侧“搜索”提示 → 电视软键盘弹出；提交后焦点回到结果首张卡片并带描边。

### 验收（视觉专项）
- widget 测试：remote 模态下焦点落到 `FocusableTap`/`FocusRing` 后，`DecoratedBox` 的 border 颜色 == `scheme.primary`、宽度 == 3.0、`AnimatedScale.scale == 1.05`；touch 模态下 border 透明、scale == 1.0。
- 真机：G-10 10-1（冷启动有可见焦点）、10-2（移动有描边/阴影/缩放，150ms 过渡）改为可截图对比；浅色/暗色/磨砂/液态四皮肤各测一屏。

## 四、分阶段修复方案（P0 → P4）

### P0：让电视“可用”（最小闭环，约 1.5–2 人日）

| 编号 | 文件 | 改造内容 | 验收 |
|---|---|---|---|
| P0-1 | `widgets/vbox/vbox_nav.dart:150` | `_tab()`：`Semantics → GestureDetector` 改 `FocusableTap`（或 `InkWell` + `FocusRing`）；焦点态用主色填充/描边；`ActivateIntent`（OK）触发 `VboxHaptics.selection()`+`onSelected`；整栏包 `FocusTraversalGroup`；`Semantics` 保留 | 遥控上下或左右能从内容区进入底栏，OK 切换 Tab，高亮移动可见 |
| P0-2 | `shell/home_shell_page.dart:118-125` | 用新 `RemoteScope` 替换内联 `FocusTraversalGroup`：`ReadingOrderTraversalPolicy` + `closedLoop`；`Focus(autofocus:true)` 改挂到 `VboxHomePage` 的首项；`Shortcuts/Actions` 注册方向/OK/Back/媒体键；`TenFootScaler` 保留；`onKeyEvent` 兜底“无焦点时任意方向键→默认焦点” | 冷启动焦点可见；上下左右可移动；OK 激活；首页按 Back 才退出 |
| P0-3 | `pages/douban/douban_home_page.dart:422`、`pages/douban/douban_widgets.dart:289`、`widgets/vbox/vbox_poster_card.dart:51` | 三处 `GestureDetector` → `FocusableTap`（或 `InkWell`+`FocusRing`）；Banner `PageView` 包 `RemoteScrollable(axis: horizontal)` 支持左右键翻页；卡片获得焦点时 `ensureVisible` | 首页 Banner 可左右切页并 OK 进入；横排可左右走并在行尾进入下一行；海报卡 OK 进入搜索 |
| P0-4 | 主滚动容器：`douban_home_page.dart:226` `ListView`、`source_discovery_view.dart:540/724/806/890/926`、`short_drama_page.dart:578` `GridView`、`search_page.dart:892/1064/1186/1218`、`profile_page.dart:87`、`settings_page.dart` 的 `ListView`、`welfare_home_page.dart:765`、`welfare_spider_main_page.dart`、`music_home_page.dart` 各 List、`live_tv_page.dart`、`cloud/files.dart`、`push_play_page.dart` 等（见 §5 清单） | 包 `RemoteScrollable`（或给 `Scrollable` 绑 `ScrollAction`）；焦点试图移出视口时 `Scrollable.ensureVisible` 伴随；`PageView` 同理用 `PageScrollIntent` | 焦点下移能带动列表/网格滚动；Banner 左右键切页 |
| P0-5 | `ui_mode_resolver.dart:173/213/251`、`SystemBridge`、`SystemPlugin.kt`、`app.dart:292-299`、新 `hardware_input_detector.dart` | `_defaultTvJudge` 增补 `isTelevisionConfig()`；`resolveWithBridge` 每次 `resumed` 重新判定（`AppLifecycleState.resumed` 里再跑一次）；`hardware_input_detector` 首键升级 remote 并持久化；`UiFormController` 增 `promoteToRemote()` | KKTV 真机：即使系统 `currentModeType=NORMAL`，按一次方向键/OK 后进入 remote 模式，字号放大与焦点层生效 |
| P0-6 | `AndroidManifest.xml` `<application>`、`res/drawable*/tv_banner.*` | 加 `android:banner`；补 TV banner 资源（纯色/logo 均可） | TV Launcher 能展示应用；不影响手机安装 |
| P0-7 | 测试：`test/presentation/shell/home_shell_page_test.dart:294` T.7 重写 | 由“结构存在”改为真按键：`sendKeyEvent(arrowDown)` 后 `primaryFocus` 变化；`sendKeyEvent(select)` 触发当前项；`sendKeyEvent(goBack)` pop；底栏 5 个 Tab 各自可达 | 测试失败即 P0 未完成 |

### P1：搜索 / 短剧 / 详情（核心内容浏览链路）

| 编号 | 页面/文件 | 当前问题点 | 改造 |
|---|---|---|---|
| P1-1 | `pages/search/search_page.dart` | `790 TextField` 无 autofocus/遥控入口；`817/928` GestureDetector（调试入口/豆瓣 Tab）；`892 ListView+1064 历史 ListView` 无滚动键；`1316 _ResultCard`、`1390/1532` 结果行（核对是否 GestureDetector）；`846/1051` 是 InkWell/TextButton（可聚焦） | 搜索框换 `RemoteTextField.search(autofocus: true)`；Tab（豆瓣/视频源）改 `FocusableTap`+`FocusRing`；结果行/历史项用 InkWell/ListTile 并加焦点环；结果 ListView 包 `RemoteScrollable`；提交后焦点落到结果首项；清除历史用 TextButton（保留） |
| P1-2 | `pages/short_drama/short_drama_page.dart` | `410 TextField`；`446/502` InkWell 源按钮可聚焦但无环；`578 GridView` 不滚；**`652 ShortDramaCard` GestureDetector**；`749 _DramaListRow`（`553` 用 onTap→核对） | 搜索框 `RemoteTextField.search`；`ShortDramaCard` 改 `FocusableTap`+`FocusRing`（详情页复用自动获得）；GridView 包 `RemoteScrollable`；源按钮补 `FocusRing`；`_DramaListRow` 改 InkWell/ListTile |
| P1-3 | `pages/short_drama/short_drama_detail_page.dart` | 选集胶囊（`_buildEpisodes` 70×36，InkWell? 核对）、`_buildActions` 两按钮、猜你喜欢 6 卡复用 `ShortDramaCard`、`换一批` InkWell、`814 猜你喜欢` 标题行 | 选集胶囊/操作按钮/换一批补焦点环；猜你喜欢卡随 `ShortDramaCard` 自动可聚焦；网格 `RemoteScrollable`；进入详情初始焦点→“立即播放” |
| P1-4 | `widgets/detail_page.dart`（通用详情） | 已有 5 处 `FocusableTap`+插画页 `autofocus/onKeyEvent`；`1377/2321/2508` InkWell；`2659 _StillCard` GestureDetector | 补 `FocusRing` 视觉（FocusableTap 内置或组合）；`_StillCard` 改 `FocusableTap`；线路/剧集/演职 Tab 顺序校准；`detail_page:2740 _onKey` 的左右/back 逻辑保留并迁到 `RemoteScope` 的通用键位（页面可覆盖） |
| P1-5 | `pages/category/category_page.dart:1 处 Gesture`、`pages/douban/douban_category_page.dart`、`douban_ranking_page.dart`、`widgets/source_discovery_view.dart`（`540/724/732/740/758/770/782/793/926/974/1011/1119/1210`） | 源发现页分类横滚/筛选胶囊/网格多用 InkWell（可聚焦无环）；`1119` 网格卡 GestureDetector | 网格卡改 `FocusableTap`；横向分类条/筛选胶囊用 `RemoteScrollable(horizontal)` 支持左右键；补焦点环 |

### P2：我的 / 设置 / 直播 / 音乐 / 云盘登录 / 推送播放

| 编号 | 页面/文件 | 当前问题点 | 改造 |
|---|---|---|---|
| P2-1 | `pages/profile/profile_page.dart` | `147/152/291/730` GestureDetector（头像/入口/观看记录横排）；`648` 改名 TextField 已有 autofocus ✅；`_WatchHistorySection` 横排 | 4 处 Gesture → `FocusableTap`；横排包 `RemoteScrollable(horizontal)`；改名弹窗 Back 关闭后焦点回头像 |
| P2-2 | `pages/settings/settings_page.dart` + `pages/settings/*`（4 文件）+ `widgets/settings/remote_default_source_section.dart`、`widgets/vbox/vbox_settings.dart`、`tmdb_settings_section.dart`、`subscribe_config_page.dart` | `VboxSettingsRow.navigation` 是 `InkWell`（可聚焦无环）；`toggle` 的 `Switch.adaptive` 可聚焦但 TV 不便（建议整行可点+OK 切换）；`360 TextField`（TG 代理）及 `InputRow` 无遥控输入流程；`_pickDisplayMode` 等弹层无 Back 约定 | `VboxSettingsRow` 包装 `FocusRing`（或焦点态主题）；toggle 整行做焦点目标、OK 切换；所有设置类 `TextField` 换 `RemoteTextField`（URL 类附“扫码/粘贴”快捷入口）；弹层统一 `DismissIntent` 关闭 |
| P2-3 | `pages/live/live_tv_page.dart` + `live_player_sheet.dart` | `297` 频道网格 GestureDetector；`287 GridView`、`245 ListView` 不滚；`334 _CategoryCapsule` InkWell；`717/723` 添加源 TextField（717 有 autofocus ✅，723 无）；`_SourceSheet` 627 列表；`live_player_sheet` 6 按钮+1 Gesture | 频道卡改 `FocusableTap`+环；网格/列表 `RemoteScrollable`；分类胶囊横滚；`723` 换 `RemoteTextField.url`；`live_player_sheet` Gesture→InkWell/FocusableTap；源弹层 `autofocus` 首项、Back 关弹层 |
| P2-4 | `pages/music/music_home_page.dart`、`music_player_page.dart`、`music_widgets.dart`、`widgets/music/mini_player.dart`、`music_queue_sheet.dart` | 列表多 InkWell（可聚焦无环）；`662 TextField` 搜索无 autofocus；`music_player_page:309 Slider`；`mini_player:1 处 Gesture`；队列弹窗 | 搜索框 `RemoteTextField.search`；所有列表包 `RemoteScrollable`；`Slider` 确认焦点可达 + `FocusRing` + 左右步进（Flutter Slider 自带）；`mini_player` 改 FocusableTap；Tab 播放列表/队列弹层 autofocus 首项 |
| P2-5 | `pages/cloud/*`（15 文件）：`login_sheet.dart`、`pg_auto.dart`、`emby_account_card.dart`、`cloud_drive_widgets.dart`、`auth_center.dart`、`files.dart`、`sort.dart`、`cloud_drive_auth_controller.dart`、各 `*login_sheet/gateway` | `login_sheet` 4 个 Tab（短信/账号/扫码/网页）→ `TabBar`？无线索；`1196-1225` 手机号(phone)+验证码(number)；`1469-1494` 账号密码；`1926` 网页登录；`2252 LoginTextField` 无 autofocus/无 focusNode；`pg_auto:258/528/532/534` 代理端口 number+digitsOnly；`cloud_drive_widgets:695/709` 备注/token；`auth_center:108` 粘贴链接 autofocus ✅；`files.dart:324/459` InkWell；`sort.dart` 3 按钮 | 弹层内 `LoginTextField` 换 `RemoteTextField`（带 autofocus 与焦点环）；手机号/验证码/端口显式 number/phone+digitsOnly；登录 Tab 切焦点不丢；二维码登录（`QrLoginSheet`）不需要输入；`files.dart` 列表包 `RemoteScrollable`； `PopupMenu`（cloud_drive_widgets/emby/pg_auto）验证遥控上下选择；建议给长 token/URL 加“手机扫码输入”兜底 |
| P2-6 | `pages/push/push_play_page.dart`、`push_play_detail_page.dart` | `370/455` GestureDetector（列表项/操作）；`332 ListView`；`675/711 TextField`（标题/链接）；`push_play_detail_page` 按钮 | Gesture→`FocusableTap`；列表 `RemoteScrollable`；`675/711` 换 `RemoteTextField`；添加弹层 `autofocus` 标题；Back 关弹层焦点回“添加” |
| P2-7 | `widgets/download/download_overlay_widgets.dart`(1 Gesture/12 按钮)、`widgets/update/update_sheet.dart`(3 Gesture, autofocus ✅)、`widgets/log_viewer_page.dart:210 TextField`、`widgets/backup_page.dart`(2 TextField 口令 + 4 ListTile)、`widgets/library_views.dart`、`widgets/vbox/vbox_login_sheet.dart:317`、`widgets/vbox/vbox_settings.dart:282`、`widgets/player/panels/danmaku_search_panel.dart:116`、`widgets/player/cast/cast_device_sheet.dart`、`widgets/adaptive/adaptive_dialog.dart` | 浮层按钮无环；`log_viewer` 搜索 TextField；备份口令 obscured TextField；收藏/历史 ListView；登录 sheet 输入框；弹幕搜索输入框 | 浮层按钮补焦点环/顺序；所有 TextField 化 `RemoteTextField`；弹层 `PopScope`/`DismissIntent` 关弹层；弹层首个按钮 `autofocus` |

### P3：播放器（遥控最重场景，单独一节）

**文件**：`pages/player/player_page.dart`（2308 行）、`widgets/player/player_controls_view.dart`、`player_top_bar.dart`、`player_bottom_bar.dart`、`player_progress_bar.dart`、`player_error_view.dart`、`player_loading_overlay.dart`、`gesture_hud.dart`、`panels/*`（9 个：engine_picker、episode_picker、quality_picker、speed_picker、skip_settings、subtitle_settings、long_press_speed、tools_quick_menu、danmaku_search）、`danmaku/danmaku_settings_panel.dart`、`cast/cast_device_sheet.dart`。

| 编号 | 问题 | 改造 |
|---|---|---|
| P3-1 | 整屏 `GestureDetector`（`player_page.dart:2030`）只识别触摸，遥控无法“呼出/隐藏控制栏” | 外层再包一层 `Focus(autofocus:true, onKeyEvent: …)`：任意方向键/OK 在控制栏隐藏时先 `_toggleControls()`（显示）；再按 OK 激活当前焦点；`onKeyEvent` 处理 `DPAD_LEFT/RIGHT` → seek ±5s 并显示 HUD、`DPAD_UP/DOWN` → 音量、`MEDIA_PLAY_PAUSE`→toggle、`MEDIA_NEXT/PREVIOUS`→上/下一集、`MENU`→工具面板 |
| P3-2 | 顶栏/底栏按钮虽多为 IconButton/InkWell，但无焦点环；图标 18–24px 在 10 尺距离看不清 | `PlayerTopBar/PlayerBottomBar` 内所有按钮：remote 下放大焦点（`FocusRing` 或 `AnimatedScale`+主色）+ 首个按钮初始焦点；`_LockButton` InkWell 已有，补环 |
| P3-3 | `player_progress_bar.dart:84 Slider`、`player_controls_view.dart:669 Slider`、`danmaku_settings_panel:167 Slider`、`subtitle_settings_panel:194 Slider`、`music_player_page:309 Slider` | 验证 Slider 焦点可达（Flutter Slider 可聚焦）；补 `FocusRing`；左右键步进（跟踪 `onChangeEnd`，±5s 或 ±1）；显示当前数值（HUD 已有） |
| P3-4 | 9 个面板：每个面板是 `Positioned` 浮层，选项多为 InkWell/按钮，无 autofocus/无返回约定 | 面板打开时 `autofocus` 首项；面板内上下移动、OK 选择、Back/左键关闭面板（回控制栏焦点）；`_PanelHost` 包的 `GestureDetector`（`player_controls_view.dart:329`）改 `FocusableActionDetector` 以吃 Dismiss |
| P3-5 | `PopScope` `canPop:true`；G-10 10-5 要求“先关控制栏，再按才退播放页” | `canPop: !_controlsVisible`；`onPopInvokedWithResult`：若控制栏/面板可见 → 先隐藏面板/控制栏并 `canPop=false`；否则 pop。`Back` 由 `RemoteScope` 的 DismissIntent 或系统 Back 触发同一逻辑 |
| P3-6 | 弹幕输入（`player_page:540` TextField autofocus ✅）、字幕地址（`864` TextField autofocus ✅ / url）、弹幕搜索面板（`danmaku_search_panel:116`） | 弹幕/字幕输入框改 `RemoteTextField`（保留 autofocus）；弹幕搜索面板输入框加 autofocus；提交后焦点回触发按钮；软键盘出现时 `PopScope` 允许先收键盘 |
| P3-7 | `player_error_view.dart` 整层 GestureDetector（重试） | 改 `FocusableTap`（重试按钮）+ `autofocus` 重试 |
| P3-8 | `cast_device_sheet` 投屏设备列表 | `ListTile` + `autofocus` 首项；Back 关弹层 |

### P4：TV 细节与体验收口

| 编号 | 内容 |
|---|---|
| P4-1 | `AndroidManifest.xml`：`android:banner`（320×180）资源；可选 `android:screenOrientation="landscape"`（TV 横屏）——需确认手机端是否允许（不建议全局锁，可放 `res/xml` 或只读 `UiMode` 自适应，当前 Flutter 已横屏渲染）；不新增权限 |
| P4-2 | 媒体键：`RemoteScope` 映射 `PlayPauseIntent/PlayIntent/PauseIntent/StopIntent/NextFocusIntent/PreviousFocusIntent` 到 `PlayerControlsController`（仅播放器页接收；其他页忽略） |
| P4-3 | 长 URL / token 的电视输入兜底：`RemoteTextField.url` 提供“扫码填到手机/从剪贴板粘贴/最近输入历史”入口（复用现有 `qr_flutter` 与 `InAppWebView` 能力）；摄像头扫码 TV 多无摄像头，走“手机扫码在手机浏览器输入后回传”或“同局域网粘贴”；最低限度提供“粘贴”按钮（剪贴板） |
| P4-4 | 焦点记忆与恢复：`RemoteFocusMemory` 记录每路由最后焦点 `FocusNode`，pop 回来时恢复；列表刷新（setState）后若焦点节点消失，回退到该分组首项 |
| P4-5 | 性能：方向键连发（key repeat）去抖；`ensureVisible` 用 `duration: const Duration(milliseconds:120)`；避免每次焦点变化 setState 整页 |
| P4-6 | 文档：更新 `docs/真机验收清单_G09_G10.md` G-10 勾选 + 本方案链接；`docs/第2轮开发计划` 输入适配章节补“已落地” |

---

## 五、全量页面 / 组件覆盖清单（按模块）

图例：**A**=GestureDetector 需可聚焦化；**B**=已有 InkWell/按钮，需补焦点环/顺序/初始焦点；**C**=列表/网格/横幅需遥控滚动；**D**=OK 激活（Enter/Select 映射）；**E**=Back 返回约定（PopScope/DismissIntent）；**T**=TextField 打字；**N**=数字键盘。

### 5.1 壳层 / 全局
| 文件 | 现有交互 | 缺 | 级别 |
|---|---|---|---|
| `shell/home_shell_page.dart` | 4 个浮层：`DownloadCapsuleNotification`、`RemoteSourceStatusBar`、`MiniPlayerBar`、`FloatingVideoDownloadButton`（全 `Positioned.fill`，多为 Gesture/无焦点） | A B D E | P0 |
| `shell/startup_gate.dart` | 启动遮罩 `IgnorePointer`（不吞键）；无问题 | 无 | — |
| `widgets/adaptive/adaptive_scaffold.dart` | `VboxBottomNav` 嵌入 | B（底栏在 P0-1） | P0 |
| `widgets/vbox/vbox_nav.dart` | `_tab()` GestureDetector；`VboxNavRail`（未用） | A B D | P0 |
| `widgets/input/*` | FocusRing(0 用)、FocusableTap(6 处)、InputShortcuts(0 用)、TenFootScaler(壳层用) | 建设公共层 | P0 |
| `widgets/brand/vbox_splash_view.dart` | 纯动画 | 无 | — |
| `widgets/download/download_overlay_widgets.dart` | 1 Gesture + 12 按钮（下载队列浮层） | B D E | P2 |
| `widgets/remote_source/remote_source_status_bar.dart` | 状态展示（无触摸） | 无 | — |
| `widgets/update/update_sheet.dart` | 3 Gesture + autofocus ✅ + 按钮 | A B D E | P2 |
| `widgets/log_viewer_page.dart` | 1 TextField（搜索）+ 4 IconButton + chips | T B | P2 |
| `widgets/backup_page.dart` | 2 TextField（口令）+ 4 ListTile + 2 按钮 | T N? B | P2 |
| `widgets/library_views.dart`（收藏/历史） | 1 InkWell + 9 按钮/ListTile；2 处弹层 | B C E D | P2 |
| `widgets/cascading_image.dart` / `platform_async_image.dart` | 纯显示 | — | — |
| `widgets/adaptive/adaptive_dialog.dart` | 弹窗包装（空） | E | P2 |
| `widgets/vbox/vbox_login_sheet.dart` | 1 TextField（密码）+ 2 按钮 | T B E | P2 |
| `widgets/vbox/vbox_settings.dart` | 1 TextField + 1 InkWell + 3 按钮 | T B | P2 |
| `widgets/vbox/vbox_welfare.dart` | 2 InkWell | B | P2 |
| `widgets/vbox/vbox_skin_picker.dart` | 1 InkWell（2×2 皮肤选择） | B D | P2 |
| `widgets/vbox/vbox_story_page.dart`（5 按钮） | 按钮 | B | P2 |
| `widgets/vbox/vbox_episode_chip.dart`、`vbox_chip.dart`、`vbox_card.dart`、`vbox_quick_grid.dart`、`vbox_section_header.dart`、`vbox_toast.dart`、`vbox_source_badge.dart`、`vbox_button.dart` | 按钮/InkWell | B（统一焦点态） | P2 |

### 5.2 首页 / 豆瓣 / 搜索 / 短剧 / 详情
| 文件 | 行号锚点 | 缺 | 级别 |
|---|---|---|---|
| `pages/home/home_page.dart` | 顶栏 4×`IconButton` + 搜索 `InkWell`；`IndexedStack` 内嵌 `DoubanHomeView` 与 `SourceDiscoveryView` | B（顶栏）+ P0 的壳层 | P0 |
| `pages/home/source_sheet.dart`、`source_picker_page.dart`（`141 TextField`）、`home_banner_carousel.dart` | 源选择列表；搜索源输入 | B C T | P1 |
| `pages/douban/douban_home_page.dart` | `226 ListView`、`405 PageView`、`422 GestureDetector`；`240` 快捷分类 `InkWell` | A B C D | P0 |
| `pages/douban/douban_widgets.dart` | `289 GestureDetector` 横排卡；`DoubanSubjectCard→VboxPosterCard`；`DoubanErrorRetry` 按钮 | A D | P0 |
| `pages/douban/douban_quick_categories.dart` | `134 InkWell`（6 个胶囊） | B（焦点环） | P1 |
| `pages/douban/douban_category_page.dart`、`douban_ranking_page.dart` | 列表 1 InkWell；排行列表 | B C | P1 |
| `widgets/source_discovery_view.dart` | 625/642/724/732/740/758/770/782/793/926/974/1011/1119/1210 | A B C D | P0–P1 |
| `pages/search/search_page.dart` | 790 TextField；817/928 Gesture；892/1064/1186/1218 ListView；1316 `_ResultCard`；1390/1532 | A B C D T | P1 |
| `pages/short_drama/short_drama_page.dart` | 410 TF；446/502 InkWell；578 GridView；652 ShortDramaCard Gesture；749 行 | A C D T | P1 |
| `pages/short_drama/short_drama_detail_page.dart` | 选集胶囊/操作按钮/猜你喜欢（复用 ShortDramaCard）/换一批 | A B C D | P1 |
| `widgets/detail_page.dart` | 1118/1496/1657/1777/2107 FocusableTap ✅；1377/2321/2508 InkWell；2659 `_StillCard` Gesture；2740 `_onKey`；2777 插画 autofocus | B（环）+ A（_StillCard） | P1 |
| `pages/category/category_page.dart` | 1 Gesture + 2 InkWell + 1 按钮 | A B C | P1 |
| `pages/mdtv/mdtv_home_page.dart` | TabBar（157/182）+ grid | B C D | P1 |
| `pages/mdtv/mdtv_video_detail_page.dart` | 1 GestureDetector | A D | P1 |
| `pages/mdtv/mdtv_video_list_page.dart`、`widgets.dart`、`settings_page.dart`（262 TF） | List/Grid + 设置 TF | C T B | P2 |
| `pages/one_platform/one_platform_home_page.dart`（TabBar 120/154）、`video_detail_page.dart`(1 Gesture)、`album_detail_page.dart`、`widgets.dart`、`settings_page.dart`(140/151 TF)、`controller.dart` | 列表/Tab/设置输入 | A B C T | P1–P2 |

### 5.3 我的 / 设置 / 直播 / 音乐
| 文件 | 行号锚点 | 缺 | 级别 |
|---|---|---|---|
| `pages/profile/profile_page.dart` | 87 List；147/152/291 Gesture；648 TF autofocus；730 横排 Gesture | A B C T | P1–P2 |
| `pages/profile/feedback_sheet.dart` | 182/216 TextField + 1 InkWell | T B E | P2 |
| `pages/profile/welfare_sheet.dart` | 193 TF（number, obscure） | T N B E | P2 |
| `pages/settings/settings_page.dart` | 360 TF(url)；`VboxSettingsRow` 多处；`_pickDisplayMode` 弹层 | T B D E | P2 |
| `pages/settings/fallback_slice_source_page.dart` | 253 TF（条件 url/text）+ 3 按钮/1 InkWell | T B | P2 |
| `pages/settings/parser_manage_page.dart` | 309 TF + 3 按钮 + 1 InkWell | T B | P2 |
| `pages/settings/tg_channel_list_page.dart` | 450 TF + 5 按钮 + 1 InkWell | T B E | P2 |
| `pages/settings/zhanyuan_site_manage_page.dart` | 119 TF（搜索）+ 2 按钮 | T B | P2 |
| `pages/tmdb/tmdb_settings_section.dart` | 136 TF（条件） | T B | P2 |
| `pages/subscribe/subscribe_config_page.dart` | 122 TF(url) + 3 按钮 + 2 InkWell + 2 sheet | T B E | P2 |
| `widgets/settings/remote_default_source_section.dart` | 185 TF(url)+4 按钮 | T B | P2 |
| `pages/live/live_tv_page.dart` | 218 InkWell；245/287 列表；297 Gesture；334 胶囊；465 源弹层；627 列表；717/723 TF autofocus | A B C T | P2 |
| `pages/live/live_player_sheet.dart` | 1 Gesture + 1 InkWell + 6 按钮 | A B D E | P2 |
| `pages/live/epg_sheet.dart` | 1 按钮 | B | P2 |
| `pages/music/music_home_page.dart` | 9 InkWell；662 TF；多 List/Grid | B C T | P2 |
| `pages/music/music_player_page.dart` | 1 Gesture + 9 按钮 + Slider(309) | A B Slider | P2 |
| `pages/music/music_widgets.dart` | InkWell/按钮 | B | P2 |
| `widgets/music/mini_player.dart`、`music_queue_sheet.dart` | Gesture/按钮 + 列表 | A B C | P2 |

### 5.4 云盘 / 登录 / 推送播放 / 福利 / 其他
| 文件 | 行号锚点 | 缺 | 级别 |
|---|---|---|---|
| `pages/cloud/login_sheet.dart` | 1196 phone / 1223 number / 1469-1494 / 1926 / 2252 LoginTextField / 1515/2147/2203 InkWell / 3 sheet | T N B E | P2（重点） |
| `pages/cloud/pg_auto.dart` | 258 numeric、528 TF、3 按钮、2 InkWell | N T B | P2 |
| `pages/cloud/emby_account_card.dart` | 486 TF(url/text) + 3 Gesture + 1 按钮 | A T B | P2 |
| `pages/cloud/cloud_drive_widgets.dart` | 695/709 TF + 1 InkWell + 8 按钮 + 2 PopupMenu | T B | P2 |
| `pages/cloud/auth_center.dart` | 108 TF autofocus + 4 按钮 | T B | P2 |
| `pages/cloud/files.dart` / `files_controller.dart` / `sort.dart` | 324/459 InkWell；列表 Lazy/菜单 | B C | P2 |
| `pages/cloud/cloud_drive_auth_controller.dart`、`login_controller.dart`、各 `*_gateway.dart`、`aliyun_oplist_login_sheet.dart`、`aliyun_pg_login_gateway.dart`、`node_login_gateway.dart` | 控制器/网关（UI 少） | —（随 login_sheet） | P2 |
| `pages/push/push_play_page.dart` | 370/455 Gesture；332 List；675/711 TF；19 按钮 | A C T B | P2 |
| `pages/push/push_play_detail_page.dart` | 1 InkWell + 4 按钮 | B | P2 |
| `pages/welfare/welfare_home_page.dart` | 175/783 Gesture（平台网格/拖拽排序）；2 Gesture；1 按钮 | A B C D | P2 |
| `pages/welfare/welfare_spider_main_page.dart` | 377/580 InkWell；756/1154 TF；942 Gesture；1048/1083 showSearch；TabBar | T A B C | P2 |
| `pages/welfare/banana_xjsp_home_page.dart` | 3 Gesture + 3 InkWell + 3 按钮 | A B C | P2 |
| `pages/welfare/banana_short_player_page.dart` | 3 Gesture + 0 按钮 | A D E | P2 |
| `pages/welfare/welfare_video_bridge_page.dart` | 2 Gesture + 3 InkWell + 9 按钮 + 942 浮层 | A B D E | P2 |
| `pages/welfare/welfare_settings_page.dart` | 448/781 TF(url) + 8 按钮 + 10 ListTile | T B | P2 |
| `pages/welfare/welfare_comic_reader_page.dart` | 2 Gesture + 5 按钮 | A B D | P2 |
| `pages/welfare/daily_battle_home_page.dart` | 546 TF(search) + 1 Gesture + 2 InkWell + 3 按钮 | T A B C | P2 |
| `pages/welfare/kanliao_home_page.dart`、`welfare_spider_home_page.dart`、`unsupported_platform_page.dart`、`banana_xjsp_home_page.dart` | 少量 Gesture/InkWell/按钮 | A B | P2 |
| `pages/diagnostics/site_diagnostics_page.dart` | 3 按钮 + 1 ListTile（无 Gesture） | B | P2 |
| `pages/cloud/native_cloud_drive_login_gateway.dart`、`one_platform_controller.dart`、`mdtv_controller.dart`、`live_tv_controller.dart`、`player_controls_controller.dart` 等 | 纯逻辑 | — | — |
| `widgets/player/*` | 见 §P3 | A B D E Slider | P3 |

---

## 六、打字 / 数字键覆盖方案（42 个 TextField 全量）

### 6.1 统一封装 `RemoteTextField`
- 外观：普通态与现有 `TextField` 一致；remote 聚焦态加 2.5px 主色描边/下划线 + 轻微放大（与 `FocusRing` 同视觉）；右上/右侧显示动作提示（`搜索`/`完成`/`下一项`）。
- 行为：
  1. `focusNode` 可被方向键到达；到达时 `ensureVisible`；
  2. OK/Enter：若尚未编辑 → 进入编辑并弹出系统输入法（`onTap`/`requestKeyboard`）；若正在编辑 → `onSubmitted` 提交（搜索类触发搜索；表单类跳到下一项 `FocusTraversalGroup.nextFocus()`；末尾项触发“完成”按钮）；
  3. 编辑中：Back 先收软键盘（`FocusNode.unfocus` 或 `onKeyEvent` 拦截 `KEYCODE_BACK` 返回 `KeyEventResult.handled` 并 `unfocus`），再按 Back 才退出页面/弹层；
  4. 提交/取消后：`FocusScope` 恢复到打开前的 `FocusNode`；
  5. `TextInputAction` 显式：search 类 `search`；表单类 `next`/`done`；URL 类 `done`；多行类（反馈/链接）`newline` + 单独“提交”按钮。
- 电视长文本兜底（P4-3）：URL/Token/分享链接类提供“粘贴”按钮（`Clipboard.getData`）与“手机扫码填”入口；不对所有输入框做，仅长文本类。

### 6.2 42 个输入点分级清单

**A 类 · 搜索关键词（9 处，短输入，Enter=搜索）**
| # | 文件:行 | hint | 现有配置 | 改造 |
|---|---|---|---|---|
| A1 | `pages/search/search_page.dart:790` | 搜索影片、剧集 | `textInputAction:search`，`autofocus` 仅桌面 | `RemoteTextField.search`，remote 下 autofocus；提交后焦点落结果首项 |
| A2 | `pages/short_drama/short_drama_page.dart:410` | 搜索短剧 | search | 同上 |
| A3 | `pages/music/music_home_page.dart:662` | 搜索音乐 | search + `_searchFocus` | 同上（保留现有 FocusNode） |
| A4 | `pages/welfare/welfare_spider_main_page.dart:756` | 搜索视频 | search | 同上 |
| A5 | `pages/welfare/daily_battle_home_page.dart:546` | 搜索每日大赛 | search | 同上 |
| A6 | `pages/welfare/welfare_spider_main_page.dart:1154` | 搜索分类 | 无 action | 补 `search` + 提交/清空按钮 |
| A7 | `pages/home/source_picker_page.dart:141` | 搜索源... | onChanged 实时过滤 | `RemoteTextField.search`；清空按钮可聚焦 |
| A8 | `pages/settings/zhanyuan_site_manage_page.dart:119` | 搜索站点 | onChanged | 同上 |
| A9 | `widgets/log_viewer_page.dart:210` | 按标签或内容搜索 | onChanged | 同上 |

**B 类 · URL / 地址 / Token（13 处，长输入，电视难点）**
| # | 文件:行 | 字段 | 现有 keyboardType | 改造 |
|---|---|---|---|---|
| B1 | `pages/settings/settings_page.dart:360` | TG 代理地址 | url | `RemoteTextField.url` + 粘贴/扫码入口 |
| B2 | `pages/settings/fallback_slice_source_page.dart:253` | 切片源（URL/名称） | 条件 url/text | `RemoteTextField.url` |
| B3 | `pages/settings/parser_manage_page.dart:309` | 解析器地址 | 条件 | 同上 |
| B4 | `pages/subscribe/subscribe_config_page.dart:122` | 订阅 URL | url | 同上 |
| B5 | `pages/live/live_tv_page.dart:723` | M3U/TXT URL | url | 同上；`717` 源名称（同弹窗，autofocus 已有）保持 `RemoteTextField` |
| B6 | `pages/mdtv/mdtv_settings_page.dart:262` | 自定义域名 | url | 同上 |
| B7 | `pages/player/player_page.dart:864` | 字幕地址 | url autofocus | 保留弹窗 autofocus，改 `RemoteTextField.url` |
| B8 | `pages/tmdb/tmdb_settings_section.dart:136` | TMDB 配置（API Key/域名） | 条件 | `RemoteTextField` |
| B9 | `pages/welfare/welfare_settings_page.dart:448` | 代理地址 | url | `RemoteTextField.url` |
| B10 | `pages/welfare/welfare_settings_page.dart:781` | 自定义域名 | url | 同上 |
| B11 | `widgets/settings/remote_default_source_section.dart:185` | manifest.json 地址 | url | 同上 |
| B12 | `pages/one_platform/one_platform_settings_page.dart:140/151` | JWT Token / user-key | 无（多行） | `RemoteTextField`（多行，底部“粘贴/保存”） |
| B13 | `pages/cloud/emby_account_card.dart:486` | Emby 地址/账号/密码（`keyboardType` 参数） | url/text/obscure | `RemoteTextField`（按字段类型分别 url/text/密码） |

**C 类 · 账号 / 密码 / 验证码（数字键重点）**
| # | 文件:行 | 字段 | keyboardType | 改造 |
|---|---|---|---|---|
| C1 | `pages/cloud/login_sheet.dart:1196` | 手机号 | `phone` | `RemoteTextField.phone`（digitsOnly 可选，保留 +86 等字符则不限）+ “获取验证码”按钮可聚焦（现 LoginSecondaryButton，核对是否可聚焦）+ 倒计时状态 |
| C2 | `pages/cloud/login_sheet.dart:1219` | 短信验证码 | `number` | `RemoteTextField.number(maxLength:6)` + `digitsOnly`；autofocus 于手机号提交后 |
| C3 | `pages/cloud/login_sheet.dart:1469/1474/1483/1494` | 账号/密码（账号登录） | 默认/obscure | `RemoteTextField`（账号 `text`，密码 obscure + `done`） |
| C4 | `pages/cloud/login_sheet.dart:1926` | 网页登录（Cookie/Token 粘贴） | 默认（多行） | `RemoteTextField` 多行 + 粘贴按钮 |
| C5 | `pages/cloud/login_sheet.dart:2252` | `LoginTextField` 公共组件 | 参数 | 直接升级为 `RemoteTextField` 的薄封装（加 `focusNode/autofocus/textInputAction/onSubmitted`） |
| C6 | `pages/profile/welfare_sheet.dart:193` | 福利解锁密码 | `number` + obscure | `RemoteTextField.number(obscure:true)`；autofocus（弹窗） |
| C7 | `widgets/vbox/vbox_login_sheet.dart:317` | 本地账号密码 | obscure | `RemoteTextField`；弹窗首项 autofocus |
| C8 | `widgets/backup_page.dart:296/439` | 备份口令（导出/导入） | obscure | `RemoteTextField`；显式“导出/导入”按钮焦点 |

**D 类 · 数字类（显式数字键）**
| # | 文件:行 | 字段 | 现状 | 改造 |
|---|---|---|---|---|
| D1 | `pages/cloud/pg_auto.dart:258/528` | **代理端口** | `TextInputType.number` + `digitsOnly` ✅ | 换 `RemoteTextField.number(maxLength:5)`；范围提示；软键盘 `done` 后焦点到保存按钮 |
| D2 | `pages/cloud/login_sheet.dart:1219` | 短信验证码（同上 C2） | number | 同 C2 |

**E 类 · 文本 / 内容类（非搜索、非 URL）**
| # | 文件:行 | 字段 | 现状 | 改造 |
|---|---|---|---|---|
| E1 | `pages/profile/profile_page.dart:648` | 新用户名 | autofocus ✅ | `RemoteTextField`，提交（Done）→ 保存 |
| E2 | `pages/player/player_page.dart:540` | 弹幕内容 | autofocus ✅，maxLength 100 | `RemoteTextField`；发送按钮可聚焦（TextField actions 的 TextButton 可聚焦，补环） |
| E3 | `widgets/player/panels/danmaku_search_panel.dart:116` | 资源名称 | 无 autofocus | `RemoteTextField.search` + autofocus |
| E4 | `pages/profile/feedback_sheet.dart:182/216` | 反馈正文/联系方式 | 多行/单行 | `RemoteTextField`（多行 `newline` + 底部提交按钮；联系方式 `text`） |
| E5 | `pages/push/push_play_page.dart:675/711` | 自动标题/链接 | 单行/多行 | `RemoteTextField`（链接带粘贴） |
| E6 | `pages/cloud/cloud_drive_widgets.dart:695/709` | 备注名称 / token | 单行 | `RemoteTextField`（token 带粘贴） |
| E7 | `pages/cloud/auth_center.dart:108` | 粘贴分享链接 | autofocus ✅ | `RemoteTextField.url` + 保留“取消/确定”按钮焦点顺序 |
| E8 | `widgets/vbox/vbox_settings.dart:282` | 通用输入行 | 可变 keyboardType | 透传 `RemoteTextField` |
| E9 | `pages/live/live_tv_page.dart:717` | 源名称 | autofocus ✅ | `RemoteTextField`（弹窗首项，提交后跳 723 URL） |

### 6.3 非输入框的“数字/方向”控件
| 控件 | 位置 | 遥控要求 |
|---|---|---|
| Slider ×5 | `pages/music/music_player_page.dart:309`；`widgets/player/player_progress_bar.dart:84`；`widgets/player/player_controls_view.dart:669`；`widgets/player/panels/subtitle_settings_panel.dart:194`；`widgets/player/danmaku/danmaku_settings_panel.dart:167` | 可聚焦（FocusRing）；左右键步进（Flutter Slider 默认支持左右键 `increase/decrease`，需确认焦点可达）；显示当前值；步长（进度 ±5s / 音量 ±5% / 字号 ±1 / 透明度 ±0.05） |
| Switch（`VboxSettingsRow.toggle` 等） | `widgets/vbox/vbox_settings.dart:125` 起 | 整行焦点，OK 切换；右侧 switch 仅作状态展示（`IgnorePointer` 或 `excludeSemantics`） |
| Dropdown / PopupMenu（5 文件） | `cloud_drive_widgets`、`emby_account_card`、`pg_auto`、`push_play_page`、`skip_settings_panel` | 焦点打开 → 上下选 → OK 确认 → Back 关 |
| TabBar（`mdtv_home:157/182`、`one_platform_home:120/154`、`welfare_spider_main:230/297`、`backup_page:258/263`） | 左右键切 Tab，焦点不丢，TabBar 自身可聚焦 |
| 网格拖拽排序（`welfare_home_page:783`、`_SortablePlatformGrid`） | TV 上不能用拖拽 → 提供“长按/OK 进入排序模式，方向键移动，OK 确认”或菜单“上移/下移” |

---

## 七、键位映射总表（最终态）

| 遥控键 | Android KeyEvent | Flutter 映射 | 作用（按优先级） |
|---|---|---|---|
| 上/下/左/右 | `KEYCODE_DPAD_UP/DOWN/LEFT/RIGHT` | `DirectionalFocusIntent`（默认） + `RemoteScope` 特例 | ① 焦点移动（`ReadingOrder`）；② 无可移动目标时滚动列表（上下）/横向行、Banner（左右）；③ Slider 上左右 → 值增减；④ 播放器画面：左右 seek ±5s、上下音量 |
| OK/中心 | `KEYCODE_DPAD_CENTER`、`KEYCODE_ENTER` | `ActivateIntent` | 激活焦点（按钮/卡片/Tab/输入框进入编辑）；播放器控制栏可见时：播放/暂停或激活当前按钮 |
| Back | `KEYCODE_BACK`、`KEYCODE_ESCAPE` | `DismissIntent` → `PopScope`/Navigator.pop | ① 收软键盘；② 关当前弹层/面板；③ 退页面；④ 首页再按退出 App |
| 菜单 | `KEYCODE_MENU` | 自定义 `OpenToolsMenuIntent` | 播放器打开工具面板；其他页忽略 |
| 播放/暂停 | `KEYCODE_MEDIA_PLAY_PAUSE`、`KEYCODE_HEADSETHOOK` | `PlayPauseIntent` | 播放器切换 |
| 播放/暂停/停止 | `KEYCODE_MEDIA_PLAY/PAUSE/STOP` | `PlayIntent/PauseIntent/StopIntent` | 播放器 |
| 上一/下一 | `KEYCODE_MEDIA_PREVIOUS/NEXT` | 自定义 `MediaPrevious/NextIntent` | 播放器上/下一集 |
| 快进/快退 | `KEYCODE_MEDIA_FAST_FORWARD/REWIND` | `MediaSeekIntent(±)` | 播放器 ±10s |
| 数字 0–9 | `KEYCODE_0..9` | 系统输入法 | 输入框处于编辑态时进入文本（验证码/端口/密码）；非编辑态不处理 |
| 音量 | `KEYCODE_VOLUME_UP/DOWN` | 系统处理（不拦截） | 系统音量 |

---

## 八、测试与验收方案

### 8.1 自动化（widget test，Flutter Check 门禁）
1. **新 `test/presentation/widgets/input/remote_scope_test.dart`**：
   - 构造一个含 3 个 `FocusableTap` 的列表，`InputModality.remote`；
   - `sendKeyEvent(arrowDown)` ×2 → `primaryFocus` 依次移动；
   - `sendKeyEvent(select)` → `onTap` 计数 +1；
   - 到末尾再按 `arrowDown` → 回绕到首项（`closedLoop`）；
   - `sendKeyEvent(goBack)` → `Navigator` pop 被调用一次；弹层打开时先关弹层。
2. **`test/presentation/shell/home_shell_page_test.dart:294` T.7 重写**（替换现有结构断言）：
   - 冷启动后 `primaryFocus` 非空且聚焦到顶栏搜索入口；
   - 按 `arrowDown` 焦点到 Banner；按 `select` 触发搜索；
   - 从内容区移动到底栏，`select` 后 `find.text('短剧')` 对应页被选中 / Tab 索引变化；
   - `goBack` 在首页不 pop（或调用 `SystemNavigator.pop` 被 mock）；
   - 验证 `RemoteScrollable`：ListView 溢出时焦点下移 → `ScrollPosition.pixels` 变化。
3. **每模块“遥控可达”最小用例**（新增约 12 个）：
   - 搜索页：聚焦搜索框 OK → 进入编辑；输入关键词 `tester.enterText` 提交 → 焦点到结果首项；
   - 短剧列表：`ShortDramaCard` 可被 `Focus.of` 焦点命中，`select` 打开详情；
   - 详情页：`FocusableTap` 5 处焦点环存在（现有 `focus_affordance_test` 保留）；
   - 播放器：控制栏隐藏时按任意键显示；`select` 在播放按钮触发 `togglePlay`；Back 第一次只隐藏控制栏（`PopScope.canPop == false`）；`MediaPlayPause` 生效；
   - 设置：`VboxSettingsRow.toggle` 整行焦点+OK 切值；
   - 云盘登录：手机号 `keyboardType` 为 phone、验证码为 number；聚焦输入框 `select` → 编辑态；
   - 弹层：`showDialog` 内 Back 只关弹层不 pop 页面。
4. **契约/静态守卫**：新增 `scripts/check_remote_coverage.py`（类似 `check_ui_tokens.py`）：扫描 `lib/presentation`，对“含 `onTap:` 的 `GestureDetector(` 且不在白名单（拖拽/长按/手势区域）”报错，并统计 `FocusRing(` 使用数；CI 里接 `flutter-check.yml`。初始可设 `--warn`，P2 后切 `--error`。

### 8.2 真机（G-10 清单）
按 `docs/真机验收清单_G09_G10.md` §3 的 17 项逐条执行并回填：
- 10-1 冷启动有可见焦点（KKTV 实测）→ 10-2 方向键移动有描边/放大 → 10-3 所有交互可聚焦（以 §5 清单为准逐页走）→ 10-4 焦点循环不消失 → 10-5 播放页 Back 两级 → 10-6 播放控制栏可聚焦 → 10-7~10-12 OK/Back/媒体键 → 10-13~10-17 全流程仅遥控。
- 另补 TV 专项：① 长 URL 输入（粘贴/扫码兜底）；② 短信验证码数字输入；③ 代理端口数字输入；④ 弹窗内输入法弹出后 Back 先收键盘；⑤ 底栏在 remote 下字号 1.35× 不被截断（`VboxBottomNav.widthFor` 固定 56/项，需真机确认 5 项 308dp 是否够）。

### 8.3 回归范围
- 触摸路径不得回归：所有 widget test + 现有 golden（`test/golden/i_pages_golden_test.dart` 等）；`check_ui_tokens.py`（圆角/字号/主色）；`check_dart_imports.py`；`check_docs_consistency.py`。
- `UiFormResolver` 单测（`ui_mode_resolver_test.dart`）补：`isTelevisionConfig`/首键升级/promoted 状态持久化。
- `SystemPlugin.kt` 新增方法：在 Android 端无法单测，用 `flutter analyze` + Build IPA/Release 编译验证（本次 iOS 侧不涉及）。

---

## 九、工作量与排期建议

| 阶段 | 范围 | 估算 | 依赖 |
|---|---|---:|---|
| S0 | 公共层：`RemoteScope`、`HardwareInputDetector`、`RemoteScrollable`、`RemoteTextField`、`FocusRing`/`FocusableTap` 增强、`SystemPlugin/Bridge` 兜底、manifest banner | 2 人日 | — |
| S1 | P0：底栏 + 首页（Banner/横排/海报卡/快捷分类）+ 主滚动容器 + 壳层 | 1.5 人日 | S0 |
| S2 | P1：搜索 / 短剧列表+详情 / 通用详情 / 源发现 / 分类排行 | 2 人日 | S0 |
| S3 | P2：我的 / 设置（全部）+ 直播 + 音乐 + 云盘登录（含数字/打字）+ 推送 / 福利 / 弹层 | 3 人日 | S0 |
| S4 | P3：播放器（键位、面板、PopScope、Slider、错误/投屏） | 1.5 人日 | S0 |
| S5 | P4：TV 细节、长文本兜底、焦点记忆、守门脚本、文档 | 1 人日 | S1–S4 |
| S6 | 测试：widget tests + G-10 真机 + KKTV 复测 | 1 人日 | S1–S5 |
| 合计 | | **约 12 人日** | 建议按 S1 → S2 → S3 → S4 → S5 分 4–5 个 PR 提交；每个 PR 只带自己的测试 |

**建议 PR 切分**：
1. PR-1：S0 公共层 + S1 P0（首个可验收里程碑：电视能切 Tab/进首页卡片/滚列表）
2. PR-2：S2（搜索/短剧/详情/源发现）
3. PR-3：S3（我的/设置/直播/音乐/云盘登录+输入）
4. PR-4：S4+S5（播放器 + TV 细节 + 守门脚本 + 文档）
5. 每个 PR 推 `main` 后等 `Flutter Check`（analyze + test）绿；Android 真机包用 `Build IPA/Release` 流程里的 `vbox-v7a.apk` 侧载到 KKTV 复测（v7a 已证实可安装）。

---

## 十、风险与回滚

| 风险 | 影响 | 缓解 |
|---|---|---|
| 把 `GestureDetector` 换成 `InkWell/FocusableTap` 后改变了触摸行为（水波纹/长按） | 手机端观感变化 | 保留 `GestureDetector` 于外层做手势、内层可聚焦仅承载 `onTap`；视觉 golden 回归 |
| `ReadingOrderTraversalPolicy` 在某些布局（复杂 Stack/浮层）顺序混乱 | 遥控跳焦点不按预期 | `RemoteScope` 允许页面用 `FocusTraversalGroup(order: NumericFocusOrder)` 显式排序；P0 真机验证后定策略 |
| 弹软键盘时方向键被系统输入法吞掉/焦点逃逸 | 输入不可用 | `RemoteTextField` 编辑态 `onKeyEvent` 拦截方向键（保持光标移动由 IME 处理），只把 Back 交给“收键盘” |
| `isTelevisionConfig` 读取 `Resources.configuration` 在部分 ROM 仍返回 `NORMAL` | 仍判 touch | 首键升级 `HardwareInputDetector` 兜底 + 持久化 |
| `hardware_input_detector` 误把“蓝牙键盘/手机 OTG 键盘”用户升级为 remote | 字号放大、焦点环显示 | 仅在 `Platform.isAndroid` 且 `!hasTouch` 或 `isTv` 时升级；或持久化后提供设置页“显示模式”覆盖（`app_ui_form_override` 已有三档，用户可改回 portrait） |
| KKTV 旧 ROM 对 `FocusRing` 的 `AnimatedScale`/阴影性能 | 焦点移动卡顿 | 缩放系数 1.04→可用 1.0（只描边）；`RepaintBoundary` 包裹卡片 |
| `targetSdk 36`/manifest 修改触发安装问题 | v7a 已可装；仅加 `android:banner` 不改 targetSdk | 不改 `minSdk/targetSdk`；banner 用普通 PNG 资源 |
| 回归范围大（33 个文件改 Gesture→Focusable） | 触摸侧回归 | 逐 PR 改、每 PR 跑 `flutter test` 全量 + golden；守门脚本只拦“新增的裸 GestureDetector onTap” |

**回滚**：每个 PR 独立可 revert；公共层全部是“包装/叠加”，不改变原有 widget 树结构（`RemoteScope` 只在 remote 模态启用，`touch/mouse` 路径无新增包裹时行为等价）；`SystemPlugin` 新方法失败时 `SystemBridge` 捕获异常回退 false。

---

## 十一、附录：本次扫描产物与可复现命令

- `flutter_input_audit.json`：146 文件逐文件计数（lines/gd/ink/btn/listtile/ftap/fring/focus/autofocus/textfield/controller/kbnamed/pageview/listview/gridview/scrollctrl/sheet/popscope/onkey）。
- `flutter_textfields.py` / `flutter_textctx.py`：42 个 TextField 的 行号 + hint/label/keyboardType/textInputAction/formatter。
- `flutter_pages_deep*.py`：首页/源发现/搜索/详情/播放器/设置/云盘登录/短剧/音乐/直播/福利/网盘文件/推送/我的 的交互点行号。
- 以上均在 `C:\Users\Administrator\dsh-work\vbox\patch\`；本方案不修改任何源码，落地时按 §四 阶段逐项改并同步本文件状态列。

---

## 十二、执行进度（2026-12-24 首批落地）

> 首批已完成并推送 `main`：提交 `e01b5c45`/`86e143d2`（P0 全量 + 部分 P1）。Flutter Check ✅（analyze 0 issue + 全部测试通过），Build IPA ✅，Release 已出 `v3.1661`（`86e143d2`，apk/ipa 齐全）。以下按方案条目列状态。

### 12.1 已完成（P0 全部 + P1 部分）

| 方案条目 | 文件 | 状态 |
|---|---|---|
| §三·五 焦点视觉规范 | `widgets/input/tv_focus_style.dart`（新增，主色/描边 3.0/2.5、放大 1.05/1.08/1.03、120ms） | ✅ |
| §三·二 FocusRing 增强 | `focus_ring.dart`：不传 `focusNode` 时监听子树焦点（`canRequestFocus:false`），默认 3px/1.05，`strongShadow` 选项 | ✅ |
| §三·二 FocusableTap 增强 | `focus_affordance.dart`：描边改 `scheme.primary`（去 `Colors.white`），增 `focusNode/scaleOnFocus/strokeWidth/focusColor/onFocusChange/ensureVisible`（无 Scrollable 祖先时跳过） | ✅ |
| §四 P0-2 RemoteScope | `remote_scope.dart`（新增）：OK/Enter/Select→ActivateIntent，Back/Escape/BrowserBack→DismissIntent→maybePop，媒体键（PlayPause/Stop/Next/Prev/FF/RW），菜单键→OpenToolsMenuIntent，ReadingOrderTraversalPolicy | ✅ |
| §四 P0-4 RemoteScrollable | `remote_scrollable.dart`（新增）：方向键无焦点邻居时滚动（PageView 翻页），有邻居时交框架；已包：`douban_home_page` 主 ListView、`short_drama_page` 网格 | ✅ 部分（其余列表待接） |
| §四 P0-5 模态兜底 | `ui_mode_resolver.dart`：`_defaultTvJudge` 增 `isTelevisionConfig()`；`UiFormController.promoteToRemote()`；`system_bridge.dart` + `SystemPlugin.kt` 增 `isTelevisionConfig`；`hardware_input_detector.dart`（新增，首键升级+持久化 `app_last_input_modality`，`app.dart` 根部包裹）；契约 `prefs_keys_v1.json` / `prefs_keys.dart` 登记该键（键数 98→99，测试同步） | ✅ |
| §四 P0-6 TV banner | `AndroidManifest.xml` `<application android:banner="@mipmap/ic_launcher">` | ✅（占位图，后续可换 320×180 专属 banner） |
| §四 P0-1 底栏可聚焦 | `vbox_nav.dart` `_tab()` → `FocusableTap`（主色描边 3 + 放大 1.05 + ActivateIntent） | ✅ |
| §四 P0-2 壳层 | `home_shell_page.dart`：`RemoteScope` + `ReadingOrderTraversalPolicy`（替换旧的空 `Focus(autofocus:true)`/WidgetOrder） | ✅ |
| §四 P0-2 初始焦点 | `home_page.dart` 搜索入口 `FocusNode` + remote 首帧聚焦；`short_drama_page.dart` 搜索框 `FocusNode` + remote 首帧聚焦 | ✅ |
| §四 P0-3 首页 | `douban_home_page.dart` Banner 卡、`douban_widgets.dart` `_SubjectRowCard`、`vbox_poster_card.dart` → `FocusableTap` | ✅ |
| §四 P1 短剧 | `short_drama_page.dart` `ShortDramaCard` → `FocusableTap`（详情页猜你喜欢自动继承）；网格 `RemoteScrollable` | ✅ |
| §四 P1 搜索 | `search_page.dart` 清空按钮 / 豆瓣 Tab → `FocusableTap`（导入 RemoteScrollable 待接列表） | ✅ 部分 |
| §四 P1 源发现 | `source_discovery_view.dart` `_VodPosterCard` → `FocusableTap` | ✅ |
| §四 P1 我的 | `profile_page.dart` 4 处 GestureDetector（头像/改名/观看记录入口/观看记录横排）→ `FocusableTap` | ✅ |
| §四 P1 福利/推送/直播 | `welfare_home_page.dart` 完成按钮、`welfare_spider_main_page.dart` 网格卡、`push_play_page.dart` 编辑卡 → `FocusableTap`；`live_tv_page.dart` 去除空 GestureDetector 并恢复 `_ChannelCard.onLongPress`（EPG） | ✅ |

### 12.2 新增/更新测试

- `test/presentation/widgets/input/remote_scope_test.dart`（新增）：FocusableTap 主色描边 + select 触发、touch 模态不显示；RemoteScope 方向键/select/Back 逐层返回；媒体键回调；HardwareInputDetector 首键升级；RemoteScrollable 列表滚动。
- `test/presentation/ui_mode/ui_mode_resolver_test.dart`：假桥补 `isTelevisionConfig`，调用序列断言更新。
- `test/presentation/widgets/input/input_test.dart`：FocusRing 默认 scale 断言 1.04→1.05。
- `test/contract/prefs_keys_test.dart`：键数 98→99。

### 12.3 待办（后续 PR）

- **P0-4 剩余列表**：`source_discovery_view`（540/724/806/890/926 列表）、`search_page`（892/1064/1186/1218）、`profile_page`（87 ListView、横排横滚）、`settings_page` 各 ListView、`welfare_home_page`/`welfare_spider_main_page`/`music_home_page`/`live_tv_page`/`cloud/files`/`push_play_page` 等包 `RemoteScrollable`（横向条/PageView 用 `axis: Axis.horizontal`）。
- **P1 剩余**：`detail_page.dart` 补 `FocusRing` 与 `_StillCard` GestureDetector；`category_page.dart` 1 处 Gesture；`welfare_home_page.dart:783` 平台网格拖拽排序改遥控排序；`push_play_page.dart` `_itemCard`（只 onLongPress）改可达（如长按菜单另设入口）；`search_page` 结果卡片核对。
- **P2 全部**：设置（`VboxSettingsRow` 整行焦点 + FocusRing、toggle 整行 OK 切换）、直播 `_ChannelCard` 焦点环（`VboxCard` 内部为 InkWell）、音乐（搜索框/列表/滑块/迷你播放器）、云盘登录（`LoginTextField`→RemoteTextField、数字键盘 number/phone）、推送添加弹层、下载/更新/日志/备份/登录 sheet/投屏/弹幕面板等；弹层统一 `PopScope`/`DismissIntent`。
- **P3 播放器全部**：整屏手势键位化、控制栏焦点、9 个面板、5 个 Slider、`PopScope` 两级返回、`player_error_view`、投屏 sheet、媒体键接 `PlayerControlsController`。
- **P4**：`RemoteTextField` 统一封装与 42 个 TextField 接入；长 URL 的粘贴/扫码兜底；焦点记忆；`check_remote_coverage.py` 守门脚本；G-10 真机验收回填（KKTV 需重测）。
- 说明：本批由主代理直接执行（未拆子代理）；后续可继续按 §九 PR 切分推进，或把 P2/P3 按模块并行分派。

---

## 十三、第二批执行进度（2026-12-24 晚，4 子代理并行）

> 提交：`5f1decf6`（Flutter Check ✅，analyze 0 issue，全量测试通过；golden 像素零回归）。第二批共 74 个文件改动，覆盖 P1 收尾 + P2 + P3。

### 13.1 子代理分工

| 子代理 | 范围 | 产出文件数 |
|---|---|---|
| `tv-p1-detail` | 详情页 / 分类页 / 源发现 / 搜索页 | 4 |
| `tv-p2-settings` | 设置页 + 全部 `TextField` → `RemoteTextField` + 云盘登录/账号 | 29 |
| `tv-p3-player` | 播放器页键位/PopScope + 控制栏/面板/投屏/弹幕设置 | 18 |
| `tv-p2-music-welfare` | 音乐 / 福利 / 直播 / 推送 / 我的 / 弹层 / 皮肤 | 30 |
| 主代理 | `RemoteTextField` 公共层 + 兜底 + 剩余 2 处 TextField + 修复/推送/CI | 3 |

### 13.2 新增公共层

- **`RemoteTextField`**（`widgets/input/remote_text_field.dart`，约 340 行）：原生 `TextField` 等价外观 + remote 下主色 2.5px 描边 + 聚焦时右侧动作提示胶囊（输入/搜索/完成/下一项/发送）+ `restoreFocusOnSubmit`（提交后焦点回到打开编辑前的节点）；工厂 `.search` / `.url` / `.number`。touch 路径不改 decoration、不注入 style（golden 像素零变化）。
- **`FocusRing` 兜底**：宿主未注入 `UiFormController` 时退化为 touch 语义（不抛 ProviderNotFoundException），使独立组件测试/局部预览安全。

### 13.3 已落地项

| 模块 | 内容 |
|---|---|
| 详情页 | 5 处 FocusableTap 加 `scaleOnFocus: 1.03`；`_EpisodeCell` 包 FocusRing；`_StillCard` 重写为 `FocusableTap`（主色描边+1.03×，去掉白边）；全文件无 GestureDetector |
| 分类页 | `GridView` 包 `RemoteScrollable`；`_PosterCell` → `FocusableTap` |
| 源发现 | 分类条/筛选条横向 `RemoteScrollable`；主 ListView/GridView 纵向 `RemoteScrollable`；`_FilterChip`/“加载更多” InkWell 包 FocusRing |
| 搜索页 | 搜索框 → `RemoteTextField`（保留 `_focus`/Ctrl+F/Esc 与 decoration）；空态/结果/多列/历史 chips/豆瓣 Tab 包 `RemoteScrollable` |
| 设置 | `VboxSettingsRow` 包 FocusRing（整行圆角 0）；toggle 整行 OK 切换（Switch IgnorePointer）；`VboxSettingsInputRow` → RemoteTextField；`settings_page` 及 4 个子页 + 订阅配置 + 远程默认源 + TMDB 全改 RemoteTextField + ListView 包 RemoteScrollable |
| 云盘登录 | `LoginTextField` → RemoteTextField（新增可选 focusNode/autofocus/onSubmitted）；`pg_auto` 数字行、`cloud_drive_widgets` 两处、`auth_center` 粘贴链接、`emby_account_card` 全改；`feedback_sheet`/`welfare_sheet`/`vbox_login_sheet`/`backup_page`/`log_viewer_page`/`danmaku_search_panel`/`source_picker`/`one_platform_settings`/`daily_battle`/`welfare_settings`/`welfare_spider_main`/`music_home`/`short_drama`/`live_tv`/`push_play`/`player_page` 等 42 处 TextField 全量接入（全仓 `TextField(` 仅剩 `RemoteTextField` 内部 1 处） |
| 播放器 | `PopScope.canPop = !_controlsVisible && !_panelOpenCached`（两级返回：先收面板/控制栏，再退出）；`Focus(onKeyEvent: _onPlayerKey)`：控制栏隐藏时方向/OK 唤出；控制栏可见时 ←/→ seek ±5s（长按 ±1s）、↑/↓ 音量 ±5%（长按 repeat）；媒体键 PlayPause→togglePlay、Next/Prev→切集、Stop→暂停；锁定态仅放行播放/暂停。顶栏/底栏 `_IconButton`/`_BarButton`/`_DanmakuInputPill` 包 FocusRing；进度 Slider 包 FocusRing；错误重试按钮 → `FocusableTap` + remote autofocus；9 个面板 + 弹幕设置 + 投屏面板：`RemoteScrollable` + 首项 autofocus + 选项 maybePanelFocusRing |
| 音乐 | `mini_player` 拖拽保留、点击挪到内层 FocusableTap；`music_home_page` 6 组滚动包 RemoteScrollable + 9 处 InkWell 包 FocusRing；播放页 Slider/歌词/主要按钮包 FocusRing；歌单行/队列弹层包 FocusRing + 首项 autofocus |
| 福利 | `welfare_home_page` 滚动包 RemoteScrollable（拖拽排序卡片保留）；`welfare_spider_main_page` TabBar/PageView/网格/分类导航包 RemoteScrollable + 4 处 InkWell 环；`banana_xjsp`/`banana_short_player`/`welfare_video_bridge`/`welfare_comic_reader`/`daily_battle`/`kanliao`/`welfare_spider_home`/`unsupported_platform` 均包滚动 + 改点击 GestureDetector → FocusableTap |
| 直播 | `_ChannelCard` 包 FocusRing（保留长按 EPG）；频道 GridView/分类横条/源浮层 ListView 包 RemoteScrollable；`live_player_sheet` 预览点击 → FocusableTap，回看/全屏/播放按钮包环，线路列表包 RemoteScrollable |
| 推送/我的/皮肤/弹层 | `push_play_page` 主列表 RemoteScrollable、类型 chip 包环；`push_play_detail` 选集包环；`profile_page` 主 ListView + 观看记录横排包 RemoteScrollable；`library_views` 收藏/历史包环+滚动；`vbox_skin_picker` 四个皮肤卡包环；`download_overlay_widgets` 管理弹窗滚动/按钮包环、悬浮按钮内层 FocusableTap；`update_sheet` 滚动+按钮环+标题栏按钮 FocusableTap；`vbox_login_sheet`/`backup_page`/`log_viewer_page` 滚动+按钮包环 |

### 13.4 已知未做 / 风险

- `welfare_home_page` 排序编辑态的拖拽卡片：无 onTap、纯拖拽手势，未做 FocusableTap（遥控下不能“进入编辑拖拽”），后续可加“遥控长按/菜单键进入排序”。
- `push_play_page` 的 `_itemCard`：只有 onLongPress 删除、无 onTap，未加 FocusableTap（只包了 FocusRing）。
- 播放器：`mediaStop` 无真正 stop API（映射暂停）；菜单键 `OpenToolsMenuIntent` 与媒体快进/快退 `RemoteScope.onSeek` 未在页面注入回调（播放器页内自己处理了 ←/→ seek）；投屏面板首项 autofocus 已加。
- 列表页面的结果卡片多沿用 `InkWell`（可聚焦、有 Material focusColor）但未统一包 `FocusRing`；需要逐一补齐可继续。
- 真机 KKTV 复测（G-10）未做；本机无 Flutter SDK，全部靠 CI `flutter analyze` + 全量测试验证（已通过）。

---

## 十四、第三批执行进度（2026-12-24 深夜，4 子代理并行）

> 提交 `382eeba9`（Flutter Check ✅，analyze 0 issue，2952 tests ⋯ 全量通过 + coverage 70.2% 达标 + contract checks 12 项通过）。第三批共 **47 个文件**（含新脚本与新测试）。

### 14.1 子代理分工

| 子代理 | 范围 | 改动文件 |
|---|---|---|
| `tv3-douban-home` | 豆瓣首页/分类/榜单/widgets、首页 Banner、源选择/源浮层、home_page 顶栏 | 9 |
| `tv3-detail-live` | 详情页、短剧详情/列表、EPG、直播页/直播面板、MDTV 4 文件、OnePlatform 5 文件 | 15 |
| `tv3-cloud-misc` | 云盘 6 文件、诊断、音乐播放、福利设置、播放器导出按钮/日志、错误页、弹幕选集面板、响应式网格、快速网格、story 页、分类页、搜索页 | 17 |
| `tv3-welfare-tests` | 福利排序遥控入口、推送卡整卡可点、下载浮层按钮环、新守卫脚本、新测试 | 4 + 2 新建 |
| 主代理 | 修 analyzer 4 处、文档脚本数、推送、CI | 4 |

### 14.2 本批新增能力

- **福利平台排序遥控化**（`welfare_home_page.dart`）：remote 模态下标题区出现「编辑排序」`FocusableTap` → `_enterEditMode()`；编辑态每张卡片内层 `FocusableTap`，OK 与下一张交换（最后一张与第一张交换），走既有 `_movePlatform`/`_ordered` 持久化；退出走既有「完成」。触摸端长按拖拽逻辑一字未动（外层 GestureDetector 保留）。
- **推送卡整卡可点**（`push_play_page.dart`）：`_itemCard` 原只有 onLongPress；remote 下包 `FocusableTap(onTap: _playItem(item))` 进播放/详情（与右侧按钮同一入口），触摸端仍为 `FocusRing`。
- **全部滚动容器覆盖**：详情页 9 个（含 `_StillGalleryPage` PageView）、短剧详情 5、短剧列表 3、EPG、直播、MDTV/OnePlatform 11、豆瓣分类/榜单/首页 Banner/快捷分类/横排、云盘登录 7 个、云盘 4、诊断 2、音乐播放、福利设置 3、播放器调试日志、错误页 2、选集面板（修成外层包 SingleChildScrollView）、`responsive_grid`、`vbox_quick_grid`、`vbox_story_page` 2、分类页横条 2、搜索页第 6 个（调试日志）——**全仓 `RemoteScrollable` 计数已 > 滚动容器计数（164 vs 162）**。
- **FocusRing 补环**：豆瓣 `_QuickTile`/筛选 chip/榜单行/源选择行、详情页播放胶囊/选集格、短剧选集/动作按钮/骨架换一批、MDTV/OnePlatform 卡片与 chip/TabBar、云盘按钮（登录主/次按钮、验证码、保存、步骤、重试、删除、测试、网页登录）、诊断结果、福利设置按钮、搜索页结果卡/排行/提交/清空/错误重试/导出日志、分类页返回/源下拉/重试、`vbox_quick_grid`/`vbox_story_page` 按钮、下载浮层进度/完成/失败行按钮、播放器导出日志按钮（GestureDetector → FocusableTap）。
- **云盘 Emby 3 处点击 GestureDetector → FocusableTap**（保留 `_busy ? null` 禁用语义）；MDTV/OnePlatform 详情封面 `GestureDetector(onTap: _play)` → `FocusableTap`；源选择页清除按钮 → `FocusableTap`。
- **新守卫脚本** `scripts/check_remote_coverage.py`：按文件统计滚动容器/RemoteScrollable、GestureDetector(onTap)/FocusableTap、InkWell/FocusRing，输出 gap 排行；默认只报告不阻断（`--fail-over N` 可选门槛）。当前汇总：滚动容器 162 / RemoteScrollable 164；GD(onTap) 13 中 3 未换（均为播放器整屏手势/遮罩/拖拽等合理保留）；InkWell 106 vs 焦点环 183；FocusableTap 48。
- **新测试** `test/presentation/widgets/input/remote_scrollable_test.dart`：remote 下方向键无邻居滚动列表 offset>0；touch 下 RemoteScrollable 原样返回 child 且方向键不滚动；无 UiFormController Provider 时 FocusRing 不抛异常。

### 14.3 本批修正的 CI 问题

| 轮次 | 问题 → 修复 |
|---|---|
| 第三批首推 `85d0f68b` | analyze 4 处：`douban_category_page` 两处 RemoteScrollable 包裹多一个 `)`（缩进错位）；`mdtv_video_detail_page`/`one_platform_video_detail_page` 的 FocusableTap `borderRadius: BorderRadius.circular(VboxRadii.card)` 类型错（应为 `VboxRadii.card`），后者缺 `radii.dart` 导入 → 全修 → `779c53b2` |
| `779c53b2` | Flutter Check 仅 `contract-checks` 失败：`docs/VBOX_PLAN_v6.51.md:3595` 写「15 脚本」，新增 `check_remote_coverage.py` 后目录实为 16 → 文档改 16 推 `382eeba9` |
| `382eeba9` | ✅ **Flutter Check success**（analyze 0 issue，2952 tests 全过，coverage 70.2% 达标，contract checks 通过） |

### 14.4 已知保留（不再改）

- `GestureDetector(onTap)` 仅剩 3 处：播放器整屏手势层（onTap 切控制栏 + 双击 + 长按倍速 + 滑动）、播放器面板遮罩层（点空白关面板）、推送/福利拖拽卡外层（保留 onLongPress 拖拽）。均为合理的触摸手势层。
- 部分 `InkWell` 仍用 Material 自带 focusColor 未外包 FocusRing（gap 排行前几：`source_discovery_view` 4 处、`search_page` 1 处等）；已可聚焦可操作，仅视觉环不统一，真机验收后可按需补。
- FocusRing 包在 `Material(child: InkWell)` 外侧的几处（云盘/搜索排行/福利按钮）：环在 Material 外，remote 真机需确认不被 Material 背景遮挡（若不明显，把 FocusRing 挪进 Material 内层即可）。
- 真机 KKTV G-10 验收仍未做（需你在 TV 上实按）；本机无 Flutter SDK，全部靠 CI。

---

## 十五、自检审计与修复（2026-12-25 凌晨，2 审计子代理 + 主代理修复）

> 触发：三批完成后用户要求「委派多个子代理自检」。`audit-core`（公共层/壳层/原生桥）与 `audit-pages`（页面层）只读审计，共报 P0 4 项、P1 10 项、P2 ~15 项。**主代理已修完全部 P0 + 主要 P1**，提交 `27f0fe96`，**Flutter Check ✅（analyze 0 issue，全量测试通过）**，Release `51627697807` 构建中（APK 已出、Windows 进行中）。

### 15.1 已修（P0）

| 问题 | 根因 | 修复 |
|---|---|---|
| FocusableTap 焦点环/放大真机可能永不亮 | `onShowFocusHighlight` 依赖 `FocusHighlightMode.traditional`（Android 无鼠标默认 touch） | 改用 `onFocusChange`（无条件回调）+ `show = _focused && enabled && _remote`（`focus_affordance.dart`） |
| FocusRing 描边被 child 的 Material/背景盖住 | `DecoratedBox(decoration:)` 画在 child 之下 | 改 `DecorationPosition.foreground`；`remote=false` 时不建 Focus 监听（`focus_ring.dart`） |
| RemoteTextField 提交后焦点不归位 | `_syncFocus` 触发时 `primaryFocus` 已是自身 | `FocusManager.instance.addListener` 提前记录 `_lastPrimary`，聚焦时存 `_previousFocus`；提交时校验 `mounted`+try/catch（`remote_text_field.dart`） |
| 播放器根 `Focus(autofocus:true)` 吃掉全部方向键 → 控制栏/面板永远到不了 | `_onPlayerKey` 在 `onRoot` 时把 ←→ 做 seek、↑↓ 做音量全部 handled，OK ignored | 根不再 autofocus（`autofocus:false`）；初始焦点给底栏「播放/暂停」按钮（`_BarButton` 新增 `autofocus`，`_PlayButton` remote 下传 true）；锁定态仍可唤锁按钮 |
| 播放器不在 RemoteScope 子树 → 菜单键/媒体快进/onSeek 失效 | RemoteScope 只在 HomeShellPage 内 | 播放器外包 `RemoteScope(onToolsMenu, onSeek)`；**全局**：RemoteScope + TenFootScaler 提升到 `MaterialApp.builder`（app.dart），覆盖所有 push 路由与弹层；home_shell 去掉重复包裹；shell 测试宿主同步 builder |
| 路由/弹层打开后无初始焦点 | push 的新路由不在 shell 子树，且多数页无 autofocus | 新增 **`RemoteAutoFocus`**（`widgets/input/remote_auto_focus.dart`，挂 MaterialApp.builder）：仅 remote、当 `primaryFocus` 是空 FocusScopeNode 时把焦点落到该 scope 首个可聚焦节点；已有真实焦点绝不抢 |
| RemoteScrollable 滚动兜底永不触发 | 原用 `findFirstFocusInDirection`（语义是「按方向取最边上节点」，非「有无邻居」，几乎恒为 true → 一直 ignored） | 重写为**几何邻居探测**：遍历最近 FocusScope 的可聚焦节点，只算**视口内可见**的候选（ListView cacheExtent 里屏外项不算）；落在方向上才交框架；否则滚一屏（PageView 翻页）；轴不匹配 → 放行冒泡给外层容器；文本输入焦点（EditableText）→ 豁免；ScrollPosition 优先 controller，否则自身子树第一个 Scrollable（不再误取内层横向行） |

### 15.2 已修（P1）

- **RemoteTextField 遥控提交**：focus 时 post-frame `SystemChannels.textInput.invokeMethod('TextInput.show')` 兜底弹 IME；外层 `Focus(onKeyEvent)` 拦 `select`/`gameButtonA` 直接 `_handleSubmitted`（EditableText 默认只认 enter）；聚焦显示动作胶囊时 `contentPadding` 右侧 +60 防遮文本尾部。
- **首页冷启动首键升级后补焦**：`home_page.dart` 新增 `didChangeDependencies`（首次 `modality==remote` 且当前焦点为空/scope 时 `_searchFocus.requestFocus()`）。
- **推送卡双焦点停靠**：`push_play_page.dart` remote 分支用 `ExcludeFocus` 包内层播放 `IconButton`（整卡 FocusableTap 唯一停靠点；点击仍可用）。
- **福利遥控排序即时落盘**：`_moveByRemote` 交换后立即 `unawaited(_saveOrder())`（防切 Tab/Back 丢失）。
- **HardwareInputDetector 补 enter/numpadEnter**：焦点不在 EditableText/TextField 时作为 OK 触发 promote（国产遥控只发 ENTER 的场景）。
- **Provider 健壮性**：`remote_scope.dart`、`input_shortcuts.dart`、`hover_affordance.dart` 的 `context.select` 加 try/catch（无 Provider 不抛）。
- **DismissIntent**：优先用 `primaryFocus.context` 的 Navigator.maybePop，失败再退回自身 context。
- **播放器面板关闭归还焦点**：`_onControlsPanelStateChanged` 面板由开→关且 remote 时，若 primaryFocus 为空/scope → `_keyFocusNode.requestFocus()`（恢复 onRoot seek/音量）。
- **测试**：`home_shell_page_test` harvest 补 MaterialApp.builder TenFootScaler；`remote_scope_test`/`remote_scrollable_test` 滚动用例按键 8→16 次（测试视口内 10 项，先逐项移焦点再滚动）。

### 15.3 CI 轨迹（自检修复批）

| 提交 | 结果 → 处理 |
|---|---|
| `f2ee8558` | ❌ analyzer 4 条 info：`remote_auto_focus` 可空类型、`remote_scrollable` `prefer_conditional_assignment`/2 处非空类型 → 修 → `dc1235a7`+`76207a40` |
| `76207a40` | ❌ 2 条：home_shell 未用 input import；`scope == null` 恒假 → 删 → `02b083c3`+`9aee6b8b` |
| `9aee6b8b` | ❌ 2 个滚动测试失败（按 8 次只够移焦点 8 项，测试视口可见 10 项 → 未到滚动）→ 先修邻居探测只算视口内（`01a5392f`）测试仍 8 次不够 → 测试改 16 次 → `27f0fe96` |
| `27f0fe96` | ✅ **Flutter Check success**（analyze 0 issue，全量测试通过） |

### 15.4 剩余未修（P2，后续按需）

- 部分弹层/页面仍缺显式首焦（`RemoteAutoFocus` 已做全局兜底，但如播放器面板关闭后 / 某些 dialog 的 SimpleDialogOption 环仍靠默认 focusColor；`_pickDisplayMode` SimpleDialogOption 无 FocusRing）。
- 少量滚动容器仍漏包：`source_discovery_view.dart:541`（排序/筛选 sheet 的 ListView）、`push_play_page.dart:648`（添加推送 sheet 的 SingleChildScrollView）、`cloud/sort.dart:152`（ReorderableListView）、漫画阅读器（列表子项无聚焦节点 → 焦点不在子树 → 不滚，需给图片加 FocusableTap 或外层用 Focus 监听）；4 处 `SingleChildScrollView(child: RemoteScrollable(...))` 顺序颠倒（能滚但语义反，可统一）。
- `tg_channel_list_page` 等表单提交按钮无 onSubmitted 快捷提交 / 无 FocusRing；`settings` 子页与 `cloud/sort.dart`、`tg_channel_list` 的 ReorderableListView 遥控无排序路径；`live_tv_page` EPG 长按 OK 未接；`welfare_video_bridge_page` 面板遮罩无 Back 关闭；漫画阅读器 `_toggleBars` 遥控不可触达。
- `FocusableTap` 内层 `HitTestBehavior.opaque` 与原 `deferToChild` 的差异（拖拽悬浮球/迷你播放器/更新条需真机回归）；`FocusableTap` 在桌面键鼠模态下可见焦点环（`_remote` 仅 remote 显示；独立测试无 Provider 时默认 true）。
- `TenFootScaler` 系统 textScale 叠加未 clamp；Manifest banner 仍用 `@mipmap/ic_launcher` 占位（建议 320×180 drawable）；`_StillGalleryPage` 的 `Focus(autofocus:true)` 未按 remote 门控。
- 播放器进度条 `Slider(onChanged: (_) {})` 空闭包：遥控方向键/OK 调 Slider 是否触发 `onChangeEnd` 需真机验证（若不触发则 TV 上拖进度条无效，需改为本地 preview 值 + onChangeEnd 提交）；`RemoteScope` 媒体键回调除播放器外未注入（首页媒体键无操作）。
- 真机 KKTV G-10 验收仍未做（本机无 Flutter SDK）。

---

## 十六、P2 收尾修复（2026-12-25 凌晨，主代理 + 1 子代理）

> 提交 `9f95f897`，**Flutter Check ✅**（analyze 0 issue、全量测试通过）。本批清掉 §15.4 中列出的大部分 P2。

### 16.1 已修（公共层 · 主代理）

| 项 | 修复 |
|---|---|
| 播放器进度条 Slider 空闭包（遥控调了值不显示也不提交） | `PlayerProgressBar` 改 StatefulWidget：`onChanged` 更新本地预览值 `_dragValue`（拖动/方向键实时可见）、`onChangeEnd` 调 `_commit` 提交 seek；`didUpdateWidget` 在 duration 变化（切集）时清预览 |
| 4 处 `SingleChildScrollView(child: RemoteScrollable(...))` 顺序颠倒 | 改为 `RemoteScrollable(child: SingleChildScrollView(...))`（`player_controls_view` 弹幕设置、`danmaku_settings_panel`、`engine_picker_panel`、`tools_quick_menu`） |
| 十英尺缩放叠加系统缩放未 clamp | `TenFootScaler` 总倍率 `(base * factor).clamp(1.0, maxScale)` |
| 漫画阅读器无聚焦子项 → 焦点不进子树 → 方向键不滚 | `RemoteScrollable` 新增 `takeFocusWhenEmpty`（子树无聚焦节点时容器自身成为焦点停靠点，autofocus+可遍历）；漫画阅读器启用；工具栏按钮补 FocusRing |
| 播放器弹幕/字幕弹窗遥控提交 | 输入框加 `onSubmitted` 直接 pop 提交；取消/发送（加载）按钮包 `FocusRing` |

### 16.2 已修（页面层 · 子代理 `p2-scroll-forms`，10 文件）

| 文件 | 修复 |
|---|---|
| `source_discovery_view.dart` | 筛选/排序 sheet 内 `ListView(shrinkWrap)` 包 `RemoteScrollable` |
| `push_play_page.dart` | `PushPlayAddSheet` 的 `SingleChildScrollView` 包 `RemoteScrollable`；标题/链接输入 `onSubmitted` 保存；标题 remote autofocus |
| `cloud/sort.dart` | `ReorderableListView` 包 `RemoteScrollable`；remote 显示「遥控排序：OK 与下一项交换」提示；每项 `FocusableTap` 与下一项交换（保留原 key、触摸拖拽不变） |
| `tg_channel_list_page.dart` | `ReorderableListView` + 预置 `GridView` 包 `RemoteScrollable`；`_channelRow` remote 下 `FocusableTap` 与下一项交换；`AddTgChannelSheet` 两输入框 `onSubmitted`（下一项/提交）、remote autofocus；「添加」包 `FocusRing` |
| `fallback_slice_source_page.dart` / `parser_manage_page.dart` | 名称 autofocus(remote)+nextFocus，API 框 `onSubmitted: _add()`；`_addButton` 包 `FocusRing` |
| `subscribe_config_page.dart` | 输入框 remote autofocus（已有 onSubmitted）；`_buildAddButton` 包 `FocusRing` |
| `live_tv_page.dart` | `_ChannelCard` remote 下外层 `Focus(onKeyEvent)`：`KeyRepeatEvent` 且 `select/gameButtonA` → 触发 `onLongPress`（EPG）；KeyDown 不消费仍走 InkWell onTap |
| `welfare_video_bridge_page.dart` | `PopScope(canPop: !(_showLinePanel || _showSelectPanel))`：面板打开时 Back 先关面板不退出整页 |
| `welfare_comic_reader_page.dart` | 工具栏/错误态按钮包 `FocusRing` |

### 16.3 CI

| 提交 | 结果 → 处理 |
|---|---|
| `18e8a622` | ❌ `cloud/sort.dart:229` `return FocusableTap(...),` 用逗号结尾（应为 `);`）→ 修 → `9f95f897` |
| `9f95f897` | ✅ Flutter Check success（analyze 0 issue，全量测试通过）；Build IPA 排队、Release 待其完成 |

### 16.4 仍未做（真机/低优先）

- 真机 KKTV G-10 验收（本机无 Flutter SDK）。
- `FocusableTap` 内层 `HitTestBehavior.opaque` 对悬浮球/迷你播放器/更新条拖拽的手感回归（需真机）。
- Manifest banner 仍是 `@mipmap/ic_launcher` 占位（建议出 320×180 drawable）。
- `_StillGalleryPage` 的 `Focus(autofocus:true)` 未按 remote 门控（touch 进剧照全屏也 autofocus，但无可见视觉差异；左右键 `_onKey` 在 touch 外接键盘时才生效）。
- `RemoteScope` 媒体键回调除播放器外未注入（首页等按媒体键无操作）；`push_play_page._confirmRemoveOne`/设置清缓存等 AlertDialog 首按钮 autofocus 未加（`RemoteAutoFocus` 已全局兜底首焦，够用）。
- `tg_channel_list` 预置频道禁用项不可聚焦（正确）；`cloud/sort.dart` 的 ReorderableListView 在 `buildDefaultDragHandles:true` 下触摸手柄仍可拖。

---

## 十七、全量推送与编译结果 + 未完成盘点（2026-12-25 02:31）

### 17.1 全部代码都在 main，最新一轮构建结果

- main HEAD：`2d3e5db73e`（ci: auto bump version to **3.1664**），功能头 `9f95f897a4`（P2 收尾）。
- `Flutter Check`（`9f95f897`）：✅ success（analyze 0 issue + 全量测试 + coverage ≥70% + contract checks）。
- `Build IPA (巨魔安装版)`（`9f95f897`）：✅ success → 触发 Release 资产。
- `Release Assets`（`9f95f897`，run `51638856619`）：✅ success（APK/EXE/DMG 全部重编译并 attach）。
- auto bump `2d3e5db73e` 的 `Release Assets`（run `51641618872`）：✅ success → **v3.1664 已发布（2026-12-25 02:30 北京时间）**：vbox-arm64.apk 163.8MB / vbox-v7a.apk 148.6MB / vbox-setup.exe 261.1MB / vbox.dmg 157.5MB / vbox.ipa 89.5MB。
- 说明：手动 `workflow_dispatch` 的 Release run `51638877741` 因 macOS runner 被取消（GitHub 容量），失败不影响发布；正式产物来自 `workflow_run` 自动 run。

### 17.2 未完成清单（真实剩余）

**A. 只能在真机验证/完成的（代码已到位）**
1. KKTV 真机 G-10 验收：冷启焦点、焦点环/放大可见性、方向键遍历、OK 激活、Back 两级返回、输入法弹出/提交（RemoteTextField 的 `TextInput.show` 兜底）、播放器方向键 seek/音量/媒体键、进度条 Slider 遥控调节是否触发 onChangeEnd、遥控排序（福利/云盘/TG）、长按 OK 触发 EPG。**必须真机**。
2. `FocusableTap` 内层 `HitTestBehavior.opaque` 对拖拽悬浮球 / 迷你播放器 / 更新条的手感回归（golden 测不到手感）。
3. Play 商店/电视桌面 banner：Manifest 仍用 `@mipmap/ic_launcher` 占位，未出 320×180 banner drawable。

**B. 有意保留的手势层（不算缺陷）**
- `GestureDetector(onTap)` 剩余 7 处均为合理手势层：播放器整屏手势（tap 切控制栏+双击+长按倍速+滑动）、播放器面板遮罩（点空白关面板）、播放器调试日志吸收层、漫画阅读器整屏 tap 切工具栏、welfare 线路/选集面板遮罩、FocusableTap 内部自己的 GestureDetector、`player_controls_view` 遮罩注释。
- 纯 `onLongPress/onPan/onDoubleTap` 的 GestureDetector 均保留为触摸手势。

**C. 视觉统一（低优先，可选）**
- 少量 InkWell 仅靠 Material 默认 focusColor（未外包 FocusRing）：`source_discovery_view`（2-4 处）、`vbox_welfare`（2 处）、`welfare_comic_reader` 部分按钮（本轮已补主按钮）、`download_overlay_widgets` 部分行按钮、`vbox_button` 内部、若干 AppBar TextButton（files/pg_auto/auth_center/site_diagnostics/welfare_settings 等）。已可聚焦可操作，只是环不统一。
- `_StillGalleryPage` 的 `Focus(autofocus:true)` 未按 remote 门控（touch 外接键盘才生效，无视觉差异）。
- 播放器 `player_page._PlayerDebugOverlay` 导出按钮已 FocusableTap；`player_page` 自身 2 处 GestureDetector(onTap) 为整屏手势 + 日志吸收（保留）。
- `welfare_spider_main_page`、`push_play_detail_page`、`episode_picker_panel` 各有 1 个滚动差（例如 Sliver/条件分支/嵌套），经审计确认实际可滚（属脚本口径误差），非缺陷。
- `vbox_welfare`（2 个 InkWell）、`vbox_button` 内部 InkWell 未外包环。

**D. 功能缺口（可选做，TV 体验增强）**
- 播放器 `mediaStop` 无真正 stop API（现映射暂停）；`RemoteScope` 的 `onToolsMenu/onPlayPause/onNextEpisode/onPreviousEpisode/onSeek` 回调仅有播放器页注入，首页等按媒体键无操作。
- `_confirmRemoveOne`、设置清缓存、退出登录等少数 AlertDialog 首按钮未显式 autofocus（`RemoteAutoFocus` 已全局兜底首焦）。
- `push_play_page` `_itemCard` 长按删除仍是触摸手势（remote 下整卡 OK 播放，删除需触摸或用其它入口）；`tg_channel_list` 预置频道禁用态不可聚焦（正确）。
- 播放器 `player_progress_bar` 方向键调整依赖 Flutter Slider 的 `IncreaseIntent/DecreaseIntent` 是否触发 `onChangeEnd` —— 代码已改为本地预览 + onChangeEnd 提交，真机需确认（若不触发，可再包 Focus(onKeyEvent) 手动 ±5s 调 `_commit`）。
- `cloud/sort.dart`、`tg_channel_list` 的 `ReorderableListView` 遥控排序为「OK 与下一项交换」（非拖拽），功能可用；触摸拖拽仍保留。
- 音乐播放页/歌词无「上下键调音量」等额外键位（未做需求外扩展）。

**E. 构建侧仍待 Mac 环境**
- iOS 侧更改只涉及 Flutter 代码与 `SystemPlugin.kt`/Manifest；`Build IPA` 已在 `9f95f897` 成功，v3.1664 的 ipa 资产为 `9f95f897` 构建产物（sha256 0fa4de5c…）。
- 真机安装需用户侧完成；本机无 Flutter SDK，全部验证来自 CI（analyze + 测试 + golden + coverage）。

---

## 十八、D 增强功能 + 第二轮 3 子代理终检与修复（2026-12-25 上午）

### 18.1 D 增强功能（已全部实现）

| 项 | 实现 |
|---|---|
| 媒体停止键 `mediaStop` | `player_page._remoteStop()`：暂停 `_player.pause()` + 归零 `_player.seekTo(0)` + 弹幕光标回零 `_danmakuCtrl?.seekTo(0)` + 唤出控制栏；`mediaStop` 在 `_onPlayerKey` 内直接路由到 `_remoteStop()`（不被 `_onPlayerKey` 旧暂停分支截胡）。全局（非播放页）`mediaStop`：音乐在播→`MusicPlayerController.stop()`，否则视频会话→`pause()` |
| 全局媒体键（首页/二级页/弹层） | `app.dart` `MaterialApp.builder` 的全局 `RemoteScope` 注入 `onPlayPause/onNextEpisode/onPreviousEpisode/onStop/onSeek`：优先控音乐队列（`MusicPlayerController.instance`），无音乐时视频 `PlayerController.instance.togglePlay/pause`；快进快退控音乐 position ±10s。`RemoteScope` 改为**按非空回调注册 Shortcuts/Action**（内层未注入的键不再被吞，交由外层全局作用域处理） |
| 少数 AlertDialog 首按钮 | 推送删除确认（`push_play_page._confirmRemoveOne`）、设置清缓存（`settings_page._confirmClearCache`）、退出登录（`profile_page._confirmLogout`）按钮包 `FocusRing` 且「取消」在 remote 下 `autofocus`（try/catch Provider，触摸不自动聚焦） |
| 推送卡删除遥控入口 | 弃用「长按 OK」（自检证实 KeyDown 会先触发 ActivateIntent 播放）→ 改为：**卡片自带独立可聚焦删除 IconButton（remote 下显示，OK 一键删除确认）+ 菜单键 `contextMenu` 也可触发**；`_deleteDialogOpen` 防重入 |
| 进度条 Slider 遥控调节 | `PlayerProgressBar` 的 `Slider` 挂专用 `focusNode` + `HardwareKeyboard.instance.addHandler` 在 Slider 内部 Shortcuts 之前捕获 ←/→（避免 Slider 默认 5% 大步长）→ **±5s 本地预览 + 180ms 防抖提交**；`_pendingSeekMs` 保留到外部 `positionMs` 追上（±1.5s 容差）或 1.5s 超时，消除闪回；左侧时间标签同步显示预览值 |

### 18.2 第二轮 3 个子代理自检（只读）

| 子代理 | 范围 | 关键发现（已全部纳入本轮修复，除下方注明保留项外） |
|---|---|---|
| `audit-final-core` | 公共输入层、app builder、模态桥 | Back 走 `DismissIntent` 被 `ModalRoute` 的 disabled `_DismissModalAction` 截胡；`RemoteAutoFocus` 在 IME 关闭 unfocus 后抢回首项、`rootScope` 候选混入下层路由；app builder `listen:false` 导致 touch→remote 升级后 TenFootScaler 不挂载；RemoteTextField 聚焦自动弹键盘/拼音组词误提交/`_previousFocus` 记到 ScopeNode/跨弹层还原；`promoteToRemote` 篡改 `isTv` 把手机切成横屏；FocusRing foreground `boxShadow` 默认 normal 画整片色雾盖住内容；OK 快捷键默认吃 repeat 长按连开 |
| `audit-final-player` | 播放页/控制栏/进度条/9 面板 | 锁定态 OK 被外层 Focus 拦截 → 遥控永远无法解锁；非路由面板无独立 FocusScope → `autofocus:true` 因 `scope.focusedChild!=null` 被 Flutter 丢弃，焦点留在背后按钮；Slider 内部 Shortcuts 先于外层 onKeyEvent 消费方向键（5% 步长）；唤出控制栏后 `_PlayButton` autofocus 被丢弃；错误遮罩背后控制按钮仍可聚焦；面板 SCSV 无界高度不滚动 |
| `audit-final-pages` | 全部非 player/input 页面与 widgets | 首页 `IndexedStack` 非激活分支未排除焦点（切源/回豆瓣后焦点留在被盖住的隐藏按钮）；推送/直播「长按 OK」首下即触发播放；订阅源删除只支持左滑/触摸长按；漫画 OK 切不动工具栏且隐藏工具栏按钮仍可聚焦；福利桥接页页内面板不隔离背景焦点 |

### 18.3 本轮修复落地（提交 `9b9a3072`，Flutter Check ✅）

**公共层**
- `RemoteScope`：常驻 `Shortcuts + Focus`（首键 promote 当帧即可响应）；Back（goBack/browserBack/escape）在内层 `Focus(onKeyEvent)` 处理并仅 `nav.canPop()` 时消费（根路由返回 ignored 交系统退出）；OK/菜单 `SingleActivator(includeRepeats: false)`；按非空回调注册媒体快捷键。
- `RemoteAutoFocus`：仅当 scope 无具体焦点时介入；若同 scope 上一次焦点是文本输入框（刚关键盘 unfocus）不抢回；优先 `scope.focusedChild` 记忆链；候选必须 `canRequestFocus && !skipTraversal` 且 `ModalRoute.isCurrent` 且不在 `Offstage` 下；不再盲用 `rootScope`。
- `UiFormController` 新增 `modalityOverride` + `setModalityOverride`：`promoteToRemote()` 只改输入模态、**不改 `isTv` 版式**；`HardwareInputDetector` 外层 `Listener(onPointerDown)` 在用户触摸屏幕时把覆盖降回 `InputModality.touch`（并持久化）。
- `RemoteTextField`：焦点不自动弹键盘；select 仅在「非组词（`composing.isValid` false）、单行、非 next/newline」时提交；空文本只确保键盘打开不提交；`next` 走 `nextFocus()`；`_trackPrimary` 只记叶子节点；焦点还原仅允许**同一 FocusScope** 内（防跨弹层穿模）；外层 Focus 常驻（触摸也挂）以消除首键当帧 handler 缺失。多行默认 `TextInputAction.newline`。
- `FocusRing`：foreground `boxShadow` 统一 `BlurStyle.outer`（只外发光不盖内容）；`FocusableTap` `initState` 同步 `_node.hasFocus`。
- `RemoteScrollable` 邻居候选：加 `canRequestFocus && !skipTraversal`、当前 `ModalRoute.isCurrent`、方向匹配的交叉轴重叠条件。
- `TenFootScaler`：系统原缩放 ≥ maxScale 时不压缩。
- `app.dart` builder：改用 `ctx.select` 订阅 modality → 首键升级为 remote 后 `TenFootScaler` 立即挂载。

**播放器**
- 锁定态：OK（非 repeat）直接 `_toggleOrientationLock()` 解锁；方向键唤出锁按钮并聚焦 `lockFocusNode`（`_LockButton` 支持 `focusNode`）。
- 唤出控制栏：`_onPlayerKey` 把 `!_controlsVisible` 提到 `!onRoot` 之前；唤出后 post-frame 显式 `_controls.playFocusNode.requestFocus()`（`PlayerControlsController` 新增 `playFocusNode/lockFocusNode` 并在 dispose 释放）；控制栏可见但焦点在根时按 OK 也聚焦播放键；根 `Focus` `skipTraversal: true`；FF/RW 先 `_showControls()` 再 seek。
- 面板焦点隔离与首焦：新增 `PlayerPanelFocusScope`（独立 `FocusScopeNode` + postFrame 显式 `requestFocus` 到 body 内首个可聚焦项，无 Timer）；包在 `PlayerPanelContainer` body；顶栏/底栏/锁按钮在 `controller.hasAnyPanelOpen` 时 `ExcludeFocus`；body 加 `ConstrainedBox(maxHeight: 0.62*屏高)` 使内部 SCSV 有界可滚。
- 错误态：`PlayerControlsView` 在 `_errorMessage != null` 时 `ExcludeFocus`；`PlayerErrorWithLogsView` 透传 `retryFocusNode` 到重试 `FocusableTap`；错误出现时 post-frame 显式 `requestFocus`。
- 弹幕/字幕弹窗 `RemoteTextField` 传 `restoreFocusOnSubmit: false`（由路由 pop 自然恢复焦点）；调试日志滚动容器加 `takeFocusWhenEmpty: true`。

**页面层**
- 首页 `IndexedStack` 两分支各自 `ExcludeFocus(excluding: !doubanMode / doubanMode)`，`_backToDouban` 后聚焦搜索入口；移除 initState 无条件抢焦（统一走 didChangeDependencies）。
- 推送卡：remote 下独立删除 `IconButton` + 菜单键删除确认；直播 `_ChannelCard` EPG 改菜单键（`contextMenu`）单次触发（避免长按 OK 先弹播放）。
- 订阅源行在 remote 下增加行尾删除 `IconButton`（原左滑/长按保留）；设置「显示模式」`SimpleDialogOption` 包 `FocusRing`。
- 漫画阅读器：焦点在阅读区时按 OK 切换工具栏；隐藏工具栏外层加 `ExcludeFocus`。
- 福利桥接页：面板/解析浮层打开时 `_body` `ExcludeFocus`（背景不可聚焦）；福利排序卡外层加 `ValueKey(platform.platformKey)`（焦点跟卡移动）。
- TG 频道行：非编辑态 OK 进入编辑模式，编辑态 OK 与下一项交换（不再一按就改顺序）。

**CI 轨迹**：`f378dacf`（5 个 analyzer 小问题）→ `0aef76f3`（analyze 0 issue，18 个测试失败：`PlayerPanelFocusScope` 300ms `Future.delayed` Timer 在 fake_async 未取消 + 剧照全屏 Focus autofocus 改动）→ `0e197cdf`（修 Timer 与剧照，detail 未用 import）→ **`9b9a3072` ✅ Flutter Check success（analyze 0 issue，全量测试通过）**。

### 18.4 仍保留/未做（低优先或需真机）

- 真机 KKTV G-10 验收（本机无 Flutter SDK）：首键升级与触摸降级、输入法组词 OK 行为、Back 在首页根路由由系统退出、菜单键 `contextMenu`（部分精简红外遥控器无独立菜单键 → 删除/EPG 已提供屏幕可聚焦替代：推送有独立删除 IconButton；直播 EPG 目前靠菜单键，若遥控器无菜单键需另加屏幕入口）。
- `RemoteScope` 媒体键优先级：全局非播放页在「视频会话存在但音乐队列残留 `currentSong != null`」时仍优先控音乐（播放页内不受影响）。
- 面板内 `SwitchListTile`/小 `Switch`（弹幕开关、片头片尾开关等）未逐个包 FocusRing（`PlayerPanelFocusScope` 已保证能聚焦）；`CastDeviceSheet` 设备列表未包 `RemoteScrollable`、按钮未统一包环。
- 播放器 `_openOnly` 两次 notify 与 PopScope 跨帧窗口（体验微瑕）；面板关闭后焦点统一回根节点而非触发它的按钮。
- `TenFootScaler` 用线性 TextScaler 覆盖系统非线性曲线（大小限制已保留原放大）；系统 `uiMode` 运行中热切换未自动重跑 `resolveWithBridge`（首键兜底可升级）。
- `CloudDriveSortStore.move` 对 Node 派生盘的既有重排逻辑（非遥控改动引入）、观看历史单条删除（`Dismissible` 左滑，保留「清空」按钮）、福利解析中 Back 直接退出页（不单独取消解析）。

### 18.5 编译与发布结果（核对）

- `9b9a3072`：Flutter Check ✅ success（analyze 0 issue、全量测试通过）+ Build IPA ✅ success（03:56 UTC）。
- **`v3.1665`（`vbox-Ai/app`）已发布**（2026-12-25 11:49 北京时间）：其中 `vbox-arm64.apk` 163.8MB（sha256 `aeccefc00eca…`）、`vbox-v7a.apk` 148.6MB（sha256 `eab1dd442580…`）正是 `9b9a3072`（含 D 增强 + 全部终检修复）编译产物，可直接装 KKTV；`vbox.ipa`（`03:19:43`）对应 `0aef76f3` 那轮 IPA（该轮与终检差异见上方修复，Android 包不受影响）。后续 `b4d5f893`（仅 auto bump 3.1666，Dart 代码与 `9b9a3072` 完全一致）的 Release Assets run `51720604621` 已构建成功 Android APK，待 Windows/macOS 齐后自动挂载并发布 tag。


### 18.6 更新下载链 P0 优化（2026-12-26，自更新速度/卡 0% 修复）

#### 18.6.1 现状实测（只读）

- 代理实测（目标 `vbox.ipa` v3.1666，93,892,649 字节）：
  - `ghfast.top`：DNS NXDOMAIN（不可用）；`ghproxy.link`：返回 HTML 网页；`ghproxy.cn`：HTML；
  - `gh-proxy.com`：有时 206 快至 ~1.8MB/s，有时 429 限流，有时掉到 30KB/s；
  - `gh-proxy.org`：稳定 206、支持 Range（0.38–0.88MB/s，节点 FRA）；
  - `ghproxy.net`：206 真包但 20–40KB/s（慢备胎）；直连 github.com 约 20KB/s 且常超时。
- 版本检查 API（api.github.com/repos…releases?per_page=1）正常；gh-proxy.com / gh-proxy.org 也能代理该 API（0.75–1.0s 返回 JSON）。

#### 18.6.2 两端整改（P0，纯代码不改自建源）

- 候选池：`gh-proxy.com` → `gh-proxy.org` → `ghproxy.net`（慢备胎）→ 直连；剔除 `ghfast.top` 与 `ghproxy.link`。
- Flutter（`lib/platform/update/updater.dart` + `update_sheet.dart` + 单测）：
  - 生产默认开启并发 64KB 首块竞速（前两主代理 + 直连），会话记忆最快源；
  - 429/403 限流源冷却 10 分钟；
  - `.part` 文件名带版本号（清旧版残留防串包），真 Range 续传：206 追加 / 200 重写；
  - 响应体流加 15s 无数据看门狗超时（治回响应头后挂死导致的永久 0%）；
  - `text/html` Content-Type 与 HTML 标签提前判假包；SHA-256 对比 GitHub `digest`；
  - 版本检查 API 直连失败回退 `gh-proxy.com`/`gh-proxy.org` 拉 JSON；
  - 进度条下显示 `已下载 x / y MB`、`实时速度`、`源名/切换提示`；
  - 新增 6 个单测（候选池、429 跳源、HTML 拒包、跨版本 `.part` 清理、挂流看门狗超时、竞速开启）。
- iOS 原生（`vbox/Services/UpdateManager.swift` + `UpdateSheet.swift`）：
  - 同池、同记忆源；版本检查 API 直连失败回退加速代理；
  - 流式落盘改 `URLSessionDownloadDelegate/downloadTask` API（沿用旧版已编译通过的 API 写法）：
    `.part` 带版本号、Range 续传、206 追加 / 200 重写；
  - 响应在 `didWriteData` 阶段校验：非 200/206、`text/html` 直接 reject 切源（不再把 429 文本当 IPA）；
  - `timeoutIntervalForResource` 120s → 3600s；慢速阈值 10KB/s 持续 12s 切源；
  - 下完用 `SHA256.hash(data:)` 对比 `digest`，不符删包换源；
  - `downloadSpeedText` / `downloadSizeText` / `downloadSourceLabel` / `downloadStatusHint` 并在 `UpdateSheet` 展示。
- 提交链：`7e6b399c`（P0 五文件）→ `83ae0964`（修 Flutter analyze 6 处告警）→ `6d0a97cfc9`（Swift async 修正）→ `06124e3325`（iOS Swift 改用已验证 API 重写）。
- 期间 GitLab Actions 于 05:02–05:42 UTC 被账号邮箱验证拦截（`startup_failure`，横幅：Please verify your email address to run GitHub Actions workflows）；验证解除后 05:42 UTC 起 Build IPA 正常起跑。


### 18.7 自定义切片源并入切换源列表（2026-12-27，两端）

#### 18.7.1 原因

- 设置页「管理自定义切片源」（切片资源管理 `FallbackConfigView` / `FallbackSliceSourcePage`）保存的条目落在契约键 `custom_fallback_sites`（`SpiderManager.customFallbackSites` / Flutter `SourceGovernanceStore.customFallbackSites`），**重启后能恢复、搜索链路能搜到**；
- 但两端「切换源」列表构建器从未读取这份配置：
  - iOS `SpiderManager.fetchAllSourceDisplayItems()` / `buildSourceDisplayItemsOffMain()` 只组 4 段（网盘 / API / JS·音乐蜘蛛 / 站源），没有自定义切片源；`HomeView.allSources` 取自这两个函数，且不监听源变化，仅在 `sourceListReady` 变化时刷新；
  - Flutter `ContentBrowseUseCases._unifiedSites()` 只组 `container.sites + container.cloudSites`，`_resolve()` 也不认 `fallback_<host>` 合成 key；`VboxHomePage._cachedSites` 是静态缓存且只在 `_sites.isEmpty` 时加载，未监听 `SourceGovernanceStore`；
- 结果：添加自定义切片源后切换源列表（含重启）不显示，但搜索能搜到（搜索独立走 `allFallbackSites` / `searchFallback`）。

#### 18.7.2 修复（提交 `7dd24c530e`，9 个文件）

**iOS（`vbox/Services/SpiderManager.swift`、`vbox/Views/MainViews.swift`）**
- 新增 `customFallbackDisplayItems()`：受 `fallbackEnabled` 开关门控 + 远程禁用 host 门控；`id = "fallback_<host>"`（`URL(string: api)?.host`），`name` 用用户起的名字，`category = .api`，`api` 为原地址；按 id/api 去重；参考 `extractReferer(from:)` 补 referer；
- 同步版 `fetchAllSourceDisplayItems()` 与异步版 `buildSourceDisplayItemsOffMain(... customFallbackItems:)`（调用方在 MainActor 先生成快照传入，避免非隔离闭包访问属性）都追加这批条目（同样按 id/api 去重）；
- `nativeDetail(ids:name:)` 候选站点尾部追加 `allFallbackSites`（key `fallback_<host>`, type 1），保证切到自定义源后详情/播放能解析；
- `saveCustomFallbackSites()` 末尾 `invalidateSourceDisplayCache()`；`fallbackEnabled.didSet` 追加缓存失效 + 发 `.spiderSitesDidUpdate` 通知；
- `HomeView` 加 `.onReceive(.spiderSitesDidUpdate)` → 重拉 `fetchAllSourceDisplayItemsAsync` → `updateAllSources`，并在当前选中源已被删/隐藏时把 `selectedSource = nil`（回豆瓣）；`.onChange(of: showSourcePicker)` 打开浮层时再刷新一次。

**Flutter（`lib/domain/usecases/content_browse_usecases.dart`、`lib/app.dart`、`home_page.dart`、`source_governance_usecases.dart`、`search_page.dart`；测试 2 个）**
- `ContentBrowseUseCases` 新增可选构造参数 `customFallbackSites: List<FallbackSite> Function()?`（默认 null，旧测试零改动）；新增 `_customFallbackSiteConfigs()`：校验有效、`key = SourceGovernanceUseCases.fallbackKeyFor(api)`（`fallback_<host>`）、`type: 1`、`searchable: 1`、按 key/api 去重；
- `_unifiedSites()` 末尾追加（按 key/同 api 去重，`categoryLabel` 自动归「API」分组）；`_resolve()` 在 allSources/网盘之后按同规则合成 `SiteConfig(type:1)`，选中后 `homeContent/categoryContent` 可解析；
- `app.dart` 装配注入：`customFallbackSites: () => SourceGovernanceStore.instance.fallbackEnabled ? SourceGovernanceStore.instance.customFallbackSites : const <FallbackSite>[]`；
- `home_page.dart`：`initState` 监听 `SourceGovernanceStore.instance`，`_onGovernanceChanged` 清 `_cachedSites` 并重拉；`dispose` 移除监听；`_loadSites()` 后若当前 `_siteKey` 不在新列表则回豆瓣（`_siteKey = null`）；`_switchSource()` 每次打开浮层前强制 `_cachedSites = null; await _loadSites();`；
- `searchFallback` 新增 `excludeKeys: Set<String>`（默认空）；`search_page._collectExtraSources` 接收 `sites` 参数并排除 key 以 `fallback_` 开头、已并入逐源 `searchContent` 的源，避免同一自定义源一轮搜索被请求两次；
- 新增单测（`content_browse_usecases_test.dart`）：自定义切片源并入 `listSites`（key/name/type/categoryLabel/api）、同 api 已在 allSources 或地址为空时不重复、`homeContent('fallback_caiji.nuue.vip')` 走 CMS 成功；（`source_governance_usecases_test.dart`）`excludeKeys` 命中排除不再请求、全部排除零请求。

#### 18.7.3 编译与发布

- `7dd24c530e`：Flutter Check ✅ success（17:20，含新增单测）+ Build IPA ✅ success（17:43，draft `v3.1669`）+ Build Release Assets ✅ success（17:59，五端齐整正式发布）。
- **`v3.1669`** 正式版（`vbox-Ai/app`，2026-12-27 17:58:36 北京时间）：`vbox.ipa` 89.6MB sha256 `4e3e2de5…`、`vbox-v7a.apk` 148.6MB `d9ab8be5…`、`vbox-arm64.apk` 163.8MB `58794a01…`、`vbox-setup.exe` 261.1MB `f8110aa8…`、`vbox.dmg` 158.4MB `25196f0b…`。
- 已知边界：同 host 不同路径的自定义源会因 `fallback_<host>` key 相同被去重为一条（沿用现有搜索合成 key 口径）；`SourceDiscoveryView` 页自身的 `allSources` 仍只在空时加载一次（首页切换源浮层走 `HomeView.allSources` 已实时刷新）。


### 18.8 自更新下载方案 A：自适应选源（2026-12-27，Flutter + iOS 两端）

#### 18.8.1 动机

- 旧 iOS `UpdateManager` / Flutter `Updater` 下载链的已知短板：
  - 候选顺序固定 `gh-proxy.com` 打头（iOS `sessionPreferredHost` 仅进程内记忆，冷启动即重置）；
  - 慢速切源阈值 10KB/s 持续 12s 过低过慢，代理「前期快、中段被限速」时不会换源；
  - iOS `for try await byte in bytes` 在代理回响应头后挂死（零字节）时无看门狗；Flutter 已有 15s 无数据超时但重试逻辑分散；
  - 切换没有滞回，可能两个源来回摇摆。
- 故实施**方案 A：自适应选源**（不做方案 B 多源并发分片，不改 UI 公共接口）。

#### 18.8.2 统一口径（两端一致）

| 项 | 值 |
|---|---|
| 慢速绝对底线 | 30 KB/s（`30720` B/s） |
| 慢速持续触发探测 | 4 s（`slowTolerance`） |
| 切换后最短保持（防抖） | 6 s（`minSwitchHold`，按每次尝试开始计时） |
| 挑战者优势倍数（滞回） | ≥ 1.3× 当前 EWMA 速度才切；若当前低于底线则更快即可切 |
| 速度采样 | 每 1 s 滑动窗口 + EWMA（0.7/0.3） |
| 段边界（epoch） | 每新下 6 MB 重新评估（`epochBytes`），且要求本次尝试已跑 ≥6 s、距上次探测 ≥ 5 s |
| 挑战者探测 | 对当前偏移发 `Range: bytes=<offset>-<offset+256KB-1>`，**只认 206** 且非 HTML，≤900 ms 窗口估吞吐，总超时 3 s，并发探其余候选 |
| 跨启动源口碑 | JSON 落盘 `source_stats.json`（`bps`/`updated_at`/`cooldown_until`/`fails`；key=代理前缀或 `direct`），不碰 UserDefaults / PrefsManager 契约键；429/403 冷却 10 分钟随口碑落盘 |
| 切换方式 | 挑战者排最前、原源留队尾兜底；`.part` + `Range` 续传，进度不回退 |

#### 18.8.3 Flutter 端（`lib/platform/update/updater.dart`、`test/platform/update/updater_test.dart`）

- 新增内部类 `_SwitchSource(url)`、`_SourceStat`；新增可注入构造参数 `minSpeedBps`/`slowTolerance`/`minSwitchHold`/`challengerAdvantage`/`speedSampleInterval`/`epochBytes`（旧测试零改动兼容）；删除旧常量 `minSpeedBps=10240`、`slowTolerance=12s`；头部文档注释重写。
- `download()`：`await _loadSourceStats()` → `_orderedCandidates`（冷却过滤 + EWMA 降序 + 会话源 ×1.15 + 直连垫底）→ 可选 `_raceCandidates` 首块竞速 → `while (candidates.isNotEmpty)` 逐源尝试；成功做 SHA-256 校验、`_recordSuccess`、`_rememberPreferredProxy`、`await _saveSourceStats()`；`on _SwitchSource` 把挑战者排最前、原源排尾；全败保存口碑并报错。
- `_downloadTo(...)` 重写：`_client.send(req).timeout(20s)`；429/403 `_markCooldown`；非法状态码/HTML 判失败；`StreamIterator.moveNext().timeout` 零字节看门狗；≤150 ms 节流 `_emit`；每采样间隔算 `speedBps`/EWMA；`tooSlow || epochDone` 且满足 hold/probe 间隔 → `_pickChallenger` → 有更优 `throw _SwitchSource(better)`；响应提前结束判失败切源续传。
- 新增 `_probeChallenger(url, offset)`（只收 206、非 HTML、256 KB/900 ms，`StreamIterator.cancel()` 收尾）与 `_pickChallenger(...)`（并发 `Future.wait`，滞回判定）。
- 新增单测组 `方案 A：下载中探测挑战者 + 滞回切换 + 源口碑持久化`（3 例）：① 冷启动按 `source_stats.json` 高 EWMA 源优先；② 当前源慢、挑战者 206 更快 → 断点切换（验证 Range 偏移 > 0、最终文件字节一致、SHA-256 通过）；③ 挑战者忽略 Range 回 200 → 不切换，原源下完。

#### 18.8.4 iOS 端（`vbox/Services/UpdateManager.swift`）

- 顶层新增 `UpdateSourceStat: Codable`、`UpdateSwitchSourceError`、`UpdateIdleBox`（`@unchecked Sendable` 看门狗共享状态）。
- `@MainActor class UpdateManager` 内新增常量（`minSpeedFloor`/`slowTolerance`/`minSwitchHold`/`challengerAdvantage`/`epochBytes`/`probeWindowBytes`/`probeTimeout`/`idleWatchdog=8s`/`rateLimitCooldownSeconds=600`）、`sourceStats` 与 `cooldownUntil`、`loadUpdateSourceStats()`/`saveUpdateSourceStats()`（JSON 落 `temporaryDirectory/source_stats.json`）、`recordSuccess`/`recordFailure`/`markCooldown`、`nonisolated static probeChallengerSpeed(url:offset:)`、`pickChallenger(challengers:offset:currentBps:)`。
- `buildCandidateURLs(githubURLString:)`：过滤冷却代理（全冷却则退回完整池）→ 按口碑 EWMA 降序（同分保持默认顺序，会话源 ×1.15）→ 直连垫底。
- `streamDownload(from:to:resumeeOffset:challengers:)` 重写：429/403 `markCooldown`；HTML/非 200/206 判失败；解析总量；仅 206 追加；每 0.25 s 更新进度；每 1 s 算速度/EWMA；`tooSlow || epochDone` 且满足 hold/probe 间隔 → `pickChallenger` 命中则 `throw UpdateSwitchSourceError(url:)`；**新增 8 s 零字节看门狗**（后台 Task 每 0.5 s 检查 `lastByteAt`，超时 `bytes.task.cancel()` 并转成 `-408` 错误）；响应提前结束抛 `-406` 切源续传；catch 里缓冲落盘、close 不变。
- `performDownload(from:)` 重写：`loadUpdateSourceStats()` → `var remaining = buildCandidateURLs(...)` → `while !remaining.isEmpty` 逐源尝试；成功：SHA-256 校验 → 移到正式文件 → `sessionPreferredHost` 记忆 → `recordSuccess(bps=本次新增字节/本次耗时)` → `saveUpdateSourceStats()`；`catch let switchErr as UpdateSwitchSourceError`：挑战者插队首、原源入队尾；其余失败记录 `recordFailure` 并继续；全败保留 `.part` 与原报错文案 `"所有下载源均失败，请检查网络"`。
- `vbox/Views/UpdateSheet.swift` 只读 `downloadSourceLabel`/`downloadStatusHint`/`downloadSpeedText` 等，无需改动。

#### 18.8.5 提交与发布

- `28803eb23c`：方案 A 主体（3 文件）→ Flutter Check 失败（4 条 info：`await_only_futures` ×2、`prefer_const_declarations`、`unnecessary_brace_in_string_interps`）。
- `70e3959863`：修上述 4 条 → **Flutter Check ✅ success**（19:56，含新增 3 个单测）；Build IPA 随后失败（`UpdateManager.swift:748 error: expansion of macro 'error' requires leading '#'`，`catch is UpdateSwitchSourceError` 分支内 `(error as? ...)` 中 `error` 被 Swift 5.9+ 宏当宏名解析）。
- `2a8ed74fcd`：改为 `catch let switchErr as UpdateSwitchSourceError` → Build IPA ✅ success（20:40，draft `v3.1671`）→ Build Release Assets 经 2 次 runner 容量 rerun 后成功。
- **`v3.1671`** 正式版（`vbox-Ai/app`，2026-12-27 21:20:06 北京时间），五端 sha256：
  - `vbox.ipa` 89.6MB `6879d06d0fa2740c633f0ea99c75de0078eaa5974d123a72f3089c08d78f7fdd`
  - `vbox-arm64.apk` 163.8MB `7414cd1bf122ebcd12022a65f1ebb93ae4dea4314f7f74710b139f86a8c33d29`
  - `vbox-v7a.apk` 148.6MB `875bee93b0baddeb780e3321e63a9f18461c0e249b205bb463656bab6d62079b`
  - `vbox-setup.exe` 261.1MB `e8992d3e476096ab2a2638fdfd39cac27084a9a05948b816c32e4382b4ed1d2d`
  - `vbox.dmg` 157.6MB `812961bc7daab0fe41df30f3b9e433154682bebc16d6cd5128fd2929dbb66fbf`
- 已知边界：本机无 Dart/Swift 工具链，编译与单测全部由 GitHub Actions 验证；断点切换/零字节看门狗靠单测与逻辑审查覆盖，未做真机实测；挑战者探测为 256 KB 小窗估算，极慢链路上 900 ms 窗口可能样本不足（返回 nil 视为不可用，不切换）。

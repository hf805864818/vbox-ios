/// 输入适配 · 遥控滚动容器（P0 · RemoteScrollable）。
///
/// 规格：`docs/Flutter_TV遥控全量覆盖与输入修复开发方案_v1.1.md` §四 P0-4 / §七。
///
/// 问题：Flutter 的 `ListView / GridView / PageView` 默认**不响应遥控方向键**，
/// 首屏焦点停在顶部时按 ↓ 焦点无邻居可去 → 用户感知“按键没反应”。
///
/// 方案：包在滚动容器外，仅 `InputModality.remote` 下在 `onKeyEvent`（焦点键事件
/// 冒泡到本层时）先**探测同方向是否仍有可移动的焦点邻居**：
///   - 有邻居 → `ignored`，交给框架 `DirectionalFocusIntent` 正常移动焦点；
///   - 无邻居 → 向左/右/上/下滚动当前可滚动容器一屏（`PageView` 翻一页），
///     消费事件（避免“按键没反应”）。
///
/// 触摸/鼠标键盘模态下直接返回 child（零包裹）。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../ui_mode/ui_mode.dart';

/// 遥控滚动容器：给 `ListView/GridView/PageView` 补方向键滚动。
class RemoteScrollable extends StatelessWidget {
  /// 构造。
  const RemoteScrollable({
    super.key,
    required this.child,
    this.axis = Axis.vertical,
    this.controller,
    this.pageController,
    this.enabled = true,
    this.takeFocusWhenEmpty = false,
  });

  /// 子项（通常是 ListView / GridView / SingleChildScrollView / PageView）。
  final Widget child;

  /// 滚动方向：垂直列表用 [Axis.vertical]；横向行/PageView 用 [Axis.horizontal]。
  final Axis axis;

  /// 外部控制器（可选；不传时按 `primaryFocus` 最近的 `Scrollable` 查找）。
  final ScrollController? controller;

  /// `PageView` 专用控制器（可选；传了则无邻居时左右键翻页走 `animateToPage`）。
  final PageController? pageController;

  /// 是否启用。
  final bool enabled;

  /// 子树内没有任何可聚焦节点时（漫画阅读器等纯展示列表），是否让本容器
  /// 自己成为焦点停靠点（否则焦点进不了子树 → 方向键无法滚动）。
  final bool takeFocusWhenEmpty;

  @override
  Widget build(BuildContext context) {
    bool remote;
    try {
      remote = context.select<UiFormController, bool>(
        (UiFormController c) => c.modality == InputModality.remote,
      );
    } catch (_) {
      // 测试宿主未注入 UiFormController → 退化为原样（触摸路径）。
      remote = false;
    }
    if (!remote || !enabled) return child;

    return Focus(
      canRequestFocus: takeFocusWhenEmpty,
      autofocus: takeFocusWhenEmpty,
      skipTraversal: !takeFocusWhenEmpty,
      onKeyEvent: (FocusNode node, KeyEvent event) => _handleKey(context, event),
      child: child,
    );
  }

  KeyEventResult _handleKey(BuildContext context, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final LogicalKeyboardKey key = event.logicalKey;
    final bool down = key == LogicalKeyboardKey.arrowDown;
    final bool up = key == LogicalKeyboardKey.arrowUp;
    final bool right = key == LogicalKeyboardKey.arrowRight;
    final bool left = key == LogicalKeyboardKey.arrowLeft;
    if (!down && !up && !right && !left) return KeyEventResult.ignored;

    // 只有焦点在本容器子树内才处理（避免越权处理其他区域的按键）。
    final FocusNode? focused = FocusManager.instance.primaryFocus;
    final BuildContext? focusCtx = focused?.context;
    if (focused == null || focusCtx == null) return KeyEventResult.ignored;
    if (!_isAncestorContext(context, focusCtx)) return KeyEventResult.ignored;

    // 文本输入中（焦点在 EditableText）：方向键留给光标移动，不滚动。
    if (_isEditingText(focusCtx)) return KeyEventResult.ignored;

    // 方向轴与本容器不匹配 → 交给外层（父滚动容器/焦点系统）。
    if (axis == Axis.horizontal && !(right || left)) {
      return KeyEventResult.ignored;
    }
    if (axis == Axis.vertical && !(down || up)) {
      return KeyEventResult.ignored;
    }

    // 先定位本容器的 ScrollPosition（优先 controller，其次自身子树内的 Scrollable，
    // 不能用 Scrollable.maybeOf(focusCtx)——会拿到内层横向行的 position）。
    ScrollPosition? pos;
    if (controller != null && controller!.hasClients) {
      pos = controller!.positions.isEmpty ? null : controller!.positions.first;
    }
    pos ??= _firstPositionInSubtree(context) ??
        Scrollable.maybeOf(focusCtx)?.position;
    if (pos == null) return KeyEventResult.ignored;

    // 几何邻居探测：在当前焦点所在的最近的 FocusTraversalGroup scope 里找
    // “焦点矩形在该方向上仍有候选可聚焦节点”的邻居。若存在 → 交给框架移动焦点。
    if (_hasNeighborInDirection(
      focusCtx,
      focused,
      down,
      up,
      right,
      left,
      pos,
    )) {
      return KeyEventResult.ignored;
    }

    // 无邻居：滚动（PageView 翻页 / Scrollable 一屏）。
    if (axis == Axis.horizontal && (right || left)) {
      final PageController? pc = pageController ?? _findPageController(focusCtx);
      if (pc != null && pc.hasClients) {
        final int page = (pc.page ?? 0).round();
        final int target = right ? page + 1 : page - 1;
        final double maxPageD =
            (pc.position.maxScrollExtent / (pc.position.viewportDimension == 0
                    ? 1
                    : pc.position.viewportDimension))
                .roundToDouble();
        if (target < 0 || target > maxPageD) return KeyEventResult.handled;
        pc.animateToPage(
          target,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
        return KeyEventResult.handled;
      }
    }

    final double step = pos.viewportDimension * 0.6;
    final double delta = (down || right) ? step : -step;
    final double target =
        (pos.pixels + delta).clamp(pos.minScrollExtent, pos.maxScrollExtent);
    if ((target - pos.pixels).abs() < 0.5) return KeyEventResult.ignored;
    pos.animateTo(
      target,
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOut,
    );
    return KeyEventResult.handled;
  }

  /// 焦点是否在文本输入控件上（EditableText / TextField 内部节点）。
  static bool _isEditingText(BuildContext focusCtx) {
    final Widget w = focusCtx.widget;
    if (w is EditableText) return true;
    bool editing = false;
    focusCtx.visitAncestorElements((Element element) {
      final Widget ew = element.widget;
      if (ew is EditableText || ew is TextField) {
        editing = true;
        return false;
      }
      return true;
    });
    return editing;
  }

  /// 在子树中找第一个 Scrollable 的 position（本 RemoteScrollable 包着的滚动容器）。
  static ScrollPosition? _firstPositionInSubtree(BuildContext context) {
    ScrollPosition? found;
    void visit(Element element) {
      if (found != null) return;
      final Widget w = element.widget;
      if (w is Scrollable) {
        final State st = (element as StatefulElement).state;
        if (st is ScrollableState && st.position.hasViewportDimension) {
          found = st.position;
          return;
        }
      }
      element.visitChildren(visit);
    }

    final Element? el = context as Element?;
    el?.visitChildren(visit);
    return found;
  }

  /// 几何邻居探测：遍历最近的 FocusScope 下所有可聚焦节点，若有任何节点位于
  /// 当前方向上（例如向下：top >= 当前 bottom - 1，且水平有重叠/任意），认为
  /// 框架还能移动焦点 → 不滚动。找不到 scope 或无候选时返回 false（滚动兜底）。
  static bool _hasNeighborInDirection(
    BuildContext focusCtx,
    FocusNode focused,
    bool down,
    bool up,
    bool right,
    bool left,
    ScrollPosition pos,
  ) {
    final FocusScopeNode? scope = focused.nearestScope;
    if (scope == null) return false;
    // 视口矩形：只有落在视口内的候选才算“可到达的邻居”。ListView 的 cacheExtent
    // 会构建视口外的项，它们虽在焦点树里却不可见——若把它们当邻居，框架会把焦点
    // 移到屏外且列表永不滚动。
    Rect? viewport;
    final ScrollContext sc = pos.context;
    if (sc is ScrollableState) {
      final RenderObject? vro = sc.context.findRenderObject();
      if (vro is RenderBox && vro.hasSize && vro.attached) {
        viewport = vro.localToGlobal(Offset.zero) & vro.size;
      }
    }
    final RenderObject? focusedRo = focused.context?.findRenderObject();
    if (focusedRo is! RenderBox || !focusedRo.hasSize) return false;
    final Offset origin = focusedRo.localToGlobal(Offset.zero);
    final Rect cur = origin & focusedRo.size;

    bool candidate(FocusNode n) {
      if (n == focused) return false;
      if (!n.canRequestFocus || n.skipTraversal) return false;
      if (n.context == null || !n.context!.mounted) return false;
      final ModalRoute<dynamic>? route = ModalRoute.of(n.context!);
      if (route != null && !route.isCurrent) return false;
      final RenderObject? ro = n.context!.findRenderObject();
      if (ro is! RenderBox || !ro.hasSize || !ro.attached) return false;
      final Offset o = ro.localToGlobal(Offset.zero);
      final Rect r = o & ro.size;
      if (r.width < 1 || r.height < 1) return false;
      // 视口外的节点不算（焦点不能移到看不见的位置）。
      if (viewport != null && !viewport.overlaps(r)) return false;
      // 方向匹配且交叉轴有重叠（避免把隔壁列/隔壁行误判为同方向邻居）。
      final bool vOverlap = r.right > cur.left + 4 && r.left < cur.right - 4;
      final bool hOverlap = r.bottom > cur.top + 4 && r.top < cur.bottom - 4;
      if (down) return vOverlap && r.top >= cur.bottom - 2;
      if (up) return vOverlap && r.bottom <= cur.top + 2;
      if (right) return hOverlap && r.left >= cur.right - 2;
      if (left) return hOverlap && r.right <= cur.left + 2;
      return false;
    }

    bool found = false;
    void walk(FocusNode n) {
      if (found) return;
      if (candidate(n)) {
        found = true;
        return;
      }
      for (final FocusNode c in n.children) {
        walk(c);
      }
    }

    walk(scope);
    return found;
  }

  /// [candidate] 是否是 [ancestor] 的后代 Element。
  static bool _isAncestorContext(BuildContext ancestor, BuildContext candidate) {
    if (identical(ancestor, candidate)) return true;
    bool found = false;
    candidate.visitAncestorElements((Element element) {
      if (identical(element, ancestor)) {
        found = true;
        return false;
      }
      return true;
    });
    return found;
  }

  static PageController? _findPageController(BuildContext context) {
    PageController? found;
    context.visitAncestorElements((Element element) {
      final Widget w = element.widget;
      if (w is PageView) {
        found = w.controller;
        return false;
      }
      return true;
    });
    return found;
  }
}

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
      canRequestFocus: false,
      skipTraversal: true,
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

    // 探测：同方向是否仍有可聚焦邻居 → 有则交给框架移动焦点。
    final TraversalDirection direction = down
        ? TraversalDirection.down
        : up
            ? TraversalDirection.up
            : right
                ? TraversalDirection.right
                : TraversalDirection.left;
    try {
      final FocusTraversalPolicy policy = FocusTraversalGroup.of(focusCtx);
      final FocusNode? next = policy.findFirstFocusInDirection(
        focused,
        direction,
      );
      if (next != null && next != focused) {
        return KeyEventResult.ignored;
      }
    } catch (_) {
      // 无 TraversalGroup（测试）→ 继续按滚动处理。
    }

    // 无邻居：滚动（PageView 翻页 / Scrollable 一屏）。
    if (axis == Axis.horizontal && (right || left)) {
      final PageController? pc = pageController ?? _findPageController(focusCtx);
      if (pc != null && pc.hasClients) {
        final int page = (pc.page ?? 0).round();
        final int target = right ? page + 1 : page - 1;
        // 计算总页数：maxScrollExtent / viewportDimension（页数-1）。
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

    ScrollPosition? pos;
    if (controller != null && controller!.hasClients) {
      pos = controller!.positions.isEmpty ? null : controller!.positions.first;
    }
    pos ??= Scrollable.maybeOf(focusCtx)?.position;
    if (pos == null) return KeyEventResult.ignored;

    final bool horizontal =
        axis == Axis.horizontal || pos.axis == Axis.horizontal;
    if (horizontal && !(right || left)) return KeyEventResult.ignored;
    if (!horizontal && !(down || up)) return KeyEventResult.ignored;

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

/// 输入适配 · 焦点环（批次 A · A-09）。
///
/// 规格：`docs/UI对齐基准_v1.0.md` #08（TV 焦点态：**主色描边 + 放大 + 阴影**）与
/// `docs/Flutter_TV遥控全量覆盖与输入修复开发方案_v1.1.md` §三·五。
///
/// 原则：**只加反馈层，不改版式** —— 放大用 `AnimatedScale`（变换，不占布局），
/// 描边画在子项边界内，不改变子项尺寸。
///
/// 两种用法：
///   1. 传 [focusNode]：自身创建可聚焦 `Focus`，调用方把同一 node 交给子项或
///      直接 `node.requestFocus()`（旧用法，测试兼容）；
///   2. 不传 [focusNode]：用 `Focus(canRequestFocus: false)` 监听**子树**焦点
///      （`InkWell` / `IconButton` / `FocusableTap` 获得焦点时 `hasFocus` 为真），
///      不新增焦点停靠点 —— 推荐给 `InkWell` 类组件包环。
///
/// 门控：仅 `InputModality.remote`（遥控）下显示焦点环；触摸 / 鼠标键盘不显示。
library;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../theme/tokens/radii.dart';
import '../../theme/tokens/shadows.dart';
import '../../ui_mode/ui_mode.dart';
import 'tv_focus_style.dart';

/// 可见焦点环（包裹任意可聚焦子项）。
class FocusRing extends StatefulWidget {
  /// 构造。
  const FocusRing({
    super.key,
    required this.child,
    this.focusNode,
    this.radius,
    this.strokeWidth = TvFocusStyle.stroke,
    this.scaleOnFocus = TvFocusStyle.scale,
    this.strongShadow = false,
    this.enabled = true,
  });

  /// 子项（自身可聚焦，或由 [focusNode] 自身提供焦点）。
  final Widget child;

  /// 外部焦点节点；传入时走既有语义，不传时监听子树焦点。
  final FocusNode? focusNode;

  /// 环圆角（缺省取卡片档位）。
  final BorderRadius? radius;

  /// 环描边宽度（缺省 3.0）。
  final double strokeWidth;

  /// 聚焦放大系数（TV 焦点态「放大」）。
  final double scaleOnFocus;

  /// 是否用更强的阴影（海报卡 / Banner 等大元素）。
  final bool strongShadow;

  /// 是否启用（false 时永不显示环）。
  final bool enabled;

  /// 焦点环出现动画时长。
  static const Duration duration = TvFocusStyle.duration;

  @override
  State<FocusRing> createState() => _FocusRingState();
}

class _FocusRingState extends State<FocusRing> {
  FocusNode? _ownNode;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    if (widget.focusNode != null) {
      _focused = widget.focusNode!.hasFocus;
    }
  }

  void _sync(bool has) {
    if (!mounted || has == _focused) return;
    setState(() => _focused = has);
  }

  @override
  void dispose() {
    _ownNode?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    // 遥控模态才显示焦点环（§3.4：D-pad 反馈层）。
    // 宿主未注入 UiFormController（独立组件测试/局部预览）时退化为 touch 语义，
    // 与 RemoteScrollable / RemoteTextField 的兜底一致，避免 ProviderNotFoundException。
    bool remote;
    try {
      remote = context.select<UiFormController, bool>(
        (UiFormController c) => c.modality == InputModality.remote,
      );
    } catch (_) {
      remote = false;
    }
    final bool show = remote && widget.enabled && _focused;

    // 描边画在 foreground（覆盖在 child 之上）：child 常为 Material / Container
    //（自带不透明背景），若画在 background 会被盖住 → 真机焦点环看不见。
    // 边框覆盖在子项边缘（3px 内描），不改变布局尺寸。
    final Widget visual = AnimatedScale(
      scale: show ? widget.scaleOnFocus : 1.0,
      duration: FocusRing.duration,
      curve: Curves.easeOut,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: widget.radius ?? VboxRadii.card,
          border: Border.all(
            color: show ? scheme.primary : Colors.transparent,
            width: widget.strokeWidth,
          ),
          // 关键：foreground 层若用普通 BlurStyle.normal 的 BoxShadow，会把
          // 整个 RRect 填充画在子项之上（整片 0.35 色雾盖住内容）→ 必须 outer。
          boxShadow: show
              ? <BoxShadow>[
                  for (final BoxShadow s in (widget.strongShadow
                      ? VboxShadows.accentStrong(scheme.primary)
                      : VboxShadows.accent(scheme.primary)))
                    s.copyWith(blurStyle: BlurStyle.outer),
                ]
              : null,
        ),
        child: widget.child,
      ),
    );

    final FocusNode? external = widget.focusNode;
    if (external != null) {
      // 旧语义：自身提供焦点停靠点（external node）。
      return Focus(
        focusNode: external,
        onFocusChange: _sync,
        child: visual,
      );
    }
    // 新语义：仅监听子树焦点，不新增焦点停靠点。
    // 触摸/键鼠模态不建 Focus 监听（避免触摸点击时无谓 setState 重建）。
    if (!remote) return widget.child;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: _sync,
      child: visual,
    );
  }
}

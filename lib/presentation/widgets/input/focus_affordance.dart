/// 输入适配：焦点可视反馈（批次 B 补充 · TV 遥控可用性；P0 焦点视觉接入）。
///
/// 规格：`docs/Flutter_TV遥控全量覆盖与输入修复开发方案_v1.1.md` §三·五。
///
/// 两类交互：
///   1. 本身可聚焦的 `InkWell` / `IconButton`（Flutter 自带焦点与 Enter 激活），
///      缺的只是**可见焦点态** → 用 [FocusRing] 包一层（监听子树焦点，不新增停靠点）；
///   2. 只有 `GestureDetector` 的点击区 → 用 [FocusableTap]：自带焦点 + 主色描边 +
///      `ActivateIntent`（OK/Enter）触发，触摸仍走点击。
///
/// 描边颜色取 `Theme.of(context).colorScheme.primary`（四皮肤自动适配），
/// **不再写死 `Colors.white`**（浅色皮肤白底上不可见）。
library;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../ui_mode/ui_mode.dart';

import 'tv_focus_style.dart';

/// 可聚焦点击区（遥控 / 键盘可到达；触摸仍可点击）。
class FocusableTap extends StatefulWidget {
  /// 构造。
  const FocusableTap({
    super.key,
    required this.child,
    this.onTap,
    this.borderRadius,
    this.semanticLabel,
    this.semanticSelected,
    this.autofocus = false,
    this.focusNode,
    this.strokeWidth = TvFocusStyle.strokeSmall,
    this.scaleOnFocus = 1.0,
    this.focusColor,
    this.onFocusChange,
    this.ensureVisible = true,
  });

  /// 子项。
  final Widget child;

  /// 点击 / OK / Enter 触发；为 null 时不可交互、不参与焦点。
  final VoidCallback? onTap;

  /// 描边圆角。
  final BorderRadius? borderRadius;

  /// 无障碍标签（如「剧照 1」「收藏」）；null 时沿用子项文本。
  final String? semanticLabel;

  /// 无障碍选中态。
  final bool? semanticSelected;

  /// 是否自动获取焦点（弹窗内首个可聚焦项可用）。
  final bool autofocus;

  /// 外部焦点节点（缺省内部自建）。
  final FocusNode? focusNode;

  /// 描边宽度（缺省 [TvFocusStyle.strokeSmall]）。
  final double strokeWidth;

  /// 聚焦放大系数（缺省 1.0：不放大，由调用方或外层决定；Tab / 卡片可传 1.05）。
  final double scaleOnFocus;

  /// 描边色（缺省取主题主色）。
  final Color? focusColor;

  /// 焦点变化回调。
  final ValueChanged<bool>? onFocusChange;

  /// 获得焦点时是否自动 `Scrollable.ensureVisible`（避免焦点停在屏外）。
  final bool ensureVisible;

  @override
  State<FocusableTap> createState() => _FocusableTapState();
}

class _FocusableTapState extends State<FocusableTap> {
  FocusNode? _ownNode;
  bool _focused = false;

  FocusNode get _node => widget.focusNode ?? (_ownNode ??= FocusNode());

  @override
  void initState() {
    super.initState();
    _focused = _node.hasFocus;
  }

  bool get _remote {
    try {
      return context.select<UiFormController, bool>(
        (UiFormController c) => c.modality == InputModality.remote,
      );
    } catch (_) {
      return true; // 独立测试/预览宿主：按遥控可见（原行为）。
    }
  }

  @override
  void dispose() {
    _ownNode?.dispose();
    super.dispose();
  }

  void _onFocusChange(bool focused) {
    if (_focused == focused) return;
    setState(() => _focused = focused);
    widget.onFocusChange?.call(focused);
    if (focused && widget.ensureVisible) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        // 无 Scrollable 祖先时 ensureVisible 会抛错（弹窗/固定布局常见）→ 跳过。
        if (Scrollable.maybeOf(context) == null) return;
        Scrollable.ensureVisible(
          context,
          duration: TvFocusStyle.duration,
          curve: Curves.easeOut,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool enabled = widget.onTap != null;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Color color = widget.focusColor ?? scheme.primary;
    final bool show = _focused && enabled && _remote;

    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.semanticLabel,
      selected: widget.semanticSelected,
      child: FocusableActionDetector(
        focusNode: _node,
        autofocus: widget.autofocus,
        enabled: enabled,
        // 关键：用 onFocusChange 而不是 onShowFocusHighlight —— 后者依赖
        // FocusHighlightMode.traditional（Android 无鼠标默认是 touch，首键前
        // 聚焦时不会触发）→ 真机焦点环/放大可能永不亮。
        onFocusChange: _onFocusChange,
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (ActivateIntent intent) {
              widget.onTap?.call();
              return null;
            },
          ),
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedScale(
            scale: show ? widget.scaleOnFocus : 1.0,
            duration: TvFocusStyle.duration,
            curve: Curves.easeOut,
            child: AnimatedContainer(
              duration: TvFocusStyle.duration,
              curve: Curves.easeOut,
              foregroundDecoration: show
                  ? BoxDecoration(
                      borderRadius: widget.borderRadius,
                      border: Border.all(
                        color: color,
                        width: widget.strokeWidth,
                      ),
                    )
                  : null,
              child: widget.child,
            ),
          ),
        ),
      ),
    );
  }
}

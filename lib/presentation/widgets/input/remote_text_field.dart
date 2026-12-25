/// 输入适配 · 遥控输入框封装（P2/P3 · RemoteTextField）。
///
/// 规格：`docs/Flutter_TV遥控全量覆盖与输入修复开发方案_v1.1.md` §六（打字/数字键）。
///
/// 统一解决三件事（触摸/鼠标键盘路径与原生 `TextField` 完全一致）：
///   1. **可聚焦**：`FocusNode` 交给内部 `TextField`，焦点环（主色描边）在 remote 下显示；
///   2. **OK 进入编辑 → 提交 → 焦点归位**：remote 下未编辑时按 OK 聚焦并进入编辑
///      （`requestKeyboard`）；编辑中按 Enter / `TextInputAction` 触发 `onSubmitted`，
///      然后调用 `onSubmittedDone` 或把焦点还给「打开前的焦点」；
///   3. **动作提示**：remote 且聚焦时，右侧显示动作胶囊（“输入”/“搜索”/“完成”）；
///      `textInputAction`、`keyboardType`、`inputFormatters`、`maxLength` 透传。
///
/// 使用：
///   RemoteTextField.search(controller: c, hintText: '搜索影片、剧集', onSubmitted: ...)
///   RemoteTextField.url(controller: c, hintText: 'https://...', onSubmitted: _save)
///   RemoteTextField.number(controller: c, hintText: '代理端口', maxLength: 5)
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../theme/tokens/radii.dart';
import '../../theme/tokens/spacing.dart';
import '../../theme/tokens/typography.dart';
import '../../ui_mode/ui_mode.dart';
import 'tv_focus_style.dart';

/// 遥控友好的文本输入框（触摸路径与普通 TextField 等价）。
class RemoteTextField extends StatefulWidget {
  /// 构造。
  const RemoteTextField({
    super.key,
    required this.controller,
    this.hintText,
    this.labelText,
    this.focusNode,
    this.autofocus = false,
    this.keyboardType,
    this.textInputAction,
    this.inputFormatters,
    this.maxLength,
    this.maxLines = 1,
    this.minLines,
    this.obscureText = false,
    this.enabled = true,
    this.readOnly = false,
    this.autocorrect = false,
    this.enableSuggestions = false,
    this.decoration,
    this.style,
    this.onChanged,
    this.onSubmitted,
    this.onFieldSubmitted,
    this.onTap,
    this.textAlign = TextAlign.start,
    this.actionHint,
    this.restoreFocusOnSubmit = true,
    this.contentPadding,
    this.border,
  });

  /// 文本控制器。
  final TextEditingController controller;

  /// 占位提示。
  final String? hintText;

  /// 标签。
  final String? labelText;

  /// 外部焦点节点（缺省内部自建）。
  final FocusNode? focusNode;

  /// 是否自动聚焦。
  final bool autofocus;

  /// 键盘类型（默认文本）。
  final TextInputType? keyboardType;

  /// 输入动作（默认 `done`；搜索类传 `search`）。
  final TextInputAction? textInputAction;

  /// 输入格式化器。
  final List<TextInputFormatter>? inputFormatters;

  /// 最大长度。
  final int? maxLength;

  /// 行数（多行输入用）。
  final int maxLines;

  /// 最小行数。
  final int? minLines;

  /// 密码。
  final bool obscureText;

  /// 是否可用。
  final bool enabled;

  /// 是否只读。
  final bool readOnly;

  /// 自动纠错。
  final bool autocorrect;

  /// 输入建议。
  final bool enableSuggestions;

  /// 自定义装饰（优先级高于 hint/label）。
  final InputDecoration? decoration;

  /// 文本样式。
  final TextStyle? style;

  /// 变更回调。
  final ValueChanged<String>? onChanged;

  /// 提交回调（Enter / 动作键 / 搜索键）。
  final ValueChanged<String>? onSubmitted;

  /// 原生 onFieldSubmitted 回调（可选，额外透传）。
  final ValueChanged<String>? onFieldSubmitted;

  /// 点击回调。
  final VoidCallback? onTap;

  /// 对齐方式（数字右对齐等）。
  final TextAlign textAlign;

  /// 动作提示文案（缺省按 textInputAction 推断：search→搜索 / done→完成 / next→下一项 / 其他→输入）。
  final String? actionHint;

  /// 提交后是否把焦点恢复到「聚焦前的焦点节点」。
  final bool restoreFocusOnSubmit;

  /// 自定义内容内边距。
  final EdgeInsetsGeometry? contentPadding;

  /// 自定义边框（覆盖默认）。
  final InputBorder? border;

  /// 便捷工厂：搜索框。
  static RemoteTextField search({
    Key? key,
    required TextEditingController controller,
    String hintText = '搜索',
    FocusNode? focusNode,
    bool autofocus = false,
    ValueChanged<String>? onSubmitted,
    ValueChanged<String>? onChanged,
  }) =>
      RemoteTextField(
        key: key,
        controller: controller,
        hintText: hintText,
        focusNode: focusNode,
        autofocus: autofocus,
        textInputAction: TextInputAction.search,
        onSubmitted: onSubmitted,
        onChanged: onChanged,
        actionHint: '搜索',
      );

  /// 便捷工厂：URL/地址输入（单行，粘贴友好）。
  static RemoteTextField url({
    Key? key,
    required TextEditingController controller,
    String hintText = 'https://',
    FocusNode? focusNode,
    bool autofocus = false,
    ValueChanged<String>? onSubmitted,
    ValueChanged<String>? onChanged,
    int maxLines = 1,
  }) =>
      RemoteTextField(
        key: key,
        controller: controller,
        hintText: hintText,
        focusNode: focusNode,
        autofocus: autofocus,
        keyboardType: TextInputType.url,
        textInputAction: TextInputAction.done,
        onSubmitted: onSubmitted,
        onChanged: onChanged,
        maxLines: maxLines,
        actionHint: '完成',
        enableSuggestions: false,
      );

  /// 便捷工厂：数字输入（验证码 / 端口 / 密码）。
  static RemoteTextField number({
    Key? key,
    required TextEditingController controller,
    String hintText = '',
    FocusNode? focusNode,
    bool autofocus = false,
    bool obscureText = false,
    int? maxLength,
    ValueChanged<String>? onSubmitted,
    ValueChanged<String>? onChanged,
    TextAlign textAlign = TextAlign.start,
    bool digitsOnly = true,
    TextInputAction action = TextInputAction.done,
  }) =>
      RemoteTextField(
        key: key,
        controller: controller,
        hintText: hintText,
        focusNode: focusNode,
        autofocus: autofocus,
        keyboardType: TextInputType.number,
        textInputAction: action,
        obscureText: obscureText,
        maxLength: maxLength,
        onSubmitted: onSubmitted,
        onChanged: onChanged,
        textAlign: textAlign,
        inputFormatters: digitsOnly
            ? <TextInputFormatter>[FilteringTextInputFormatter.digitsOnly]
            : null,
        actionHint: action == TextInputAction.search ? '搜索' : '完成',
        enableSuggestions: false,
      );

  @override
  State<RemoteTextField> createState() => _RemoteTextFieldState();
}

class _RemoteTextFieldState extends State<RemoteTextField> {
  FocusNode? _ownNode;
  FocusNode? _previousFocus;
  FocusNode? _lastPrimary;
  bool _focused = false;

  FocusNode get _node => widget.focusNode ?? (_ownNode ??= FocusNode());

  @override
  void initState() {
    super.initState();
    _node.addListener(_syncFocus);
    // 记录"切换前的 primaryFocus"：_syncFocus 被调用时 primaryFocus 已经是自身，
    // 必须通过 FocusManager 监听提前保存上一个非自身的焦点节点。
    _lastPrimary = FocusManager.instance.primaryFocus;
    FocusManager.instance.addListener(_trackPrimary);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_trackPrimary);
    _node.removeListener(_syncFocus);
    _ownNode?.dispose();
    super.dispose();
  }

  void _trackPrimary() {
    final FocusNode? p = FocusManager.instance.primaryFocus;
    if (p == null || p == _node) return;
    // 只记真实叶子焦点（跳过 FocusScopeNode —— 否则 _previousFocus 记成 scope，
    // 提交后 requestFocus 又回到输入框自身）。
    if (p is FocusScopeNode || !p.canRequestFocus) return;
    _lastPrimary = p;
  }

  void _syncFocus() {
    if (!mounted) return;
    if (_focused != _node.hasFocus) {
      final bool gained = _node.hasFocus;
      if (gained) {
        _previousFocus = _lastPrimary;
      }
      setState(() => _focused = gained);
      // 不在「获得焦点」时主动 TextInput.show：TV 上方向键移到输入框就会弹全屏
      // 输入法遮挡页面，且关键盘后 unfocus 连锁跳焦。键盘唤起交给点击/OK。
    }
  }

  bool get _remote {
    try {
      return context.select<UiFormController, bool>(
        (UiFormController c) => c.modality == InputModality.remote,
      );
    } catch (_) {
      return false;
    }
  }

  String get _hintText {
    final String? custom = widget.actionHint;
    if (custom != null) return custom;
    switch (widget.textInputAction ??
        (widget.maxLines > 1 ? TextInputAction.newline : TextInputAction.done)) {
      case TextInputAction.search:
        return '搜索';
      case TextInputAction.next:
        return '下一项';
      case TextInputAction.send:
        return '发送';
      case TextInputAction.done:
      case TextInputAction.go:
        return '完成';
      default:
        return '输入';
    }
  }

  void _handleSubmitted(String value) {
    final TextInputAction action = widget.textInputAction ??
        (widget.maxLines > 1 ? TextInputAction.newline : TextInputAction.done);
    widget.onFieldSubmitted?.call(value);
    widget.onSubmitted?.call(value);

    // next：焦点移到下一个字段（不还原前驱焦点）。
    if (action == TextInputAction.next) {
      if (mounted) FocusScope.of(context).nextFocus();
      return;
    }

    if (widget.restoreFocusOnSubmit) {
      final FocusNode? prev = _previousFocus;
      // 只在同一 FocusScope 内还原（防弹窗输入框提交后把焦点塞到背后页面按钮）。
      final bool sameScope = prev != null &&
          prev != _node &&
          prev.nearestScope != null &&
          prev.nearestScope == _node.nearestScope;
      if (prev != null &&
          sameScope &&
          prev.context != null &&
          prev.context!.mounted &&
          prev.canRequestFocus) {
        try {
          prev.requestFocus();
          return;
        } catch (_) {
          // 旧节点已卸载 → 落到收起键盘分支。
        }
      }
      if (mounted && _node.hasFocus) _node.unfocus();
    }
  }

  /// 遥控 OK（select / gameButtonA）：
  /// - 不在输入法拼音组词中、单行、非 next/newline 动作时 → 提交；
  /// - 文本为空时只确保软键盘打开（避免空按 OK 误关弹窗/移走焦点）；
  /// - 多行或 next 动作交 IME/EditableText 处理。
  KeyEventResult _onRemoteKey(FocusNode node, KeyEvent event) {
    if (!_remote || !widget.enabled || widget.readOnly) {
      return KeyEventResult.ignored;
    }
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final LogicalKeyboardKey k = event.logicalKey;
    if (k != LogicalKeyboardKey.select && k != LogicalKeyboardKey.gameButtonA) {
      return KeyEventResult.ignored;
    }
    if (!_node.hasFocus) return KeyEventResult.ignored;
    if (widget.maxLines > 1 || widget.obscureText == true && widget.maxLines > 1) {
      return KeyEventResult.ignored;
    }
    final TextInputAction action = widget.textInputAction ??
        (widget.maxLines > 1 ? TextInputAction.newline : TextInputAction.done);
    if (action == TextInputAction.next || action == TextInputAction.newline) {
      return KeyEventResult.ignored;
    }
    // 拼音/组词状态 → 交输入法选字，不抢 OK。
    if (widget.controller.value.composing.isValid) return KeyEventResult.ignored;

    if (widget.controller.text.trim().isEmpty) {
      // 空文本：确保键盘打开并聚焦，不提交空串。
      unawaited(SystemChannels.textInput
          .invokeMethod<void>('TextInput.show')
          .catchError((Object _) {}));
      return KeyEventResult.handled;
    }
    _handleSubmitted(widget.controller.text);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final bool remote = _remote;
    final bool showHint = remote && _focused;
    const double radius = VboxRadii.r8;

    final InputDecoration deco = widget.decoration ??
        InputDecoration(
          hintText: widget.hintText,
          labelText: widget.labelText,
          isDense: true,
          filled: true,
          fillColor: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
          contentPadding: widget.contentPadding ??
              const EdgeInsets.symmetric(
                  horizontal: VboxSpacing.md, vertical: 10),
          border: widget.border ??
              OutlineInputBorder(
                borderRadius: BorderRadius.circular(radius),
                borderSide: BorderSide.none,
              ),
        );

    // touch/桌面路径：完全等价原生 TextField（不做任何 decoration 改写）。
    InputDecoration effectiveDeco = widget.maxLength != null
        ? deco.copyWith(counterText: '')
        : deco;
    // remote 聚焦显示动作胶囊时，右侧预留空间，避免胶囊盖住输入文本尾部。
    if (showHint) {
      final EdgeInsetsGeometry pad = deco.contentPadding ??
          const EdgeInsets.symmetric(horizontal: 12, vertical: 10);
      effectiveDeco = effectiveDeco.copyWith(
        contentPadding: pad.add(const EdgeInsets.only(right: 60)),
      );
    }

    final Widget field = TextField(
      controller: widget.controller,
      focusNode: _node,
      autofocus: widget.autofocus,
      keyboardType: widget.keyboardType,
      textInputAction: widget.textInputAction ??
          (widget.maxLines > 1 ? TextInputAction.newline : TextInputAction.done),
      inputFormatters: widget.inputFormatters,
      maxLength: widget.maxLength,
      maxLines: widget.maxLines,
      minLines: widget.minLines,
      obscureText: widget.obscureText,
      enabled: widget.enabled,
      readOnly: widget.readOnly,
      autocorrect: widget.autocorrect,
      enableSuggestions: widget.enableSuggestions,
      // 不注入默认 style：未传时沿用 TextField 主题默认（与原 TestField 完全一致，
      // 保证 golden 像素不变）。
      style: widget.style,
      textAlign: widget.textAlign,
      onChanged: widget.onChanged,
      onSubmitted: _handleSubmitted,
      onTap: widget.onTap,
      decoration: effectiveDeco,
    );

    if (!remote) {
      return Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _onRemoteKey,
        child: field,
      );
    }

    // remote：外层包主色描边（聚焦时），右侧叠加动作提示胶囊；
    // 同时监听 select/gameButtonA 触发提交（EditableText 只认 enter）。
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _onRemoteKey,
      child: AnimatedContainer(
      duration: TvFocusStyle.duration,
      curve: Curves.easeOut,
      foregroundDecoration: _focused
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(radius),
              border: Border.all(
                color: scheme.primary,
                width: TvFocusStyle.strokeSmall,
              ),
            )
          : null,
      child: Stack(
        alignment: Alignment.centerRight,
        children: <Widget>[
          field,
          if (showHint)
            Positioned(
              right: VboxSpacing.sm,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: scheme.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(VboxRadii.r4),
                ),
                child: Text(
                  _hintText,
                  style: TextStyle(
                    fontSize: VboxTypography.s10,
                    fontWeight: FontWeight.w600,
                    color: scheme.primary,
                  ),
                ),
              ),
            ),
        ],
      ),
      ),
    );
  }
}

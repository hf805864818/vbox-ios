/// 输入适配 · 全局首焦兜底（remote 下新路由/弹层打开时自动落到首个可聚焦项）。
///
/// 规则（防抢焦）：
///   1. 仅 `InputModality.remote` 生效；
///   2. 只在 `primaryFocus` 落在 `FocusScopeNode`（尚无具体叶子焦点）时介入；
///      若用户刚刚因软键盘收起 / IME `unfocus()` 而离开输入框（上一个具体焦点是
///      文本输入框）且仍在同一 scope → **不抢回第一项**；
///   3. 候选节点必须 `canRequestFocus && !skipTraversal`、所属 `ModalRoute.isCurrent`
///      （不能落到被弹层盖住的底层路由）、不在 `Offstage(offstage:true)` 下；
///   4. scope 有记忆 `focusedChild` 时优先恢复该记忆链，否则选首个合格候选。
library;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../ui_mode/ui_mode.dart';

/// 全局首焦兜底（放在 MaterialApp.builder 里）。
class RemoteAutoFocus extends StatefulWidget {
  /// 构造。
  const RemoteAutoFocus({super.key, required this.child});

  /// 子项（Navigator）。
  final Widget child;

  @override
  State<RemoteAutoFocus> createState() => _RemoteAutoFocusState();
}

class _RemoteAutoFocusState extends State<RemoteAutoFocus> {
  FocusScopeNode? _lastScope;
  bool _lastLeafWasTextInput = false;
  bool _scheduled = false;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_onFocusChange);
    WidgetsBinding.instance.addPostFrameCallback((_) => _ensureFocus());
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_onFocusChange);
    super.dispose();
  }

  bool get _remote {
    try {
      return Provider.of<UiFormController>(context, listen: false).modality ==
          InputModality.remote;
    } catch (_) {
      return false;
    }
  }

  void _onFocusChange() {
    if (!mounted || _scheduled) return;
    final FocusNode? p = FocusManager.instance.primaryFocus;
    if (p != null && p is! FocusScopeNode) {
      // 具体叶子焦点：更新记忆标志与所在 scope，不干预。
      _lastScope = p.nearestScope;
      _lastLeafWasTextInput = _isTextInput(p.context);
      return;
    }
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      _ensureFocus();
    });
  }

  void _ensureFocus() {
    if (!mounted || !_remote) return;
    final FocusNode? p = FocusManager.instance.primaryFocus;
    if (p != null && p is! FocusScopeNode) return;
    if (p is! FocusScopeNode) return; // null：首帧前，不盲用 rootScope 乱序挑。
    final FocusScopeNode scope = p;

    // 文本输入框收起键盘导致的 scope 内 unfocus（同 scope）→ 保持不动。
    final bool sameScope = identical(_lastScope, scope);
    if (sameScope && _lastLeafWasTextInput) return;

    _lastScope = scope;
    _lastLeafWasTextInput = false;

    // 优先恢复 scope 记忆的子焦点。
    final FocusNode? remembered = scope.focusedChild;
    if (remembered != null &&
        !identical(remembered, scope) &&
        _isGoodCandidate(remembered)) {
      remembered.requestFocus();
      return;
    }

    for (final FocusNode n in scope.traversalDescendants) {
      if (identical(n, scope)) continue;
      if (!_isGoodCandidate(n)) continue;
      n.requestFocus();
      return;
    }
  }

  static bool _isGoodCandidate(FocusNode n) {
    if (!n.canRequestFocus || n.skipTraversal) return false;
    final BuildContext? c = n.context;
    if (c == null || !c.mounted) return false;
    final ModalRoute<dynamic>? route = ModalRoute.of(c);
    if (route != null && !route.isCurrent) return false;
    // 排除 Offstage(offstage:true) 祖先下的节点。
    bool offstage = false;
    c.visitAncestorElements((Element el) {
      final Widget w = el.widget;
      if (w is Offstage && w.offstage) {
        offstage = true;
        return false;
      }
      return true;
    });
    return !offstage;
  }

  static bool _isTextInput(BuildContext? c) {
    if (c == null) return false;
    if (c.widget is EditableText || c.widget is TextField) return true;
    bool found = false;
    c.visitAncestorElements((Element el) {
      if (el.widget is EditableText || el.widget is TextField) {
        found = true;
        return false;
      }
      return true;
    });
    return found;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 输入适配 · 全局首焦兜底（P1 修复：push 路由/弹层打开后自动把焦点落到首个可聚焦项）。
///
/// 背景：`RemoteScope` 只包了首页壳层；`Navigator.push` 出去的页面与弹层不在其
/// 子树内，且多数页面没有显式 `autofocus` → 打开后没有任何焦点，方向键无落点。
///
/// 方案：包在 `MaterialApp.builder`（位于 Navigator 之上、覆盖所有路由与弹层）：
///   · 仅 `InputModality.remote` 生效；
///   · 监听 `FocusManager`：当 primaryFocus 变成 `FocusScopeNode`（即路由/弹层
///     刚打开、还没有任何真实控件聚焦）时，在下一帧把焦点交给该 scope 的
///     `traversalDescendants` 中第一个可聚焦节点；
///   · 用户已聚焦真实控件时不动，绝不抢焦点。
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
    if (p != null && p is! FocusScopeNode) return;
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
    final FocusScopeNode? scope = p is FocusScopeNode
        ? p
        : FocusManager.instance.rootScope;
    if (scope == null) return;
    for (final FocusNode n in scope.traversalDescendants) {
      if (identical(n, scope)) continue;
      if (!n.canRequestFocus || n.context == null) continue;
      // 跳过 scope 自身与不可见节点。
      final BuildContext? c = n.context;
      if (c == null || !c.mounted) continue;
      n.requestFocus();
      return;
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

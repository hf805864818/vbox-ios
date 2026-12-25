/// 输入适配 · 遥控全局按键作用域（P0 · RemoteScope）。
///
/// 规格：`docs/Flutter_TV遥控全量覆盖与输入修复开发方案_v1.1.md` §三·三 / §四 P0-2 / §七。
///
/// 职责（仅在 `InputModality.remote` 下生效；触摸/鼠标键盘路径零包裹零变化）：
///   1. **全局键位**：`Shortcuts + Actions` 把遥控键映射到 Flutter Intent：
///      - OK / Enter / Select：`ActivateIntent`（激活当前焦点）；
///      - Back / Escape / BrowserBack：`DismissIntent` → `Navigator.maybePop()`
///        （弹层 → 页面逐层返回；首页由 `PopScope`/系统决定退出）；
///      - 菜单键：`OpenToolsMenuIntent`（播放器页可声明回调）；
///      - 媒体键：播放/暂停、停止、快进/快退、上/下一集。
///   2. **焦点遍历**：`FocusTraversalGroup(policy: ReadingOrderTraversalPolicy())`
///      —— 按阅读顺序（顶栏 → Banner → 快捷分类 → 分区行 → 底栏）移动。
///   3. 方向键的焦点移动交给框架 `DirectionalFocusIntent`；
///      列表滚动由各页面的 [RemoteScope] 兄弟组件 `RemoteScrollable` 负责。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../ui_mode/ui_mode.dart';

/// 菜单键（KEYCODE_MENU）→ 打开页面工具面板（可选回调）。
class OpenToolsMenuIntent extends Intent {
  /// 构造。
  const OpenToolsMenuIntent();
}

/// 媒体键：播放/暂停。
class RemotePlayPauseIntent extends Intent {
  /// 构造。
  const RemotePlayPauseIntent();
}

/// 媒体键：下一集。
class RemoteNextEpisodeIntent extends Intent {
  /// 构造。
  const RemoteNextEpisodeIntent();
}

/// 媒体键：上一集。
class RemotePreviousEpisodeIntent extends Intent {
  /// 构造。
  const RemotePreviousEpisodeIntent();
}

/// 媒体键：停止。
class RemoteStopIntent extends Intent {
  /// 构造。
  const RemoteStopIntent();
}

/// 遥控全局作用域（仅在 `InputModality.remote` 下激活遥控行为；包装常驻以支持首键升级当帧生效）。
class RemoteScope extends StatelessWidget {
  /// 构造。
  const RemoteScope({
    super.key,
    required this.child,
    this.onToolsMenu,
    this.onPlayPause,
    this.onNextEpisode,
    this.onPreviousEpisode,
    this.onStop,
    this.onSeek,
  });

  /// 子项。
  final Widget child;

  /// 菜单键回调（可选）。
  final VoidCallback? onToolsMenu;

  /// 播放/暂停键回调（可选；播放器页传）。
  final VoidCallback? onPlayPause;

  /// 下一集（可选）。
  final VoidCallback? onNextEpisode;

  /// 上一集（可选）。
  final VoidCallback? onPreviousEpisode;

  /// 停止（可选）。
  final VoidCallback? onStop;

  /// 快进(+)/快退(-) 秒数（可选）。
  final ValueChanged<int>? onSeek;

  bool _isRemote(BuildContext context) {
    try {
      return context.select<UiFormController, bool>(
        (UiFormController c) => c.modality == InputModality.remote,
      );
    } catch (_) {
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool remote = _isRemote(context);
    // 注意：Shortcuts / Focus 常驻挂载（remote 未开启时 _buildShortcuts 只保留
    // 与默认一致的激活映射，返回键/媒体键不处理）→ 首键升级模态的**同一帧**按键
    // 就能被处理，不必等下一帧 rebuild。
    return Builder(
      builder: (BuildContext scopeContext) {
        return Shortcuts(
          shortcuts: _buildShortcuts(remote),
          child: Actions(
            actions: _buildActions(),
            child: FocusTraversalGroup(
              policy: ReadingOrderTraversalPolicy(),
              child: Focus(
                autofocus: false,
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: (FocusNode node, KeyEvent event) =>
                    _onKey(scopeContext, node, event),
                child: child,
              ),
            ),
          ),
        );
      },
    );
  }

  /// 内层 Focus（位于 primaryFocus 冒泡链、且比 Shortcuts 的 Focus 更靠内）：
  /// - Back（goBack / browserBack / escape）在此直接处理并只在上层有路由时消费
  ///   （避免 Shortcuts 把 DismissIntent 交给 ModalRoute 内 disabled 的
  ///   `_DismissModalAction` 而吞掉返回；首页根路由 canPop=false 时返回 ignored，
  ///   交系统 Activity 退出）。
  /// - 媒体快进/快退（FF/RW）回调存在时消费。
  KeyEventResult _onKey(BuildContext scopeContext, FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (!_isRemoteNow(scopeContext)) return KeyEventResult.ignored;

    final LogicalKeyboardKey key = event.logicalKey;
    final bool isBack = key == LogicalKeyboardKey.goBack ||
        key == LogicalKeyboardKey.browserBack ||
        key == LogicalKeyboardKey.escape;
    if (isBack) {
      if (event is! KeyDownEvent) return KeyEventResult.handled;
      final BuildContext focusCtx =
          FocusManager.instance.primaryFocus?.context ?? scopeContext;
      final NavigatorState? nav =
          Navigator.maybeOf(focusCtx) ?? Navigator.maybeOf(scopeContext);
      if (nav != null && nav.canPop()) {
        nav.maybePop();
      }
      // 有路由可 pop → handled；根路由（首页）不消费，交系统退出。
      return KeyEventResult.handled;
    }

    if (onSeek != null &&
        (key == LogicalKeyboardKey.mediaFastForward ||
            key == LogicalKeyboardKey.mediaRewind)) {
      onSeek!(key == LogicalKeyboardKey.mediaFastForward ? 10 : -10);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  bool _isRemoteNow(BuildContext context) {
    try {
      return Provider.of<UiFormController>(context, listen: false).modality ==
          InputModality.remote;
    } catch (_) {
      return false;
    }
  }

  Map<ShortcutActivator, Intent> _buildShortcuts(bool remote) {
    final Map<ShortcutActivator, Intent> map = <ShortcutActivator, Intent>{
      // includeRepeats:false —— 长按 OK 不会连开多个详情页/重复开关弹窗。
      const SingleActivator(LogicalKeyboardKey.select, includeRepeats: false):
          const ActivateIntent(),
      const SingleActivator(LogicalKeyboardKey.enter, includeRepeats: false):
          const ActivateIntent(),
      const SingleActivator(LogicalKeyboardKey.numpadEnter, includeRepeats: false):
          const ActivateIntent(),
      const SingleActivator(LogicalKeyboardKey.gameButtonA, includeRepeats: false):
          const ActivateIntent(),
    };
    if (!remote) return map;
    // 注意：Back 不走 DismissIntent Shortcuts（ModalRoute 的 disabled
    // DismissIntent Action 会拦截），统一由上方 Focus.onKeyEvent 处理。
    if (onToolsMenu != null) {
      map[const SingleActivator(LogicalKeyboardKey.contextMenu,
          includeRepeats: false)] = const OpenToolsMenuIntent();
    }
    if (onPlayPause != null) {
      map[const SingleActivator(LogicalKeyboardKey.mediaPlayPause)] =
          const RemotePlayPauseIntent();
      map[const SingleActivator(LogicalKeyboardKey.mediaPlay)] =
          const RemotePlayPauseIntent();
      map[const SingleActivator(LogicalKeyboardKey.mediaPause)] =
          const RemotePlayPauseIntent();
    }
    if (onStop != null) {
      map[const SingleActivator(LogicalKeyboardKey.mediaStop)] =
          const RemoteStopIntent();
    }
    if (onNextEpisode != null) {
      map[const SingleActivator(LogicalKeyboardKey.mediaTrackNext)] =
          const RemoteNextEpisodeIntent();
    }
    if (onPreviousEpisode != null) {
      map[const SingleActivator(LogicalKeyboardKey.mediaTrackPrevious)] =
          const RemotePreviousEpisodeIntent();
    }
    return map;
  }

  Map<Type, Action<Intent>> _buildActions() {
    final Map<Type, Action<Intent>> map = <Type, Action<Intent>>{};
    if (onToolsMenu != null) {
      map[OpenToolsMenuIntent] = CallbackAction<OpenToolsMenuIntent>(
        onInvoke: (OpenToolsMenuIntent _) {
          onToolsMenu!();
          return null;
        },
      );
    }
    if (onPlayPause != null) {
      map[RemotePlayPauseIntent] = CallbackAction<RemotePlayPauseIntent>(
        onInvoke: (RemotePlayPauseIntent _) {
          onPlayPause!();
          return null;
        },
      );
    }
    if (onStop != null) {
      map[RemoteStopIntent] = CallbackAction<RemoteStopIntent>(
        onInvoke: (RemoteStopIntent _) {
          onStop!();
          return null;
        },
      );
    }
    if (onNextEpisode != null) {
      map[RemoteNextEpisodeIntent] = CallbackAction<RemoteNextEpisodeIntent>(
        onInvoke: (RemoteNextEpisodeIntent _) {
          onNextEpisode!();
          return null;
        },
      );
    }
    if (onPreviousEpisode != null) {
      map[RemotePreviousEpisodeIntent] =
          CallbackAction<RemotePreviousEpisodeIntent>(
        onInvoke: (RemotePreviousEpisodeIntent _) {
          onPreviousEpisode!();
          return null;
        },
      );
    }
    return map;
  }
}

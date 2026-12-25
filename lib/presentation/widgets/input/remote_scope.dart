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

/// 遥控全局作用域（仅 `InputModality.remote` 下包裹）。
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

  @override
  Widget build(BuildContext context) {
    bool remote;
    try {
      remote = context.select<UiFormController, bool>(
        (UiFormController c) => c.modality == InputModality.remote,
      );
    } catch (_) {
      remote = false;
    }
    if (!remote) return child;

    return Builder(
      builder: (BuildContext scopeContext) {
        return Shortcuts(
          shortcuts: _buildShortcuts(),
          child: Actions(
            actions: _buildActions(scopeContext),
            child: FocusTraversalGroup(
              policy: ReadingOrderTraversalPolicy(),
              child: Focus(
                autofocus: false,
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: (FocusNode node, KeyEvent event) {
                  if (onSeek == null) return KeyEventResult.ignored;
                  if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
                    return KeyEventResult.ignored;
                  }
                  if (event.logicalKey == LogicalKeyboardKey.mediaFastForward) {
                    onSeek!(10);
                    return KeyEventResult.handled;
                  }
                  if (event.logicalKey == LogicalKeyboardKey.mediaRewind) {
                    onSeek!(-10);
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: child,
              ),
            ),
          ),
        );
      },
    );
  }

  /// 只注册非空回调对应的快捷键，避免内层 RemoteScope（如播放器页只接了
  /// toolsMenu/seek）把媒体键映射到空回调而吞掉事件（外层层级还有全局 RemoteScope）。
  Map<ShortcutActivator, Intent> _buildShortcuts() {
    final Map<ShortcutActivator, Intent> map = <ShortcutActivator, Intent>{
      const SingleActivator(LogicalKeyboardKey.select): const ActivateIntent(),
      const SingleActivator(LogicalKeyboardKey.enter): const ActivateIntent(),
      const SingleActivator(LogicalKeyboardKey.numpadEnter): const ActivateIntent(),
      const SingleActivator(LogicalKeyboardKey.gameButtonA): const ActivateIntent(),
      const SingleActivator(LogicalKeyboardKey.goBack): const DismissIntent(),
      const SingleActivator(LogicalKeyboardKey.browserBack): const DismissIntent(),
      const SingleActivator(LogicalKeyboardKey.escape): const DismissIntent(),
    };
    if (onToolsMenu != null) {
      map[const SingleActivator(LogicalKeyboardKey.contextMenu)] =
          const OpenToolsMenuIntent();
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

  Map<Type, Action<Intent>> _buildActions(BuildContext scopeContext) {
    final Map<Type, Action<Intent>> map = <Type, Action<Intent>>{
      DismissIntent: _RemoteDismissAction(scopeContext),
    };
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

/// `DismissIntent`：逐层返回（弹层 → 页面），不越权退出 App。
class _RemoteDismissAction extends Action<DismissIntent> {
  _RemoteDismissAction(this.context);

  final BuildContext context;

  @override
  Object? invoke(DismissIntent intent) {
    // 优先用当前焦点节点所在路由的 Navigator（弹层/二级页 → 逐层 pop）。
    final BuildContext? focusCtx = FocusManager.instance.primaryFocus?.context;
    final NavigatorState? nav =
        (focusCtx != null ? Navigator.maybeOf(focusCtx) : null) ??
            Navigator.maybeOf(context);
    if (nav != null && nav.canPop()) {
      nav.maybePop();
      return null;
    }
    return null;
  }
}

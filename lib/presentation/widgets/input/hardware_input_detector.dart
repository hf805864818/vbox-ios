/// 输入适配 · 首键升级遥控模态（P0-5 兜底）。
///
/// 背景：`UiFormResolver.resolveModality` 只在 `isTv || (hasDpad && !hasTouch)`
/// 时返回 `InputModality.remote`；而 `isTv` 来自 `UiModeManager.currentModeType`
/// 或 `hasLeanbackFeature`。KKTV/康佳系国产 ROM 常见报 `NORMAL`、不声明
/// leanback → 开机被误判为 touch，焦点环 / 十英尺缩放 / RemoteScope 全不生效。
///
/// 兜底：Android 上收到首个「方向键 / DPAD 中心（select）/ 手柄 A」按键事件时，
/// 立即把 `UiFormController` 提升为 remote 并持久化
/// `app_last_input_modality = remote`（下次冷启动直接 remote）。
/// 仅 Android 生效（桌面/手机外接键盘不触发；不拦截事件、不消费按键）。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/utils/logger.dart';
import '../../../data/datasources/local/prefs_manager.dart';
import '../../ui_mode/ui_mode.dart';

/// 首键升级遥控模态的监听包装（不改变布局、不消费按键）。
class HardwareInputDetector extends StatefulWidget {
  /// 构造。
  const HardwareInputDetector({super.key, required this.child});

  /// 子项。
  final Widget child;

  /// 持久化键：上次输入模态（remote/touch）。
  static const String prefKey = 'app_last_input_modality';

  /// 判定为遥控的硬件按键集合（方向键 + DPAD 中心 + 手柄 A；不含 enter，
  /// 避免软键盘作业时误判）。
  static final Set<LogicalKeyboardKey> remoteKeys = <LogicalKeyboardKey>{
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
    LogicalKeyboardKey.select,
    LogicalKeyboardKey.gameButtonA,
  };

  @override
  State<HardwareInputDetector> createState() => _HardwareInputDetectorState();
}

class _HardwareInputDetectorState extends State<HardwareInputDetector> {
  bool _attached = false;

  @override
  void initState() {
    super.initState();
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      HardwareKeyboard.instance.addHandler(_onKey);
      _attached = true;
      // 冷启动：上次是遥控输入 → 直接提升（不等第一次按键）。
      WidgetsBinding.instance.addPostFrameCallback((_) => _restore());
    }
  }

  Future<void> _restore() async {
    try {
      final String last =
          await PrefsManager.instance.getString(HardwareInputDetector.prefKey);
      if (!mounted || last != 'remote') return;
      final UiFormController form = context.read<UiFormController>();
      if (form.modality != InputModality.remote) {
        form.promoteToRemote();
        AppLog.info('input', '冷启动恢复遥控模态（app_last_input_modality=remote）');
      }
    } catch (_) {
      // 测试/未初始化存储：忽略。
    }
  }

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    final LogicalKeyboardKey k = event.logicalKey;
    if (!HardwareInputDetector.remoteKeys.contains(k)) {
      // 部分国产遥控/红外只发 ENTER：仅当焦点不在文本输入控件时视为遥控 OK。
      final bool isEnter = k == LogicalKeyboardKey.enter ||
          k == LogicalKeyboardKey.numpadEnter;
      if (!isEnter) return false;
      final FocusNode? pf = FocusManager.instance.primaryFocus;
      final BuildContext? pc = pf?.context;
      if (pc != null) {
        bool editing = pc.widget is EditableText;
        if (!editing) {
          pc.visitAncestorElements((Element e) {
            if (e.widget is EditableText || e.widget is TextField) {
              editing = true;
              return false;
            }
            return true;
          });
        }
        if (editing) return false;
      }
    }
    if (!mounted) return false;
    UiFormController? form;
    try {
      form = Provider.of<UiFormController>(context, listen: false);
    } catch (_) {
      return false;
    }
    if (form.modality == InputModality.remote) return false;
    form.promoteToRemote();
    // 持久化（测试/未初始化存储下可能抛 StateError → 容错忽略，不影响本次提升）。
    try {
      unawaited(PrefsManager.instance
          .set(HardwareInputDetector.prefKey, 'remote')
          .catchError((Object _) {}));
    } catch (_) {
      // PrefsManager 未初始化：仅本次会话生效。
    }
    AppLog.info('input', '检测到遥控方向键/OK → 提升为遥控模态（remote）');
    return false; // 不消费按键，正常交给焦点系统
  }

  @override
  void dispose() {
    if (_attached) {
      HardwareKeyboard.instance.removeHandler(_onKey);
    }
    super.dispose();
  }

  /// 用户触摸屏幕时取消「按键提升的遥控模态」覆盖（手机上恢复触摸模态）。
  void _onPointerDown(PointerDownEvent _) {
    try {
      final UiFormController form =
          Provider.of<UiFormController>(context, listen: false);
      if (form.modalityOverride != null) {
        form.setModalityOverride(InputModality.touch);
        unawaited(PrefsManager.instance
            .set(HardwareInputDetector.prefKey, 'touch')
            .catchError((Object _) {}));
      }
    } catch (_) {
      // 无 Provider / 存储未初始化 → 忽略。
    }
  }

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: _onPointerDown,
        behavior: HitTestBehavior.translucent,
        child: widget.child,
      );
}

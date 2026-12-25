/// 表现层：播放器进度条（批次 C · C-02）。
///
/// 对齐 iOS `PlayerProgressBar`（[PlayerViewsV2.swift](../../../../vbox/Views/PlayerViewsV2.swift#L7948)）：
/// 当前时间 + 可拖拽进度条 + 总时长；直播流禁用拖拽（仍显示时间）。
/// 纯受控：数值来自 [PlayerControlsController]，拖拽结束经 [onSeek] 上抛。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../theme/tokens/colors.dart';
import '../../theme/tokens/radii.dart';
import '../../theme/tokens/spacing.dart';
import '../../theme/tokens/typography.dart';
import '../../ui_mode/ui_mode.dart';
import '../input/input.dart';

/// 播放器进度条。
class PlayerProgressBar extends StatefulWidget {
  /// 构造。
  const PlayerProgressBar({
    super.key,
    required this.positionMs,
    required this.durationMs,
    this.bufferedMs = 0,
    this.isLive = false,
    this.form = UiForm.portrait,
    this.onSeek,
  });

  /// 显示形态（决定轨道粗细 / 滑块大小；对齐 iOS 竖 3pt / 横 4pt）。
  final UiForm form;

  /// 当前进度（毫秒）。
  final int positionMs;

  /// 总时长（毫秒；直播或未知为 0）。
  final int durationMs;

  /// 缓冲进度（毫秒）。
  final int bufferedMs;

  /// 是否直播流。
  final bool isLive;

  /// 拖拽结束回调（毫秒）。
  final void Function(int positionMs)? onSeek;

  @override
  State<PlayerProgressBar> createState() => _PlayerProgressBarState();
}

class _PlayerProgressBarState extends State<PlayerProgressBar> {
  /// 拖拽/方向键调整中的本地预览值（null 表示未在调整）。
  double? _dragValue;

  /// 已提交、等待外部 positionMs 追上的目标值（防进度条闪回旧值）。
  double? _pendingSeekMs;

  /// 遥控方向键 ±5s 的防抖提交定时器。
  Timer? _commitTimer;

  /// 外部进度未及时追上来时的兜底清理定时器。
  Timer? _pendingTimer;

  /// 直接挂给 Slider 的焦点节点（HardwareKeyboard 预处理器捕获 ←/→，
  /// 先于 Slider 内部 Shortcuts 的 5% 步长调节消费）。
  final FocusNode _sliderFocusNode = FocusNode(debugLabel: 'player-progress-slider');

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    _commitTimer?.cancel();
    _pendingTimer?.cancel();
    _sliderFocusNode.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant PlayerProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.durationMs != widget.durationMs) {
      _commitTimer?.cancel();
      _pendingTimer?.cancel();
      _dragValue = null;
      _pendingSeekMs = null;
      return;
    }
    // 外部进度追上目标（±1.5s 内）→ 清掉预览/待定值。
    final double? pending = _pendingSeekMs;
    if (pending != null && (widget.positionMs - pending).abs() <= 1500) {
      _pendingTimer?.cancel();
      _pendingSeekMs = null;
      _dragValue = null;
    }
  }

  /// 早期硬件键 handler（先于 focus 链与 Slider 内部 Shortcuts）：
  /// 仅当进度条滑块自身持有焦点时把 ←/→ 解释为 ±5s 预览 + 防抖提交。
  bool _handleHardwareKey(KeyEvent event) {
    if (!_sliderFocusNode.hasFocus) return false;
    if (widget.isLive || widget.durationMs <= 0) return false;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;
    final LogicalKeyboardKey k = event.logicalKey;
    final int delta;
    if (k == LogicalKeyboardKey.arrowLeft) {
      delta = -5000;
    } else if (k == LogicalKeyboardKey.arrowRight) {
      delta = 5000;
    } else {
      return false;
    }
    final double max = widget.durationMs.toDouble();
    final double base = _dragValue ?? widget.positionMs.toDouble();
    final double next = (base + delta).clamp(0.0, max);
    setState(() => _dragValue = next);
    _commitTimer?.cancel();
    _commitTimer = Timer(const Duration(milliseconds: 180), () {
      if (mounted) _commit(next);
    });
    return true; // 消费，阻止 Slider 默认步进。
  }

  void _commit(double v) {
    final double max = widget.durationMs > 0 ? widget.durationMs.toDouble() : 1.0;
    final double clamped = v.clamp(0.0, max);
    if (mounted) {
      setState(() {
        _dragValue = null;
        _pendingSeekMs = clamped;
      });
    }
    // 超时兜底清理（防极端情况下 positionMs 未追上导致卡在某预览值）。
    _pendingTimer?.cancel();
    _pendingTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted && _pendingSeekMs == clamped) {
        setState(() {
          _pendingSeekMs = null;
          _dragValue = null;
        });
      }
    });
    widget.onSeek?.call(clamped.round());
  }

  @override
  Widget build(BuildContext context) {
    final bool isLive = widget.isLive;
    final int durationMs = widget.durationMs;
    final int positionMs = widget.positionMs;
    final int bufferedMs = widget.bufferedMs;
    final UiForm form = widget.form;
    final void Function(int positionMs)? onSeek = widget.onSeek;
    final bool seekable = !isLive && durationMs > 0;
    final bool landscape = form.isLandscape;
    final double max = seekable ? durationMs.toDouble() : 1.0;
    final double value = seekable
        ? (_dragValue ?? _pendingSeekMs ?? positionMs.toDouble()).clamp(0.0, max)
        : 0.0;
    final int shownPositionMs =
        (_dragValue ?? _pendingSeekMs ?? positionMs.toDouble()).round();
    final double buffered =
        seekable ? (bufferedMs / max).clamp(0.0, 1.0) : 0.0;

    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: landscape ? VboxSpacing.lg : VboxSpacing.md,
        vertical: landscape ? VboxSpacing.sm : VboxSpacing.xs,
      ),
      child: Row(
        children: <Widget>[
          _TimeLabel(
            text: _fmt(shownPositionMs),
            landscape: landscape,
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                // 轨道粗细 / 滑块大小对齐 iOS（竖 3pt·10pt，横 4pt·14pt）。
                trackHeight: landscape ? 4.0 : 3.0,
                thumbShape: RoundSliderThumbShape(
                  enabledThumbRadius: landscape ? 7.0 : 5.0,
                ),
                activeTrackColor: VboxColors.playerAccentCyan,
                inactiveTrackColor: Colors.white30,
                secondaryActiveTrackColor:
                    VboxColors.playerAccentCyan.withValues(alpha: 0.28),
                thumbColor: VboxColors.playerAccentCyan,
                overlayShape: RoundSliderOverlayShape(
                  overlayRadius: landscape ? 16.0 : 14.0,
                ),
              ),
              child: _focusRing(
                context,
                Slider(
                  focusNode: _sliderFocusNode,
                  value: value,
                  max: max,
                  secondaryTrackValue: seekable ? buffered : null,
                  onChanged: seekable
                      ? (double v) {
                          if (_dragValue != v) setState(() => _dragValue = v);
                        }
                      : null,
                  onChangeEnd: seekable && onSeek != null
                      ? (double v) => _commit(v)
                      : null,
                ),
              ),
            ),
          ),
          _TimeLabel(
            text: isLive ? '直播' : _fmt(durationMs),
            secondary: true,
            landscape: landscape,
          ),
        ],
      ),
    );
  }

  static String _fmt(int ms) {
    final int totalSec = ms ~/ 1000;
    final int h = totalSec ~/ 3600;
    final int m = (totalSec % 3600) ~/ 60;
    final int s = totalSec % 60;
    String two(int v) => v.toString().padLeft(2, '0');
    return h > 0 ? '${two(h)}:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
  }

  /// 遥控焦点环（Slider 自身可聚焦；仅宿主注入 UiFormController 时包环）。
  Widget _focusRing(BuildContext context, Widget slider) {
    try {
      Provider.of<UiFormController>(context, listen: false);
    } catch (_) {
      return slider;
    }
    return FocusRing(
      radius: BorderRadius.circular(VboxRadii.r8),
      strokeWidth: TvFocusStyle.strokeSmall,
      scaleOnFocus: 1.0,
      child: slider,
    );
  }
}

/// 时间标签。
class _TimeLabel extends StatelessWidget {
  const _TimeLabel({
    required this.text,
    this.secondary = false,
    this.landscape = false,
  });

  final String text;
  final bool secondary;
  final bool landscape;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 52,
      child: Text(
        text,
        textAlign: secondary ? TextAlign.right : TextAlign.left,
        style: TextStyle(
          // 对齐 iOS：竖屏 10pt / 横屏 12pt。
          fontSize: landscape ? VboxTypography.s12 : VboxTypography.s10,
          color: secondary ? Colors.white70 : Colors.white,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

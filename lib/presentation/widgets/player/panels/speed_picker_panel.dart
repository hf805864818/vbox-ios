/// 表现层：倍速面板（批次 C · C-04）。
///
/// 对齐 iOS `PlayerSettingsPanelV2`（[PlayerViewsV2.swift](../../../../../vbox/Views/PlayerViewsV2.swift#L9633)）：
/// 紧凑竖条小弹窗（宽 90/100），无标题栏；当前倍速高亮 + 勾选，点选后切换并关闭。
/// 纯受控：档位 / 当前值 / 回调经参数注入。
library;

import 'package:flutter/material.dart';

import '../../../theme/tokens/colors.dart';
import '../../../theme/tokens/radii.dart';
import '../../../theme/tokens/spacing.dart';
import '../../../theme/tokens/typography.dart';
import '../../input/input.dart';
import 'player_panel_container.dart';

/// 倍速面板（紧凑竖条，对齐 iOS）。
class SpeedPickerPanel extends StatelessWidget {
  /// 构造。
  const SpeedPickerPanel({
    super.key,
    this.speeds = defaultSpeeds,
    required this.current,
    this.onSelect,
    this.onClose,
  });

  /// 常用倍速档位。
  static const List<double> defaultSpeeds = <double>[
    0.5, 0.75, 1.0, 1.25, 1.5, 2.0,
  ];

  /// 可选档位。
  final List<double> speeds;

  /// 当前倍速。
  final double current;

  /// 选择回调。
  final void Function(double speed)? onSelect;

  /// 关闭回调。
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final List<double> list = speeds.toSet().toList()
      ..sort((double a, double b) => a.compareTo(b));
    return Material(
      color: VboxColors.playerPanelBackground,
      borderRadius: BorderRadius.circular(VboxRadii.r10),
      clipBehavior: Clip.antiAlias,
      child: RemoteScrollable(
        axis: Axis.vertical,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (int i = 0; i < list.length; i++) ...<Widget>[
              _SpeedRow(
                label: _fmt(list[i]),
                selected: (list[i] - current).abs() < 0.001,
                autofocus: i == 0 && onSelect != null,
                onTap: onSelect == null ? null : () => onSelect!(list[i]),
              ),
              if (i != list.length - 1)
                const Divider(height: 1, color: Colors.white12),
            ],
          ],
        ),
      ),
    );
  }

  static String _fmt(double s) {
    final String raw = s.toStringAsFixed(2);
    final String trimmed = raw.endsWith('.00')
        ? raw.substring(0, raw.length - 3)
        : raw.endsWith('0')
            ? raw.substring(0, raw.length - 1)
            : raw;
    return '${trimmed}x';
  }
}

/// 单行倍速项。
class _SpeedRow extends StatelessWidget {
  const _SpeedRow({
    required this.label,
    required this.selected,
    this.onTap,
    this.autofocus = false,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final Color fg = selected ? playerPanelAccent : Colors.white70;
    final Widget row = InkWell(
      onTap: onTap,
      autofocus: autofocus,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: VboxSpacing.sm,
          vertical: 8,
        ),
        color: selected
            ? playerPanelAccent.withValues(alpha: 0.15)
            : Colors.transparent,
        child: Row(
          children: <Widget>[
            Text(
              label,
              style: TextStyle(
                fontSize: VboxTypography.s12,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                color: fg,
              ),
            ),
            const Spacer(),
            if (selected)
              const Icon(Icons.check_rounded,
                  size: 12, color: playerPanelAccent),
          ],
        ),
      ),
    );
    return maybePanelFocusRing(context, row);
  }
}

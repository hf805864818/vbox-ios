/// 表现层：清晰度面板（批次 C · C-04）。
///
/// 对齐 iOS `QualityPickerPanelV2`（[PlayerViewsV2.swift](../../../../../vbox/Views/PlayerViewsV2.swift#L9856)）：
/// 紧凑竖条小弹窗（宽 100/110），无标题栏；当前项蓝色高亮 + 勾选。
/// 纯受控：选项 / 当前索引 / 回调经参数注入。
library;

import 'package:flutter/material.dart';

import '../../../theme/tokens/colors.dart';
import '../../../theme/tokens/radii.dart';
import '../../../theme/tokens/spacing.dart';
import '../../../theme/tokens/typography.dart';
import '../../input/input.dart';
import 'player_panel_container.dart';

/// 清晰度面板（紧凑竖条，对齐 iOS）。
class QualityPickerPanel extends StatelessWidget {
  /// 构造。
  const QualityPickerPanel({
    super.key,
    required this.qualities,
    required this.selectedIndex,
    this.onSelect,
    this.onClose,
  });

  /// 清晰度文案列表。
  final List<String> qualities;

  /// 当前索引。
  final int selectedIndex;

  /// 选择回调（索引）。
  final void Function(int index)? onSelect;

  /// 关闭回调。
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: VboxColors.playerPanelBackground,
      borderRadius: BorderRadius.circular(VboxRadii.r10),
      clipBehavior: Clip.antiAlias,
      child: RemoteScrollable(
        axis: Axis.vertical,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (int i = 0; i < qualities.length; i++) ...<Widget>[
              _QualityRow(
                label: qualities[i],
                selected: i == selectedIndex,
                autofocus: i == 0 && onSelect != null,
                onTap: onSelect == null ? null : () => onSelect!(i),
              ),
              if (i != qualities.length - 1)
                const Divider(height: 1, color: Colors.white12),
            ],
          ],
        ),
      ),
    );
  }
}

/// 单行清晰度项。
class _QualityRow extends StatelessWidget {
  const _QualityRow({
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
          horizontal: VboxSpacing.md,
          vertical: 10,
        ),
        color: selected
            ? playerPanelAccent.withValues(alpha: 0.15)
            : Colors.transparent,
        child: Row(
          children: <Widget>[
            Text(
              label,
              style: TextStyle(
                fontSize: VboxTypography.s13,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                color: fg,
              ),
            ),
            const Spacer(),
            if (selected)
              const Icon(Icons.check_rounded,
                  size: 14, color: playerPanelAccent),
          ],
        ),
      ),
    );
    return maybePanelFocusRing(context, row);
  }
}

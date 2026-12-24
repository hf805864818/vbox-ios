/// 表现层：播放内核选择面板（批次 C · C-04）。
///
/// 对齐 iOS `EnginePickerPanelV2`（[PlayerViewsV2.swift](../../../../../vbox/Views/PlayerViewsV2.swift#L9917)）：
/// 紧凑小方块（iOS 100×260），无标题栏；当前内核蓝色高亮 + 勾选。
/// 纯受控：后端列表 / 当前值 / 回调经参数注入。
library;

import 'package:flutter/material.dart';

import '../../../../domain/entities/player/player.dart';
import '../../../theme/tokens/colors.dart';
import '../../../theme/tokens/radii.dart';
import '../../../theme/tokens/spacing.dart';
import '../../../theme/tokens/typography.dart';
import '../../input/input.dart';
import 'player_panel_container.dart';

/// 播放内核选择面板（紧凑方块，对齐 iOS）。
class EnginePickerPanel extends StatelessWidget {
  /// 构造。
  const EnginePickerPanel({
    super.key,
    required this.backends,
    required this.current,
    this.onSelect,
    this.onClose,
  });

  /// 可用后端列表（降级链顺序）。
  final List<PlayerBackend> backends;

  /// 当前后端。
  final PlayerBackend? current;

  /// 选择回调。
  final void Function(PlayerBackend backend)? onSelect;

  /// 关闭回调。
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final List<PlayerBackend> list =
        backends.toSet().toList(growable: false);
    final PlayerBackend? cur = current;
    return Material(
      color: VboxColors.playerPanelBackground,
      borderRadius: BorderRadius.circular(VboxRadii.r10),
      clipBehavior: Clip.antiAlias,
      child: RemoteScrollable(
          axis: Axis.vertical,
          child: SingleChildScrollView(
          child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            for (int i = 0; i < list.length; i++) ...<Widget>[
              _EngineRow(
                label: list[i].displayName,
                selected: list[i] == cur,
                autofocus: i == 0 && onSelect != null,
                onTap: onSelect == null ? null : () => onSelect!(list[i]),
              ),
              if (i != list.length - 1)
                const Divider(height: 1, color: Colors.white12),
            ],
            if (cur != null && list.isNotEmpty && list.first != cur)
              Padding(
                padding: const EdgeInsets.all(VboxSpacing.sm),
                child: Text(
                  '当前为降级后端（${list.first.displayName} 不可用）',
                  style: const TextStyle(
                    fontSize: VboxTypography.s10,
                    color: Colors.white54,
                  ),
                ),
              ),
          ],
          ),
        ),
      ),
    );
  }
}

/// 单行内核项。
class _EngineRow extends StatelessWidget {
  const _EngineRow({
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
        width: double.infinity,
        color: selected
            ? playerPanelAccent.withValues(alpha: 0.15)
            : Colors.transparent,
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: VboxTypography.s12,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  color: fg,
                ),
              ),
            ),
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

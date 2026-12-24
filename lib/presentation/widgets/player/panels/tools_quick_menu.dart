/// 表现层：播放器工具快捷菜单（UI-F6）。
///
/// 对齐 iOS `ToolsQuickMenuV2`
/// （[PlayerViewsV2.swift](../../../../../vbox/Views/PlayerViewsV2.swift#L10600)）
/// 的紧凑竖条：宽 135、行高 38、图标 13、字号 12、紧凑开关 28×16（绿色 00BE06）。
///  - **4 个跳转项**（右侧 chevron）：长按倍速 / 搜索弹幕 / 加载字幕 / 片头片尾；
///  - **4 个开关项**：自动播放 / 后台播放 / 画中画 / 调试浮层。
///
/// 纯受控：开关当前值 + 各跳转 / 切换回调全部经 [PlayerControlsController]
/// 注入，本组件不含任何状态。
library;

import 'package:flutter/material.dart';

import '../../../theme/tokens/colors.dart';
import '../../../theme/tokens/radii.dart';
import '../../../theme/tokens/spacing.dart';
import '../../../theme/tokens/typography.dart';
import '../../input/input.dart';
import '../player_controls_controller.dart';
import 'player_panel_container.dart';

/// 工具快捷菜单面板（紧凑竖条，对齐 iOS `ToolsQuickMenuV2`）。
class ToolsQuickMenuPanel extends StatelessWidget {
  /// 构造。
  const ToolsQuickMenuPanel({
    super.key,
    required this.controller,
    this.danmakuSearchAvailable = false,
    this.onClose,
  });

  /// 控制层视图状态（开关当前值 + 回调来源）。
  final PlayerControlsController controller;

  /// 弹幕搜索入口是否可用（数据源由播放页注入；无则置灰）。
  final bool danmakuSearchAvailable;

  /// 关闭回调（保留参数以兼容既有调用；面板本身不显示标题/关闭按钮，
  /// 由 _PanelHost 的全屏遮罩点击空白关闭）。
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: VboxColors.playerPanelBackground,
      borderRadius: BorderRadius.circular(VboxRadii.r14),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: 135,
        child: RemoteScrollable(
            axis: Axis.vertical,
            child: SingleChildScrollView(
            child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              // ── 4 个跳转项（对齐 iOS 同序：长按倍速 → 搜索弹幕 → 加载字幕 → 片头片尾）──
              _MenuJumpRow(
                icon: Icons.speed_rounded,
                label: '长按倍速',
                autofocus: true,
                onTap: controller.openLongPressSpeedSettings,
              ),
              const _ThinDivider(),
              _MenuJumpRow(
                icon: Icons.search_rounded,
                label: '搜索弹幕',
                onTap: danmakuSearchAvailable
                    ? controller.openDanmakuSearch
                    : null,
              ),
              const _ThinDivider(),
              _MenuJumpRow(
                icon: Icons.subtitles_outlined,
                label: '加载字幕',
                onTap: controller.openSubtitleSettings,
              ),
              const _ThinDivider(),
              _MenuJumpRow(
                icon: Icons.movie_outlined,
                label: '片头片尾',
                onTap: controller.openSkipSettings,
              ),
              const _ThinDivider(),
              // ── 4 个开关项（对齐 iOS 同序：自动播放 → 后台播放 → 画中画 → 调试浮层）──
              _MenuToggleRow(
                icon: Icons.play_circle_fill_rounded,
                label: '自动播放',
                value: controller.autoPlayNext,
                onChanged: controller.onToggleAutoPlayNext == null
                    ? null
                    : controller.setAutoPlayNext,
              ),
              const _ThinDivider(),
              _MenuToggleRow(
                icon: Icons.volume_up_rounded,
                label: '后台播放',
                value: controller.backgroundPlay,
                onChanged: controller.onToggleBackgroundPlay == null
                    ? null
                    : controller.setBackgroundPlay,
              ),
              const _ThinDivider(),
              _MenuToggleRow(
                icon: Icons.picture_in_picture_alt_rounded,
                label: '画中画',
                value: controller.pipEnabled,
                onChanged: controller.onTogglePipEnabled == null
                    ? null
                    : controller.setPipEnabled,
              ),
              const _ThinDivider(),
              _MenuToggleRow(
                icon: Icons.bug_report_rounded,
                label: '调试浮层',
                value: controller.debugOverlay,
                onChanged: controller.onToggleDebugOverlay == null
                    ? null
                    : controller.setDebugOverlay,
              ),
            ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 细分隔线（iOS `Divider().background(textColor.opacity(0.15)).padding(.horizontal, 8)`）。
class _ThinDivider extends StatelessWidget {
  const _ThinDivider();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.symmetric(horizontal: VboxSpacing.sm),
      child: Divider(height: 1, thickness: 0.5, color: Colors.white12),
    );
  }
}

/// 菜单跳转行（图标 + 文案 + 右侧 chevron；高 38，对齐 iOS）。
class _MenuJumpRow extends StatelessWidget {
  const _MenuJumpRow({
    required this.icon,
    required this.label,
    this.onTap,
    this.autofocus = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final bool enabled = onTap != null;
    final Color color = enabled ? Colors.white : Colors.white38;
    final Widget row = InkWell(
      onTap: onTap,
      autofocus: autofocus,
      child: SizedBox(
        height: 38,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: VboxSpacing.sm),
          child: Row(
            children: <Widget>[
              Icon(icon, size: 13, color: color.withValues(alpha: 0.8)),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: VboxTypography.s12,
                  fontWeight: FontWeight.w500,
                  color: color,
                ),
              ),
              const Spacer(),
              Icon(
                Icons.chevron_right_rounded,
                size: 14,
                color: color.withValues(alpha: 0.4),
              ),
            ],
          ),
        ),
      ),
    );
    return maybePanelFocusRing(context, row);
  }
}

/// 菜单开关行（图标 + 文案 + 紧凑开关；高 38，对齐 iOS `ToolsToggleRow`）。
class _MenuToggleRow extends StatelessWidget {
  const _MenuToggleRow({
    required this.icon,
    required this.label,
    required this.value,
    this.onChanged,
  });

  final IconData icon;
  final String label;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final bool enabled = onChanged != null;
    final Color color = enabled ? Colors.white : Colors.white38;
    final Widget row = SizedBox(
      height: 38,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: VboxSpacing.sm),
        child: Row(
          children: <Widget>[
            Icon(icon, size: 13, color: color.withValues(alpha: 0.8)),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: VboxTypography.s12,
                  fontWeight: FontWeight.w500,
                  color: color,
                ),
              ),
            ),
            // 紧凑开关：与 iOS CompactToggle（28×16）视觉对齐；仍用
            // Switch 保持无障碍语义与既有测试契约（byType(Switch)）。
            SizedBox(
              width: 36,
              height: 20,
              child: Transform.scale(
                scale: 0.66,
                child: Switch(
                  value: value,
                  onChanged: onChanged,
                  activeThumbColor: Colors.white,
                  activeTrackColor: VboxColors.playerAccentGreen,
                  inactiveThumbColor: Colors.white,
                  inactiveTrackColor: Colors.white24,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    return maybePanelFocusRing(context, row);
  }
}

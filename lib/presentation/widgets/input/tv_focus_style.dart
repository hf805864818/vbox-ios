/// 输入适配 · TV 遥控焦点视觉常量（P0 · 焦点可见性）。
///
/// 规格见 `docs/Flutter_TV遥控全量覆盖与输入修复开发方案_v1.1.md` §三·五：
/// 描边 / 阴影 / 底块一律取 `Theme.of(context).colorScheme.primary`
/// （四皮肤自动适配：light/dark 玫红、frosted 紫、liquid 天蓝），禁止写死白色。
library;

import 'package:flutter/material.dart';

/// TV 焦点视觉常量（描边宽度 / 放大系数 / 过渡时长）。
class TvFocusStyle {
  const TvFocusStyle._();

  /// 卡片 / Tab 描边宽度。
  static const double stroke = 3.0;

  /// 小图标按钮 / 输入框描边宽度。
  static const double strokeSmall = 2.5;

  /// 卡片 / Tab 聚焦放大。
  static const double scale = 1.05;

  /// 小图标按钮聚焦放大。
  static const double scaleSmall = 1.08;

  /// 海报卡 / Banner（大元素）聚焦放大（略低避免抖动）。
  static const double scaleLarge = 1.03;

  /// 焦点态过渡时长（对齐 G-10 10-2 的 150ms 口径，取 120ms）。
  static const Duration duration = Duration(milliseconds: 120);

  /// 主色描边色。
  static Color ring(ColorScheme scheme) => scheme.primary;

  /// 小图标按钮焦点底块（主色 18%）。
  static Color ringSoft(ColorScheme scheme) =>
      scheme.primary.withValues(alpha: 0.18);
}

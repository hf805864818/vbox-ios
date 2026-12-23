/// 首页豆瓣大封面（BannerCarousel）几何口径。
///
/// 真相源：iOS `DoubanHomeView.swift` L181 `let cardHeight: CGFloat = 200`
/// （按 390pt 手机宽度 0.88 视口 → 卡宽 ≈343 校准的固定值）。
/// 桌面端窗口宽度是手机的 3 倍，沿用 200 会变成 5:1 的扁条，故桌面单独
/// 按 **2.6:1** 比例（Banner 横版剧照常用 hero 比例）由视口宽推导高度；
/// Android / iOS / TV（`isDesktop == false`）一律返回 null → 调用方沿用 200。
library;

/// 首页大封面尺寸计算（纯函数，便于单测穷举）。
class DoubanBannerMetrics {
  const DoubanBannerMetrics._();

  /// 移动端基线高度（对齐 iOS `cardHeight = 200`）。
  static const double mobileHeight = 200;

  /// 轮播视口占比（对齐 iOS `cardWidth = geo.size.width * 0.88`）。
  static const double viewportFraction = 0.88;

  /// 桌面端目标宽高比（卡宽 ÷ 高）。
  static const double desktopAspectRatio = 2.6;

  /// 桌面端（自动 / 大屏横屏）高度上限。
  static const double desktopMaxHeight = 460;

  /// 桌面端强制「手机（竖屏）」显示模式时的高度上限。
  static const double desktopPortraitMaxHeight = 260;

  /// 桌面端启用「评分/年份/类型」信息行与放大标题的卡宽阈值。
  static const double wideInfoBreakpoint = 560;

  /// 桌面端列表底部留白（避开悬浮胶囊 TabBar，约 72 高 + 安全余量）。
  static const double desktopListBottomPadding = 92;

  /// 桌面端大封面高度；非桌面或窗口过窄返回 null（调用方沿用 [mobileHeight]）。
  ///
  /// 公式：`clamp(200, viewportW * 0.88 / 2.6, cap)`，
  /// 其中 `cap = portraitMode ? 260 : 460`。
  static double? desktopHeight({
    required bool isDesktop,
    required double viewportW,
    required bool portraitMode,
  }) {
    if (!isDesktop) return null; // Android / iOS / Android TV：保持 iOS 基线 200
    if (!viewportW.isFinite || viewportW <= 0) return null;
    final double cardWidth = viewportW * viewportFraction;
    if (cardWidth < 400) return null; // 窄桌面窗口也退回 200
    final double raw = cardWidth / desktopAspectRatio;
    final double cap =
        portraitMode ? desktopPortraitMaxHeight : desktopMaxHeight;
    if (raw <= mobileHeight) return mobileHeight;
    if (raw >= cap) return cap;
    return raw;
  }

  /// 最终高度：桌面走 [desktopHeight]，否则 200。
  static double heightFor({
    required bool isDesktop,
    required double viewportW,
    required bool portraitMode,
  }) =>
      desktopHeight(
        isDesktop: isDesktop,
        viewportW: viewportW,
        portraitMode: portraitMode,
      ) ??
      mobileHeight;
}

/// 单测：首页豆瓣大封面桌面端自适应高度（DoubanBannerMetrics）。
///
/// 口径：Android / iOS / TV（isDesktop=false）恒返回 null → 调用方沿用
/// iOS 基线 200；桌面端按 2.6:1 由卡宽推导，cap 460（强制竖屏模式 260）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:vbox/presentation/pages/douban/douban_banner_metrics.dart';

void main() {
  group('DoubanBannerMetrics（非桌面 = iOS 基线 200）', () {
    test('Android / iOS：任何宽度都返回 null（沿用 200）', () {
      for (final double w in <double>[320, 390, 430, 600, 800, 1024, 1280]) {
        expect(
          DoubanBannerMetrics.desktopHeight(
            isDesktop: false,
            viewportW: w,
            portraitMode: false,
          ),
          isNull,
          reason: '非桌面 $w 宽不应进入桌面公式',
        );
        expect(
          DoubanBannerMetrics.heightFor(
            isDesktop: false,
            viewportW: w,
            portraitMode: true,
          ),
          DoubanBannerMetrics.mobileHeight,
        );
      }
    });
  });

  group('DoubanBannerMetrics（桌面横屏 2.6:1）', () {
    test('窄窗口（卡宽 < 400）→ null → 200', () {
      expect(
        DoubanBannerMetrics.desktopHeight(
          isDesktop: true,
          viewportW: 400,
          portraitMode: false,
        ),
        isNull,
      );
      expect(
        DoubanBannerMetrics.heightFor(
          isDesktop: true,
          viewportW: 400,
          portraitMode: false,
        ),
        200,
      );
    });

    test('1179 宽窗口 → 卡宽 1037.5 → 高 399（1037.5 / 2.6）', () {
      final double? h = DoubanBannerMetrics.desktopHeight(
        isDesktop: true,
        viewportW: 1179,
        portraitMode: false,
      );
      expect(h, closeTo(1179 * 0.88 / 2.6, 0.001));
      expect(h, closeTo(399.0, 0.5));
    });

    test('1440 宽 → 486 → 封顶 460；1680 → 460', () {
      expect(
        DoubanBannerMetrics.desktopHeight(
          isDesktop: true,
          viewportW: 1440,
          portraitMode: false,
        ),
        460,
      );
      expect(
        DoubanBannerMetrics.desktopHeight(
          isDesktop: true,
          viewportW: 1680,
          portraitMode: false,
        ),
        460,
      );
    });

    test('640 宽窗口 → 卡宽 563 → 216.6（不为负数/小于 200）', () {
      final double? h = DoubanBannerMetrics.desktopHeight(
        isDesktop: true,
        viewportW: 640,
        portraitMode: false,
      );
      expect(h, closeTo(640 * 0.88 / 2.6, 0.001));
      expect(h! > 200, isTrue);
    });
  });

  group('DoubanBannerMetrics（桌面强制竖屏模式上限 260）', () {
    test('1179 宽 + portraitMode → 260 封顶', () {
      expect(
        DoubanBannerMetrics.desktopHeight(
          isDesktop: true,
          viewportW: 1179,
          portraitMode: true,
        ),
        260,
      );
    });

    test('560 宽 + portraitMode → 189.5 → 兜底 200', () {
      expect(
        DoubanBannerMetrics.desktopHeight(
          isDesktop: true,
          viewportW: 560,
          portraitMode: true,
        ),
        200,
      );
    });
  });
}

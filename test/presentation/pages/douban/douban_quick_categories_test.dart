/// UI-A1：豆瓣首页快捷分类胶囊（对齐 iOS `CategoryTilesView`）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:vbox/domain/entities/douban/douban_models.dart';
import 'package:vbox/presentation/pages/douban/douban_quick_categories.dart';
import 'package:vbox/presentation/theme/theme.dart';
import 'package:vbox/presentation/theme/tokens/spacing.dart';
import 'package:vbox/presentation/ui_mode/ui_mode_resolver.dart';

/// 胶囊行宿主。
Widget _host({String? activeType, required ValueChanged<DoubanQuickTile> onTap}) =>
    MaterialApp(
      theme: VboxTheme.build(skin: VboxSkin.light, brightness: Brightness.light),
      home: Scaffold(
        body: DoubanQuickCategories(activeType: activeType, onTileTap: onTap),
      ),
    );

/// 带形态控制器（桌面/横屏）的宿主。
Widget _hostWithForm({
  required UiFormOverride override,
  required bool isDesktop,
  required bool isTv,
}) =>
    ChangeNotifierProvider<UiFormController>.value(
      value: UiFormController(
        env: UiFormEnv(
          override: override,
          isDesktop: isDesktop,
          isTv: isTv,
          hasTouch: !isDesktop,
          hasDpad: isTv,
          hasPointer: isDesktop,
          orientation: Orientation.landscape,
        ),
      ),
      child: _host(activeType: null, onTap: (_) {}),
    );

/// 6 颗胶囊整体的水平中点（取每颗 Semantics 外接矩形的最左/最右）。
double _tilesCenterX(WidgetTester tester) {
  final Finder tiles = find.byWidgetPredicate(
    (Widget w) =>
        w is Semantics &&
        (w.properties.label ?? '').startsWith('快捷分类：'),
  );
  expect(tiles, findsNWidgets(6));
  double left = double.infinity;
  double right = double.negativeInfinity;
  for (int i = 0; i < 6; i++) {
    final Rect r = tester.getRect(tiles.at(i));
    if (r.left < left) left = r.left;
    if (r.right > right) right = r.right;
  }
  return (left + right) / 2;
}

void main() {
  group('DoubanQuickCategories', () {
    test('quickTiles 6 固定项 + 顺序对齐 iOS CategoryTilesView', () {
      // iOS DoubanHomeView.swift L380-L382：movie/tv/variety/top250/animation/hot。
      expect(
        DoubanCategory.quickTiles
            .map((DoubanQuickTile t) => t.category.type)
            .toList(),
        <String>['movie', 'tv', 'variety', 'top250', 'animation', 'hot'],
      );
      expect(
        DoubanCategory.quickTiles.map((DoubanQuickTile t) => t.name).toList(),
        <String>['电影', '剧集', '综艺', '榜单', '动漫', '热门'],
      );
      // 数据映射对齐 iOS fetchDoubanCategoryData 分支。
      expect(DoubanCategory.top250.collectionId, 'movie_top250');
      expect(DoubanCategory.hot.collectionId, 'movie_showing');
      // top250 / hot 不进入分类浏览页现有 5 分类。
      expect(
        DoubanCategory.all.map((DoubanCategory c) => c.type).toList(),
        <String>['movie', 'tv', 'variety', 'animation', 'documentary'],
      );
    });

    testWidgets('渲染 6 个胶囊（emoji + 名称）', (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(activeType: null, onTap: (_) {}),
      );
      expect(find.text('🎬'), findsOneWidget);
      expect(find.text('📺'), findsOneWidget);
      expect(find.text('🎭'), findsOneWidget);
      expect(find.text('🏆'), findsOneWidget);
      expect(find.text('🎨'), findsOneWidget);
      expect(find.text('🔥'), findsOneWidget);
      for (final String name in <String>['电影', '剧集', '综艺', '榜单', '动漫', '热门']) {
        expect(find.text(name), findsOneWidget);
      }
    });

    testWidgets('点击回调带回对应分类', (WidgetTester tester) async {
      DoubanQuickTile? picked;
      await tester.pumpWidget(
        _host(activeType: null, onTap: (DoubanQuickTile t) => picked = t),
      );
      await tester.tap(find.text('榜单'));
      expect(picked?.category.type, 'top250');
      await tester.tap(find.text('热门'));
      expect(picked?.category.type, 'hot');
    });

    testWidgets('选中态：activeType 匹配项白字高亮（对齐 iOS #34C759）',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        _host(activeType: 'movie', onTap: (_) {}),
      );
      await tester.pumpAndSettle();

      Text title = tester.widget<Text>(find.text('电影'));
      expect(title.style?.color, Colors.white, reason: '选中项应为白字');

      title = tester.widget<Text>(find.text('剧集'));
      expect(title.style?.color, isNot(Colors.white), reason: '未选中项应为主题前景色');
    });

    // ─────────── A+B：横屏形态放得下时居中；竖屏保持左起可滚动 ───────────
    group('横屏/桌面/TV 居中（方案 A+B）', () {
      testWidgets('手机竖屏 390×844：不居中，左起 16px 且可横向滚动（原行为）',
          (WidgetTester tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(_host(activeType: null, onTap: (_) {}));
        await tester.pumpAndSettle();

        // 首颗胶囊左缘 = 水平 padding 16。
        final Rect first = tester.getRect(
          find.byWidgetPredicate(
            (Widget w) =>
                w is Semantics &&
                (w.properties.label ?? '') == '快捷分类：电影',
          ),
        );
        expect(first.left, closeTo(VboxSpacing.lg, 0.5));

        // 内容宽 > 视口 → 可横向拖动滚动。
        final Finder scroll = find.byType(SingleChildScrollView);
        final ScrollableState state = tester.state<ScrollableState>(
          find.descendant(
            of: scroll,
            matching: find.byType(Scrollable),
          ),
        );
        expect(state.position.maxScrollExtent > 0, isTrue);
        await tester.drag(scroll, const Offset(-200, 0));
        await tester.pumpAndSettle();
        expect(state.position.pixels > 0, isTrue);
      });

      testWidgets('手机横屏 844×390：整排居中（中点 = 屏宽/2）',
          (WidgetTester tester) async {
        tester.view.physicalSize = const Size(844, 390);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          _hostWithForm(
            override: UiFormOverride.auto,
            isDesktop: false,
            isTv: false,
          ),
        );
        await tester.pumpAndSettle();
        expect(_tilesCenterX(tester), closeTo(844 / 2, 1.0));
      });

      testWidgets('桌面 1179×619：整排居中',
          (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1179, 619);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          _hostWithForm(
            override: UiFormOverride.auto,
            isDesktop: true,
            isTv: false,
          ),
        );
        await tester.pumpAndSettle();
        expect(_tilesCenterX(tester), closeTo(1179 / 2, 1.0));
      });

      testWidgets('TV 1920×1080：整排居中',
          (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1920, 1080);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          _hostWithForm(
            override: UiFormOverride.auto,
            isDesktop: false,
            isTv: true,
          ),
        );
        await tester.pumpAndSettle();
        expect(_tilesCenterX(tester), closeTo(1920 / 2, 1.0));
      });

      testWidgets('桌面强制「手机（竖屏）」显示模式：不居中（左起 16px）',
          (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1179, 619);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          _hostWithForm(
            override: UiFormOverride.portrait,
            isDesktop: true,
            isTv: false,
          ),
        );
        await tester.pumpAndSettle();
        final Rect first = tester.getRect(
          find.byWidgetPredicate(
            (Widget w) =>
                w is Semantics &&
                (w.properties.label ?? '') == '快捷分类：电影',
          ),
        );
        expect(first.left, closeTo(VboxSpacing.lg, 0.5));
      });

      testWidgets('横屏但窗口极窄（内容放不下）：自动退回左起滚动，不溢出',
          (WidgetTester tester) async {
        tester.view.physicalSize = const Size(480, 320);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          _hostWithForm(
            override: UiFormOverride.auto,
            isDesktop: false,
            isTv: false,
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final Rect first = tester.getRect(
          find.byWidgetPredicate(
            (Widget w) =>
                w is Semantics &&
                (w.properties.label ?? '') == '快捷分类：电影',
          ),
        );
        expect(first.left, closeTo(VboxSpacing.lg, 0.5));
      });
    });
  });
}

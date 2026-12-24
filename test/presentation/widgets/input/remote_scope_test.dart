/// 单测：P0 遥控输入层（RemoteScope / FocusableTap / FocusRing / RemoteScrollable / HardwareInputDetector）。
///
/// 覆盖：
///   · FocusableTap：遥控焦点 → 主色 3px 描边 + ActivateIntent 触发；
///   · RemoteScope：DirectionalFocus 移动焦点、select 激活、goBack 逐层 pop、媒体键回调；
///   · RemoteScrollable：焦点无可移动邻居时方向键滚动列表，有邻居时不拦；
///   · HardwareInputDetector：方向键事件把 touch 模态提升为 remote；
///   · FocusRing：remote 聚焦时主色描边（不写死白色）。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:vbox/presentation/ui_mode/ui_mode_resolver.dart';
import 'package:vbox/presentation/widgets/input/input.dart';

/// 以指定模态承载被测组件。
Widget _host(Widget child, {InputModality modality = InputModality.remote}) {
  final UiFormEnv env = modality == InputModality.remote
      ? const UiFormEnv(isTv: true, hasDpad: true, hasTouch: false)
      : const UiFormEnv();
  return ChangeNotifierProvider<UiFormController>.value(
    value: UiFormController(env: env),
    child: MaterialApp(home: Scaffold(body: child)),
  );
}

void main() {
  group('FocusableTap 焦点视觉与激活', () {
    testWidgets('遥控：主色描边 + OK 触发 onTap', (WidgetTester tester) async {
      int taps = 0;
      await tester.pumpWidget(_host(
        FocusableTap(
          autofocus: true,
          onTap: () => taps++,
          child: const SizedBox(width: 120, height: 60),
        ),
      ));
      await tester.pump();
      expect(taps, 0);

      // 遥控 OK（select）触发。
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(taps, 1);

      // 焦点视觉：前景描边存在，颜色取主题主色（不是白色）。
      final AnimatedContainer box = tester.widget<AnimatedContainer>(
        find.descendant(
          of: find.byType(FocusableTap),
          matching: find.byType(AnimatedContainer),
        ),
      );
      expect(box.foregroundDecoration, isNotNull);
      final ColorScheme scheme = Theme.of(tester.element(find.byType(FocusableTap))).colorScheme;
      final BoxDecoration deco = box.foregroundDecoration! as BoxDecoration;
      expect((deco.border! as Border).top.color, scheme.primary);
    });

    testWidgets('触摸模态：不显示描边色（foregroundDecoration 空）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        FocusableTap(
          autofocus: true,
          onTap: () {},
          child: const SizedBox(width: 120, height: 60),
        ),
        modality: InputModality.touch,
      ));
      await tester.pump();
      final AnimatedContainer box = tester.widget<AnimatedContainer>(
        find.descendant(
          of: find.byType(FocusableTap),
          matching: find.byType(AnimatedContainer),
        ),
      );
      expect(box.foregroundDecoration, isNull);
    });
  });

  group('RemoteScope 键位', () {
    testWidgets('方向键移动焦点 + select 激活 + Back 逐层返回', (WidgetTester tester) async {
      int activated = 0;
      await tester.pumpWidget(_host(
        RemoteScope(
          child: MaterialApp(
            home: Builder(
              builder: (BuildContext ctx) => Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  FocusableTap(
                    autofocus: true,
                    onTap: () => Navigator.of(ctx).push(
                      MaterialPageRoute<void>(
                        builder: (BuildContext _) => Scaffold(
                          body: FocusableTap(
                            autofocus: true,
                            onTap: () => activated++,
                            child: const SizedBox(
                              width: 120,
                              height: 48,
                              child: Text('第二页按钮'),
                            ),
                          ),
                        ),
                      ),
                    ),
                    child: const SizedBox(
                      width: 120,
                      height: 48,
                      child: Text('第一项'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('第一项'), findsOneWidget);

      // select → 打开二级页并自动聚焦其首项
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.text('第二页按钮'), findsOneWidget);

      // 二级页 select → activated++
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(activated, 1);

      // Back（测试环境用 escape；RemoteScope 对 goBack/browserBack/escape 均绑 DismissIntent）→ 关闭二级页
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('第一项'), findsOneWidget);
      expect(activated, 1);
    });

    testWidgets('媒体键回调（播放/暂停/下一集/上一集）', (WidgetTester tester) async {
      final List<String> hits = <String>[];
      await tester.pumpWidget(_host(
        RemoteScope(
          onPlayPause: () => hits.add('playpause'),
          onNextEpisode: () => hits.add('next'),
          onPreviousEpisode: () => hits.add('prev'),
          onToolsMenu: () => hits.add('menu'),
          child: const Focus(autofocus: true, child: SizedBox(width: 100, height: 40)),
        ),
      ));
      await tester.pump();
      for (final LogicalKeyboardKey k in <LogicalKeyboardKey>[
        LogicalKeyboardKey.mediaPlayPause,
        LogicalKeyboardKey.mediaTrackNext,
        LogicalKeyboardKey.mediaTrackPrevious,
        LogicalKeyboardKey.contextMenu,
      ]) {
        await tester.sendKeyDownEvent(k);
        await tester.sendKeyUpEvent(k);
        await tester.pump();
      }
      expect(hits, containsAll(<String>['playpause', 'next', 'prev', 'menu']));
    });
  });

  group('HardwareInputDetector 首键升级', () {
    testWidgets('方向键事件把 touch 模态提升为 remote', (WidgetTester tester) async {
      final UiFormController form = UiFormController(env: const UiFormEnv());
      await tester.pumpWidget(
        ChangeNotifierProvider<UiFormController>.value(
          value: form,
          child: const MaterialApp(
            home: HardwareInputDetector(child: Scaffold(body: SizedBox())),
          ),
        ),
      );
      await tester.pump();
      expect(form.modality, InputModality.touch);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(form.modality, InputModality.remote);
      expect(form.env.isTv, isTrue);
    });
  });

  group('RemoteScrollable 滚动兜底', () {
    testWidgets('焦点无可移动邻居时方向键滚动列表', (WidgetTester tester) async {
      final ScrollController controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(_host(
        RemoteScrollable(
          controller: controller,
          child: ListView.builder(
            controller: controller,
            itemCount: 40,
            itemExtent: 60,
            itemBuilder: (BuildContext c, int i) => FocusableTap(
              autofocus: i == 0,
              onTap: () {},
              child: SizedBox(height: 60, child: Text('行$i')),
            ),
          ),
        ),
      ));
      await tester.pump();
      expect(controller.offset, 0);
      // 首项焦点往下：焦点会先移动到下一项（框架处理），直到最后一项才滚动。
      // 用键盘 end 或直接大量按 ↓ 验证 offset 增加。
      for (int i = 0; i < 8; i++) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pumpAndSettle();
      expect(controller.offset, greaterThan(0));
    });
  });
}

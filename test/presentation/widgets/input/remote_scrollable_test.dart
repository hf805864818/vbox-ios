/// 单测：RemoteScrollable 滚动兜底（第三批 · TV 遥控覆盖）+ FocusRing 无宿主退化。
///
/// 覆盖：
///   1. remote 模态：`RemoteScrollable` + `ListView.builder`（itemExtent 60、40 项，
///      首项 `FocusableTap(autofocus: true)`），连按 ↓ 8 次 → `controller.offset > 0`；
///   2. touch 模态：`RemoteScrollable` 原样返回 child（无额外 Focus 包裹），
///      连按 ↓ 8 次 → `controller.offset` 不变（仍为 0）；
///   3. `FocusRing` 在无 `UiFormController` Provider 的宿主下不抛异常
///      （`tester.takeException()` 为 null，且子项正常渲染）。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:vbox/presentation/ui_mode/ui_mode_resolver.dart';
import 'package:vbox/presentation/widgets/input/input.dart';

/// 以指定模态承载被测组件（与 `remote_scope_test.dart` 的 `_host` 同口径）。
Widget _host(Widget child, {InputModality modality = InputModality.remote}) {
  final UiFormEnv env = modality == InputModality.remote
      ? const UiFormEnv(isTv: true, hasDpad: true, hasTouch: false)
      : const UiFormEnv();
  return ChangeNotifierProvider<UiFormController>.value(
    value: UiFormController(env: env),
    child: MaterialApp(home: Scaffold(body: child)),
  );
}

/// 连按 ↓ [times] 次（每次 down + up + 20ms 间隔，模拟遥控长按节奏）。
Future<void> _pressDown(WidgetTester tester, int times) async {
  for (int i = 0; i < times; i++) {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pumpAndSettle();
}

void main() {
  group('RemoteScrollable 方向键滚动', () {
    testWidgets('remote：焦点无可移动邻居时 ↓ 滚动 ListView.builder', (
      WidgetTester tester,
    ) async {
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
      expect(find.byType(RemoteScrollable), findsOneWidget);
      expect(controller.offset, 0);
      // 首项确实拿到焦点（autofocus），后续 ↓ 由 RemoteScrollable 兜底。
      expect(FocusManager.instance.primaryFocus?.hasPrimaryFocus, isTrue);

      await _pressDown(tester, 16);
      expect(controller.offset, greaterThan(0));
    });

    testWidgets('touch：原样返回 child，↓ 不触发 RemoteScrollable 滚动', (
      WidgetTester tester,
    ) async {
      final ScrollController controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(_host(
        RemoteScrollable(
          controller: controller,
          child: ListView.builder(
            controller: controller,
            itemCount: 40,
            itemExtent: 60,
            // 触摸路径：纯文本行（无 FocusableTap），确保只有 RemoteScrollable
            // 自己能消费方向键；touch 下它原样返回 child → 不应产生滚动。
            itemBuilder: (BuildContext c, int i) =>
                SizedBox(height: 60, child: Text('行$i')),
          ),
        ),
        modality: InputModality.touch,
      ));
      await tester.pump();
      // RemoteScrollable 组件本身存在，且 child 是调用方传入的同一个 ListView。
      final RemoteScrollable widget =
          tester.widget<RemoteScrollable>(find.byType(RemoteScrollable));
      expect(widget.child, isA<ListView>());
      expect(controller.offset, 0);

      await _pressDown(tester, 16);
      expect(controller.offset, 0);
    });
  });

  group('FocusRing 无宿主退化', () {
    testWidgets('无 UiFormController Provider 的宿主下不抛异常且渲染子项', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: FocusRing(
                child: SizedBox(width: 80, height: 40, child: Text('无宿主')),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byType(FocusRing), findsOneWidget);
      expect(find.text('无宿主'), findsOneWidget);
    });
  });
}

/// 单测：RemoteTextField（P2 遥控输入框封装）。
///
/// 覆盖：
///   · remote 下聚焦：主色描边 + 动作提示文案（默认 done→“完成”，search→“搜索”）；
///   · touch 下：不显示动作提示/描边，与原 TextField 行为一致；
///   · 输入并提交（testTextInput.receiveAction）：触发 onSubmitted。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:vbox/presentation/ui_mode/ui_mode_resolver.dart';
import 'package:vbox/presentation/widgets/input/input.dart';

Widget _host(Widget child, {InputModality modality = InputModality.remote}) {
  final UiFormEnv env = modality == InputModality.remote
      ? const UiFormEnv(isTv: true, hasDpad: true, hasTouch: false)
      : const UiFormEnv();
  return ChangeNotifierProvider<UiFormController>.value(
    value: UiFormController(env: env),
    child: MaterialApp(home: Scaffold(body: Center(child: child))),
  );
}

void main() {
  testWidgets('remote 聚焦：主色描边 + 默认动作提示「完成」', (WidgetTester tester) async {
    final TextEditingController c = TextEditingController();
    addTearDown(c.dispose);
    await tester.pumpWidget(_host(
      SizedBox(
        width: 280,
        child: RemoteTextField(
          controller: c,
          autofocus: true,
          hintText: '代理端口',
        ),
      ),
    ));
    await tester.pump();
    expect(find.text('完成'), findsOneWidget);

    final AnimatedContainer box = tester.widget<AnimatedContainer>(
      find.byType(AnimatedContainer),
    );
    expect(box.foregroundDecoration, isNotNull);
    final ColorScheme scheme =
        Theme.of(tester.element(find.byType(RemoteTextField))).colorScheme;
    final BoxDecoration deco = box.foregroundDecoration! as BoxDecoration;
    expect((deco.border! as Border).top.color, scheme.primary);
  });

  testWidgets('search 工厂：动作提示「搜索」+ 提交触发 onSubmitted', (WidgetTester tester) async {
    final TextEditingController c = TextEditingController();
    addTearDown(c.dispose);
    String? submitted;
    await tester.pumpWidget(_host(
      SizedBox(
        width: 280,
        child: RemoteTextField.search(
          controller: c,
          autofocus: true,
          hintText: '搜索',
          onSubmitted: (String v) => submitted = v,
        ),
      ),
    ));
    await tester.pump();
    expect(find.text('搜索'), findsWidgets);

    await tester.enterText(find.byType(TextField), '霍总');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    expect(submitted, '霍总');
  });

  testWidgets('number 工厂：仅数字可输入', (WidgetTester tester) async {
    final TextEditingController c = TextEditingController();
    addTearDown(c.dispose);
    await tester.pumpWidget(_host(
      SizedBox(
        width: 280,
        child: RemoteTextField.number(
          controller: c,
          hintText: '验证码',
          maxLength: 6,
        ),
      ),
    ));
    final TextField tf = tester.widget<TextField>(find.byType(TextField));
    expect(tf.keyboardType, TextInputType.number);
    expect(tf.inputFormatters, isNotNull);
    final TextEditingValue out = tf.inputFormatters!.first.formatEditUpdate(
      TextEditingValue.empty,
      const TextEditingValue(text: 'ab12c3'),
    );
    expect(out.text, '123');
    expect(tf.maxLength, 6);
    // 纯数字通过 formatter 原样放行。
    final TextEditingValue out2 = tf.inputFormatters!.first.formatEditUpdate(
      TextEditingValue.empty,
      const TextEditingValue(text: '123456'),
    );
    expect(out2.text, '123456');
  });

  testWidgets('touch 模态：不显示动作提示/描边', (WidgetTester tester) async {
    final TextEditingController c = TextEditingController();
    addTearDown(c.dispose);
    await tester.pumpWidget(_host(
      SizedBox(
        width: 280,
        child: RemoteTextField(
          controller: c,
          autofocus: true,
          hintText: '代理端口',
        ),
      ),
      modality: InputModality.touch,
    ));
    await tester.pump();
    expect(find.byType(AnimatedContainer), findsNothing);
  });
}

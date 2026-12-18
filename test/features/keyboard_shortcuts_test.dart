import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/features/keyboard_shortcuts.dart';

void main() {
  testWidgets('EscapeShortcut 在 IME 组合输入时透传且不吞键，组合结束后正常触发', (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    var escapeCount = 0;
    var parentSawEscapeDown = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Focus(
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape) {
              parentSawEscapeDown++;
            }
            return KeyEventResult.ignored;
          },
          child: Scaffold(
            body: EscapeShortcut(
              onEscape: () => escapeCount++,
              child: TextField(controller: controller, autofocus: true),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    controller.value = const TextEditingValue(
      text: 'ni',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    );
    await tester.pump();
    expect(isTextInputComposing(), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(escapeCount, 0);
    // The parent Focus directly outside EscapeShortcut receives Escape, proving
    // EscapeShortcut returned KeyEventResult.ignored (did not swallow it).
    expect(parentSawEscapeDown, 1);

    // Collapsed composing range is inactive and allows Escape to run.
    controller.value = const TextEditingValue(
      text: '你',
      selection: TextSelection.collapsed(offset: 1),
      composing: TextRange.collapsed(1),
    );
    await tester.pump();
    expect(isTextInputComposing(), isFalse);

    final handledAfterCollapse = await tester.sendKeyEvent(
      LogicalKeyboardKey.escape,
    );
    await tester.pump();
    expect(handledAfterCollapse, isTrue);
    expect(escapeCount, 1);
    expect(parentSawEscapeDown, 1);

    // Empty composing range with a modifier key does not match bare Escape.
    controller.value = const TextEditingValue(
      text: '你',
      selection: TextSelection.collapsed(offset: 1),
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(escapeCount, 1);
    expect(parentSawEscapeDown, 2);

    // KeyRepeatEvent for Escape (e.g. holding Escape past IME cancel) is ignored.
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(escapeCount, 1);
  });

  testWidgets('EscapeShortcut 在 onEscape 为 null 时不吞 Escape', (tester) async {
    var parentSawEscapeDown = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Focus(
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape) {
              parentSawEscapeDown++;
            }
            return KeyEventResult.ignored;
          },
          child: const Scaffold(
            body: EscapeShortcut(
              onEscape: null,
              child: Focus(autofocus: true, child: SizedBox.expand()),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final handled = await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(handled, isFalse);
    expect(parentSawEscapeDown, 1);
  });
}

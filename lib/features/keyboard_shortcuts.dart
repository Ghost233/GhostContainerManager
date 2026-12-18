/// Shared keyboard shortcut helpers for feature pages.
library;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const SingleActivator _escapeActivator = SingleActivator(
  LogicalKeyboardKey.escape,
  includeRepeats: false,
);

/// Returns whether [controller] or the currently focused [EditableText] has an
/// active, non-collapsed IME composing region.
bool isTextInputComposing([TextEditingController? controller]) {
  final controllerComposing = controller?.value.composing;
  if (controllerComposing != null &&
      controllerComposing.isValid &&
      !controllerComposing.isCollapsed) {
    return true;
  }
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null || !context.mounted) return false;
  final editable = switch (context) {
    StatefulElement(:final EditableTextState state) => state,
    _ => context.findAncestorStateOfType<EditableTextState>(),
  };
  final focusedComposing = editable?.textEditingValue.composing;
  return focusedComposing != null &&
      focusedComposing.isValid &&
      !focusedComposing.isCollapsed;
}

/// Handles a bare `Escape` key event and returns [KeyEventResult.ignored] when
/// [onEscape] is `null` or an IME composition is active so the event passes
/// through to the platform input method.
KeyEventResult handleEscapeKeyEvent(KeyEvent event, VoidCallback? onEscape) {
  if (onEscape == null ||
      !_escapeActivator.accepts(event, HardwareKeyboard.instance) ||
      isTextInputComposing()) {
    return KeyEventResult.ignored;
  }
  onEscape();
  return KeyEventResult.handled;
}

/// Listens for bare `Escape` without stealing focus or swallowing the event
/// while an IME composition is active.
class EscapeShortcut extends StatelessWidget {
  const EscapeShortcut({
    super.key,
    required this.onEscape,
    required this.child,
  });

  final VoidCallback? onEscape;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => handleEscapeKeyEvent(event, onEscape),
      child: child,
    );
  }
}

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// The window's visual preferences, backed by the macOS app's UserDefaults.
class DesktopLayout extends ChangeNotifier {
  DesktopLayout({this.channel = const MethodChannel('gcm/desktop_layout')}) {
    channel.setMethodCallHandler((call) async {
      if (call.method != 'accentChanged' || _disposed) return;
      _setAccent(call.arguments);
    });
  }

  final MethodChannel channel;
  final Map<String, Object?> _values = {};
  bool _disposed = false;
  final _accent = ValueNotifier<Color?>(null);

  ValueListenable<Color?> get accent => _accent;
  bool get sidebarCollapsed => _values['sidebarCollapsed'] == true;
  bool get stoppedExpanded => _values['stoppedExpanded'] == true;
  double get sidebarWidth => _width('sidebarWidth', 192, 160, 280);
  double listWidth(String page) => _width('list.$page', 340, 280, 680);

  Set<String> resourceDisclosure(String page) {
    final value = _values['resourceDisclosure.$page'];
    return value is List ? value.whereType<String>().toSet() : {};
  }

  void setResourceDisclosure(String page, Set<String> collapsed) =>
      _set('resourceDisclosure.$page', collapsed.toList());

  Set<String> kubernetesDisclosure(String targetId) {
    final value = _values['kubernetesDisclosure.$targetId'];
    return value is List ? value.whereType<String>().toSet() : {};
  }

  void setKubernetesDisclosure(String targetId, Set<String> keys) =>
      _set('kubernetesDisclosure.$targetId', keys.toList());

  double _width(String key, double fallback, double min, double max) {
    final value = _values[key];
    return value is num && value.isFinite
        ? value.toDouble().clamp(min, max)
        : fallback;
  }

  Future<void> restore() async {
    try {
      final result = await channel.invokeMapMethod<String, Object?>('load');
      if (_disposed || result == null) return;
      final values = result['preferences'];
      if (values is Map) {
        for (final entry in values.entries) {
          final key = entry.key;
          if (key is String) _values.putIfAbsent(key, () => entry.value);
        }
      }
      _setAccent(result['accent']);
      notifyListeners();
    } on MissingPluginException {
      // Widget tests and non-macOS hosts use in-memory preferences.
    } on PlatformException catch (error) {
      debugPrint('Cannot restore desktop layout: ${error.message}');
    }
  }

  void _setAccent(Object? value) {
    _accent.value = value is int ? Color(value) : null;
  }

  void setSidebarCollapsed(bool value) => _set('sidebarCollapsed', value);
  void setStoppedExpanded(bool value) => _set('stoppedExpanded', value);
  void setSidebarWidth(double value) =>
      _set('sidebarWidth', value.clamp(160.0, 280.0));
  void setListWidth(String page, double value) =>
      _set('list.$page', value.clamp(280.0, 680.0));

  void reset() {
    _values.clear();
    notifyListeners();
    unawaited(_persist());
  }

  void _set(String key, Object value) {
    _values[key] = value;
    notifyListeners();
    unawaited(_persist());
  }

  Future<void> _persist() async {
    try {
      await channel.invokeMethod<void>(
        'save',
        Map<String, Object?>.of(_values),
      );
    } on MissingPluginException {
      // The in-memory value still applies to the active window.
    } on PlatformException catch (error) {
      debugPrint('Cannot save desktop layout: ${error.message}');
    }
  }

  @override
  void dispose() {
    _disposed = true;
    channel.setMethodCallHandler(null);
    _accent.dispose();
    super.dispose();
  }
}

/// Draggable split boundary with keyboard equivalents.
class PaneDivider extends StatefulWidget {
  const PaneDivider({super.key, required this.label, required this.onResize});

  final String label;
  final ValueChanged<double> onResize;

  @override
  State<PaneDivider> createState() => _PaneDividerState();
}

class _PaneDividerState extends State<PaneDivider> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      label: widget.label,
      onIncrease: () => widget.onResize(16),
      onDecrease: () => widget.onResize(-16),
      child: Focus(
        onFocusChange: (value) => setState(() => _focused = value),
        onKeyEvent: (_, event) {
          if (event is KeyUpEvent) return KeyEventResult.ignored;
          final key = event.logicalKey;
          if (key != LogicalKeyboardKey.arrowLeft &&
              key != LogicalKeyboardKey.arrowRight) {
            return KeyEventResult.ignored;
          }
          widget.onResize(key == LogicalKeyboardKey.arrowLeft ? -16 : 16);
          return KeyEventResult.handled;
        },
        child: MouseRegion(
          cursor: SystemMouseCursors.resizeLeftRight,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragUpdate: (details) =>
                widget.onResize(details.delta.dx),
            child: SizedBox(
              width: 8,
              child: VerticalDivider(
                width: 8,
                thickness: _focused ? 2 : 1,
                color: _focused
                    ? theme.colorScheme.primary
                    : theme.dividerColor,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

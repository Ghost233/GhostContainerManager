import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// The window's visual preferences, backed by the macOS app's UserDefaults.
class DesktopLayout extends ChangeNotifier {
  DesktopLayout({this.channel = const MethodChannel('gcm/desktop_layout')}) {
    channel.setMethodCallHandler((call) async {
      if (_disposed) return;
      if (call.method == 'accentChanged') {
        _setAccent(call.arguments);
      } else if (call.method == 'appearanceChanged' && call.arguments is Map) {
        _applyAppearanceMap(call.arguments as Map);
      }
    });
  }

  final MethodChannel channel;
  final Map<String, Object?> _values = {};
  bool _disposed = false;
  Timer? _persistTimer;
  bool _dirty = false;
  final _accent = ValueNotifier<Color?>(null);
  final _themeMode = ValueNotifier<ThemeMode>(ThemeMode.system);
  final _windowVisible = ValueNotifier<bool>(true);
  final _windowKey = ValueNotifier<bool>(true);
  final _highContrast = ValueNotifier<bool>(false);
  final _reduceTransparency = ValueNotifier<bool>(false);

  ValueListenable<Color?> get accent => _accent;
  ValueListenable<ThemeMode> get themeMode => _themeMode;
  ValueListenable<bool> get windowVisible => _windowVisible;
  ValueListenable<bool> get windowKey => _windowKey;
  ValueListenable<bool> get highContrast => _highContrast;
  ValueListenable<bool> get reduceTransparency => _reduceTransparency;

  bool get sidebarCollapsed => _values['sidebarCollapsed'] == true;
  bool get stoppedExpanded => _values['stoppedExpanded'] == true;
  double get sidebarWidth => _width('sidebarWidth', 192, 160, 280);
  double listWidth(String page) => _width('list.$page', 340, 280, 680);

  Set<String> resourceDisclosure(String page) {
    final value = _values['resourceDisclosure.$page'];
    return value is List ? value.whereType<String>().toSet() : {};
  }

  void setResourceDisclosure(String page, Set<String> collapsed) =>
      _setImmediate('resourceDisclosure.$page', collapsed.toList());

  Set<String> kubernetesDisclosure(String targetId) {
    final value = _values['kubernetesDisclosure.$targetId'];
    return value is List ? value.whereType<String>().toSet() : {};
  }

  void setKubernetesDisclosure(String targetId, Set<String> keys) =>
      _setImmediate('kubernetesDisclosure.$targetId', keys.toList());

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
      _syncThemeModeFromValues();
      _applyAppearanceMap(result);
      notifyListeners();
    } on MissingPluginException {
      // Widget tests and non-macOS hosts use in-memory preferences.
    } on PlatformException catch (error) {
      debugPrint('Cannot restore desktop layout: ${error.message}');
    }
  }

  void _syncThemeModeFromValues() {
    final raw = _values['themeMode'];
    _themeMode.value = switch (raw) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
  }

  void _applyAppearanceMap(Map<Object?, Object?> map) {
    if (map.containsKey('accent')) _setAccent(map['accent']);
    if (map['highContrast'] case final bool hc) _highContrast.value = hc;
    if (map['reduceTransparency'] case final bool rt) {
      _reduceTransparency.value = rt;
    }
    if (map['windowKey'] case final bool wk) _windowKey.value = wk;
    if (map['windowVisible'] case final bool wv) _windowVisible.value = wv;
  }

  void _setAccent(Object? value) {
    _accent.value = value is int ? Color(value) : null;
  }

  void setThemeMode(ThemeMode mode) {
    if (_themeMode.value == mode && _values['themeMode'] == mode.name) return;
    _themeMode.value = mode;
    _setImmediate('themeMode', mode.name);
  }

  void setSidebarCollapsed(bool value) =>
      _setImmediate('sidebarCollapsed', value);
  void setStoppedExpanded(bool value) =>
      _setImmediate('stoppedExpanded', value);
  void setSidebarWidth(double value) =>
      _set('sidebarWidth', value.clamp(160.0, 280.0));
  void setListWidth(String page, double value) =>
      _set('list.$page', value.clamp(280.0, 680.0));

  void reset() {
    _values.removeWhere((key, _) => key != 'themeMode');
    notifyListeners();
    _flushPersist();
  }

  void _setImmediate(String key, Object value) {
    _values[key] = value;
    notifyListeners();
    _dirty = true;
    _flushPersist();
  }

  void _set(String key, Object value) {
    _values[key] = value;
    notifyListeners();
    _schedulePersist();
  }

  void _schedulePersist() {
    _dirty = true;
    _persistTimer?.cancel();
    _persistTimer = Timer(const Duration(milliseconds: 250), _flushPersist);
  }

  void _flushPersist() {
    _persistTimer?.cancel();
    _persistTimer = null;
    if (!_dirty && _values.isEmpty) return;
    _dirty = false;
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
    if (_disposed) return;
    _disposed = true;
    if (_dirty) {
      _flushPersist();
    } else {
      _persistTimer?.cancel();
      _persistTimer = null;
    }
    channel.setMethodCallHandler(null);
    _accent.dispose();
    _themeMode.dispose();
    _windowVisible.dispose();
    _windowKey.dispose();
    _highContrast.dispose();
    _reduceTransparency.dispose();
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
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final active = _focused || _hovered;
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
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragUpdate: (details) =>
                widget.onResize(details.delta.dx),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: _focused
                    ? theme.colorScheme.primary.withValues(alpha: 0.14)
                    : null,
              ),
              child: SizedBox(
                width: 7,
                child: Center(
                  child: Container(
                    width: active ? 2 : 1,
                    color: _focused
                        ? theme.colorScheme.primary
                        : _hovered
                        ? theme.colorScheme.primary.withValues(alpha: 0.7)
                        : theme.dividerColor,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

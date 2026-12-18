/// Native menu-bar state and preferences, backed by the shared container
/// Service. Swift renders this state and sends user actions back over the same
/// channel; it never invokes container lifecycle operations itself.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../services/container_models.dart';
import '../services/container_service.dart';

const List<String> kDefaultStartPages = <String>[
  '容器',
  '管理目录',
  'Compose 项目',
  '镜像',
  '数据卷与挂载',
  '网络',
  'Kubernetes',
  '资源回收',
  '运行时',
  'MCP',
  '设置',
];

String normalizeStartPageName(String page) => switch (page) {
  '项目' => '管理目录',
  '挂载' => '数据卷与挂载',
  _ => page,
};

class MenuBarPreferences {
  const MenuBarPreferences({this.visible = true, this.defaultStartPage = '容器'});

  final bool visible;
  final String defaultStartPage;
}

class MenuBarContainer {
  const MenuBarContainer({required this.id, required this.image});

  factory MenuBarContainer.fromSnapshot(ContainerSnapshotInfo snapshot) =>
      MenuBarContainer(id: snapshot.id, image: snapshot.image);

  final String id;
  final String image;

  Map<String, Object?> toMap() => <String, Object?>{'id': id, 'image': image};
}

enum MenuBarActionType {
  openMainWindow,
  openSettings,
  showContainers,
  stopContainer,
}

class MenuBarAction {
  const MenuBarAction(this.type, {this.containerId});

  final MenuBarActionType type;
  final String? containerId;
}

abstract interface class MenuBarChannel {
  Stream<MenuBarAction> get actions;

  Future<MenuBarPreferences> loadPreferences();

  Future<void> setVisible(bool visible);

  Future<void> showWindow();

  Future<void> setDefaultStartPage(String page);

  Future<void> updateContainers(
    List<MenuBarContainer> containers,
    int totalRunning,
  );

  void dispose();
}

final class MethodChannelMenuBarChannel implements MenuBarChannel {
  MethodChannelMenuBarChannel({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('gcm/menu_bar') {
    _channel.setMethodCallHandler(_handleAction);
  }

  final MethodChannel _channel;
  final StreamController<MenuBarAction> _actions =
      StreamController<MenuBarAction>.broadcast();

  @override
  Stream<MenuBarAction> get actions => _actions.stream;

  @override
  Future<MenuBarPreferences> loadPreferences() async {
    final result = await _channel.invokeMapMethod<String, Object?>(
      'getPreferences',
    );
    final rawPage = result?['defaultStartPage'];
    final page = rawPage is String ? normalizeStartPageName(rawPage) : null;
    return MenuBarPreferences(
      visible: result?['visible'] as bool? ?? true,
      defaultStartPage: page != null && kDefaultStartPages.contains(page)
          ? page
          : '容器',
    );
  }

  @override
  Future<void> showWindow() => _channel.invokeMethod<void>('showWindow');

  @override
  Future<void> setVisible(bool visible) {
    return _channel.invokeMethod<void>('setVisible', <String, Object?>{
      'visible': visible,
    });
  }

  @override
  Future<void> setDefaultStartPage(String page) {
    return _channel.invokeMethod<void>('setDefaultStartPage', <String, Object?>{
      'page': page,
    });
  }

  @override
  Future<void> updateContainers(
    List<MenuBarContainer> containers,
    int totalRunning,
  ) {
    return _channel.invokeMethod<void>('updateContainers', <String, Object?>{
      'containers': containers.map((item) => item.toMap()).toList(),
      'totalRunning': totalRunning,
    });
  }

  Future<void> _handleAction(MethodCall call) async {
    final arguments = call.arguments;
    final id = arguments is Map ? arguments['id'] as String? : null;
    final type = switch (call.method) {
      'openMainWindow' => MenuBarActionType.openMainWindow,
      'openSettings' => MenuBarActionType.openSettings,
      'showContainers' => MenuBarActionType.showContainers,
      'stopContainer' when id != null && id.isNotEmpty =>
        MenuBarActionType.stopContainer,
      _ => null,
    };
    if (type != null && !_actions.isClosed) {
      _actions.add(MenuBarAction(type, containerId: id));
    }
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    unawaited(_actions.close());
  }
}

class MenuBarController extends ChangeNotifier {
  factory MenuBarController({
    required ContainerService containers,
    MenuBarChannel? channel,
  }) {
    return MenuBarController._(
      containers,
      channel ?? MethodChannelMenuBarChannel(),
    );
  }

  MenuBarController._(this._containers, this._channel);

  static const int maxVisibleContainers = 5;

  final ContainerService _containers;
  final MenuBarChannel _channel;
  final StreamController<String> _navigation =
      StreamController<String>.broadcast();
  final StreamController<String> _containerNavigation =
      StreamController<String>.broadcast();
  final StreamController<String> _actionErrors =
      StreamController<String>.broadcast();

  StreamSubscription<List<ContainerSnapshotInfo>>? _snapshotSubscription;
  StreamSubscription<Map<String, ContainerActivity>>? _activitySubscription;
  StreamSubscription<MenuBarAction>? _actionSubscription;
  List<MenuBarContainer> _runningContainers = const <MenuBarContainer>[];
  int _totalRunning = 0;
  bool _visible = true;
  String _defaultStartPage = '容器';
  String? _lastError;
  bool _initialized = false;
  bool _disposed = false;

  List<MenuBarContainer> get runningContainers => _runningContainers;
  int get totalRunning => _totalRunning;
  bool get visible => _visible;
  String get defaultStartPage => _defaultStartPage;
  String? get lastError => _lastError;
  Stream<String> get navigationRequests => _navigation.stream;
  Stream<String> get containerNavigationRequests => _containerNavigation.stream;
  Stream<String> get actionErrors => _actionErrors.stream;

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    _snapshotSubscription = _containers.snapshots.listen(
      (_) => _syncContainers(),
    );
    _activitySubscription = _containers.activityChanges.listen(
      (_) => _syncContainers(),
    );
    _actionSubscription = _channel.actions.listen(_handleAction);
    try {
      final preferences = await _channel.loadPreferences();
      if (_disposed) return;
      _visible = preferences.visible;
      _defaultStartPage = normalizeStartPageName(preferences.defaultStartPage);
    } on PlatformException catch (error) {
      _lastError = error.message;
    } on MissingPluginException {
      // Widget tests and non-macOS hosts have no status-item implementation.
    }
    if (_disposed) return;
    unawaited(_refreshContainersSafely());
    _syncContainers();
  }

  Future<void> _refreshContainersSafely() async {
    try {
      await _containers.refresh();
    } catch (error) {
      if (!_disposed && !_actionErrors.isClosed) {
        _actionErrors.add('刷新容器失败：$error');
      }
    }
  }

  Future<void> showWindow() async {
    try {
      await _channel.showWindow();
    } on MissingPluginException {
      // Widget tests and non-macOS hosts have no native window.
    }
  }

  bool _savingPreferences = false;
  bool get savingPreferences => _savingPreferences;

  Future<void> setVisible(bool value) async {
    if (_savingPreferences || _visible == value) return;
    final previous = _visible;
    _visible = value;
    await _savePreference(
      label: '菜单栏图标',
      write: () => _channel.setVisible(value),
      matches: (preferences) => preferences.visible == value,
      rollback: () => _visible = previous,
    );
  }

  Future<void> setDefaultStartPage(String value) async {
    final normalized = normalizeStartPageName(value);
    if (!kDefaultStartPages.contains(normalized)) {
      throw ArgumentError.value(value, 'value', 'Unsupported start page');
    }
    if (_savingPreferences || _defaultStartPage == normalized) return;
    final previous = _defaultStartPage;
    _defaultStartPage = normalized;
    await _savePreference(
      label: '默认启动页',
      write: () => _channel.setDefaultStartPage(normalized),
      matches: (preferences) =>
          normalizeStartPageName(preferences.defaultStartPage) == normalized,
      rollback: () => _defaultStartPage = previous,
    );
  }

  Future<void> _savePreference({
    required String label,
    required Future<void> Function() write,
    required bool Function(MenuBarPreferences) matches,
    required VoidCallback rollback,
  }) async {
    _savingPreferences = true;
    _lastError = null;
    if (!_disposed) notifyListeners();
    var written = false;
    try {
      await write();
      written = true;
      final preferences = await _channel.loadPreferences();
      _visible = preferences.visible;
      _defaultStartPage = normalizeStartPageName(preferences.defaultStartPage);
      if (!matches(preferences)) _lastError = '$label的读回值与请求不一致';
    } catch (error) {
      rollback();
      _lastError = written ? '无法读回$label：$error' : '无法保存$label：$error';
    } finally {
      _savingPreferences = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> stopContainer(String id) async {
    try {
      await _containers.stop(id);
    } catch (error) {
      if (!_disposed && !_actionErrors.isClosed) {
        _actionErrors.add('停止容器 $id 失败：$error');
      }
    }
  }

  void _syncContainers() {
    if (_disposed) return;
    final running = _containers.currentContainers
        .where(
          (container) =>
              container.state == ContainerState.running &&
              _containers.activityFor(container.id) == null,
        )
        .toList(growable: false);
    _totalRunning = running.length;
    _runningContainers = List<MenuBarContainer>.unmodifiable(
      running.take(maxVisibleContainers).map(MenuBarContainer.fromSnapshot),
    );
    notifyListeners();
    unawaited(_pushContainers());
  }

  Future<void> _pushContainers() async {
    try {
      await _channel.updateContainers(_runningContainers, _totalRunning);
    } on MissingPluginException {
      // See initialize(): the Dart state remains testable without AppKit.
    } on PlatformException catch (error) {
      if (!_disposed && !_actionErrors.isClosed) {
        _actionErrors.add(error.message ?? '更新菜单栏容器失败');
      }
    }
  }

  void _handleAction(MenuBarAction action) {
    switch (action.type) {
      case MenuBarActionType.openMainWindow:
        break; // AppKit has already activated and ordered the window front.
      case MenuBarActionType.openSettings:
        if (!_navigation.isClosed) _navigation.add('设置');
      case MenuBarActionType.showContainers:
        if (!_navigation.isClosed) _navigation.add('容器');
        final id = action.containerId;
        if (id != null && id.isNotEmpty && !_containerNavigation.isClosed) {
          _containerNavigation.add(id);
        }
      case MenuBarActionType.stopContainer:
        final id = action.containerId;
        if (id != null) unawaited(stopContainer(id));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_snapshotSubscription?.cancel());
    unawaited(_activitySubscription?.cancel());
    unawaited(_actionSubscription?.cancel());
    _channel.dispose();
    unawaited(_navigation.close());
    unawaited(_containerNavigation.close());
    unawaited(_actionErrors.close());
    super.dispose();
  }
}

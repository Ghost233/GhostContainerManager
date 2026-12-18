library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../features/compose/compose_page.dart';
import '../features/containers/containers_page.dart';
import '../features/images/images_page.dart';
import '../features/kubernetes/kubernetes_page.dart';
import '../features/mounts/mounts_page.dart';
import '../features/networks/networks_page.dart';
import '../features/projects/directory_cleanup_preview_dialog.dart';
import '../features/projects/management_directories_page.dart';
import '../features/projects/reclamation_page.dart';
import '../features/settings/mcp_settings_controller.dart';
import '../features/settings/settings_page.dart';
import '../features/system/readiness_controller.dart';
import '../features/system/runtime_page.dart';
import '../services/compose_service.dart';
import '../services/container_models.dart';
import '../services/container_service.dart';
import '../services/image_service.dart';
import '../services/kubernetes_service.dart';
import '../services/mount_service.dart';
import '../services/network_service.dart';
import '../services/project_service.dart';
import '../services/registry_service.dart';
import '../services/resource_events.dart';
import '../services/system_service.dart';
import '../ui/colors.dart';
import '../ui/components.dart';
import '../ui/desktop_layout.dart';
import 'menu_bar_controller.dart';
import 'quick_jump_palette.dart';
import 'refresh_scope.dart';

/// 内部路由枚举，替代易漂移的中文字符串硬编码。
enum GcmRoute {
  containers('容器', Icons.inventory_2_outlined),
  directories('管理目录', Icons.folder_outlined),
  compose('Compose 项目', Icons.widgets_outlined),
  images('镜像', Icons.layers_outlined),
  mounts('数据卷与挂载', Icons.storage_outlined),
  networks('网络', Icons.hub_outlined),
  runtime('运行时', Icons.memory_outlined),
  settings('设置', Icons.settings_outlined),
  mcp('MCP', Icons.cable_outlined),
  kubernetes('Kubernetes', Icons.account_tree_outlined),
  reclamation('资源回收', Icons.delete_sweep_outlined);

  const GcmRoute(this.label, this.icon);

  final String label;
  final IconData icon;

  static GcmRoute? fromName(String name) {
    final normalized = normalizeStartPageName(name);
    for (final route in GcmRoute.values) {
      if (route.label == normalized || route.name == name) return route;
    }
    return null;
  }
}

/// 主窗口侧栏导航项（与 [GcmRoute.values] 顺序一致，兼容已有调用方）。
const List<String> kSidebarItems = [
  '容器',
  '管理目录',
  'Compose 项目',
  '镜像',
  '数据卷与挂载',
  '网络',
  '运行时',
  '设置',
  'MCP',
  'Kubernetes',
  '资源回收',
];

class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.readiness,
    required this.mcp,
    required this.menuBar,
    required this.containers,
    required this.images,
    required this.mounts,
    required this.networks,
    required this.compose,
    required this.projects,
    required this.kubernetes,
    this.initialIndex = 0,
    this.layout,
    this.refreshSignal,
    this.resourceEvents,
    this.system,
    this.registry,
  });

  final ReadinessController readiness;
  final McpSettingsController mcp;

  /// 状态栏菜单偏好及原生导航事件。
  final MenuBarController menuBar;

  /// 容器只读通路（T2a service，容器页消费其公开 API）。
  final ContainerService containers;

  /// T5 镜像通路（列表/inspect/pull/delete 页）。
  final ImageService images;

  /// T6 三个资源域服务（挂载/网络/Compose 页）。
  final MountService mounts;
  final NetworkService networks;
  final ComposeService compose;

  /// T8 项目工作流通路（项目页：镜像列表/构建/回收/registry）。
  final ProjectService projects;
  final KubernetesService kubernetes;

  /// 初始选中项（跳过引导进入设置时使用 kSidebarItems.indexOf('设置')）。
  final int initialIndex;
  final DesktopLayout? layout;

  /// 可选外部刷新信号（未传入 [resourceEvents] 时作为通用刷新回退）。
  final Listenable? refreshSignal;

  /// 可选按资源域细化的变更事件总线。
  final ResourceChangeBus? resourceEvents;

  /// 可选运行时诊断与本地镜像仓库服务（传入后在「运行时」页展示扩展卡片）。
  final SystemService? system;
  final RegistryService? registry;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  static const Duration _pollErrorReadinessCooldown = Duration(seconds: 15);

  late int _selected = _clampIndex(widget.initialIndex);
  late final DesktopLayout _layout = widget.layout ?? DesktopLayout();
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  late final StreamSubscription<String> _navigationSubscription;
  late final StreamSubscription<String> _containerNavigationSubscription;
  late final StreamSubscription<String> _errorSubscription;
  final ResourceRefreshBus _refreshBus = ResourceRefreshBus();
  StreamSubscription<Set<ResourceDomain>>? _resourceEventsSubscription;
  bool _listeningRefreshSignal = false;
  bool _containerRefreshInFlight = false;
  bool _containerRefreshPending = false;
  DateTime? _lastPollErrorRefresh;
  final ValueNotifier<String?> _selectContainerId = ValueNotifier<String?>(
    null,
  );
  final ValueNotifier<String?> _selectDirectoryPath = ValueNotifier<String?>(
    null,
  );
  final ValueNotifier<String?> _runImageRequest = ValueNotifier<String?>(null);
  final FocusScopeNode _shellFocusScope = FocusScopeNode(
    debugLabel: 'app-shell-scope',
  );
  final List<Widget?> _pages = List<Widget?>.filled(
    GcmRoute.values.length,
    null,
  );
  bool _quickJumpOpen = false;

  static int _clampIndex(int index) {
    if (index < 0 || index >= GcmRoute.values.length) return 0;
    return index;
  }

  @override
  void initState() {
    super.initState();
    _navigationSubscription = widget.menuBar.navigationRequests.listen(
      _handleNavigation,
    );
    _containerNavigationSubscription = widget
        .menuBar
        .containerNavigationRequests
        .listen(_openContainer);
    _errorSubscription = widget.menuBar.actionErrors.listen(_showMenuBarError);
    widget.readiness.addListener(_syncPolling);
    _layout.windowVisible.addListener(_syncPolling);
    _layout.windowKey.addListener(_syncPolling);
    _attachRefreshSources();
    _syncPolling();
  }

  @override
  void didUpdateWidget(covariant AppShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.resourceEvents != widget.resourceEvents ||
        oldWidget.refreshSignal != widget.refreshSignal) {
      _detachRefreshSources(oldWidget.refreshSignal);
      _attachRefreshSources();
    }
  }

  void _attachRefreshSources() {
    final events = widget.resourceEvents;
    if (events != null) {
      _resourceEventsSubscription = events.stream.listen(_onResourceEvents);
    } else if (widget.refreshSignal case final signal?) {
      signal.addListener(_onExternalRefresh);
      _listeningRefreshSignal = true;
    }
  }

  void _detachRefreshSources(Listenable? signal) {
    unawaited(_resourceEventsSubscription?.cancel());
    _resourceEventsSubscription = null;
    if (_listeningRefreshSignal) {
      signal?.removeListener(_onExternalRefresh);
      _listeningRefreshSignal = false;
    }
  }

  void _onResourceEvents(Set<ResourceDomain> domains) {
    if (!mounted || domains.isEmpty) return;
    _refreshBus.bumpAll(domains);
    if (domains.contains(ResourceDomain.containers) ||
        domains.contains(ResourceDomain.compose) ||
        domains.contains(ResourceDomain.system)) {
      _refreshContainersIfReady();
    }
  }

  void _onExternalRefresh() {
    if (!mounted) return;
    _refreshBus.bumpGeneric();
    _refreshContainersIfReady();
  }

  void _refreshContainersIfReady() {
    if (!mounted || widget.readiness.readiness?.level != ReadinessLevel.ready) {
      return;
    }
    if (_containerRefreshInFlight) {
      _containerRefreshPending = true;
      return;
    }
    _containerRefreshInFlight = true;
    unawaited(_runContainerRefresh());
  }

  Future<void> _runContainerRefresh() async {
    try {
      await widget.containers.refresh();
    } on Object catch (error) {
      _handlePollingError(error);
    } finally {
      _containerRefreshInFlight = false;
      if (_containerRefreshPending &&
          mounted &&
          widget.readiness.readiness?.level == ReadinessLevel.ready) {
        _containerRefreshPending = false;
        _containerRefreshInFlight = true;
        unawaited(_runContainerRefresh());
      } else {
        _containerRefreshPending = false;
      }
    }
  }

  void _handlePollingError(Object _) {
    if (!mounted ||
        widget.readiness.busy ||
        widget.readiness.readiness?.level != ReadinessLevel.ready) {
      return;
    }
    final now = DateTime.now();
    final last = _lastPollErrorRefresh;
    if (last != null && now.difference(last) < _pollErrorReadinessCooldown) {
      return;
    }
    _lastPollErrorRefresh = now;
    unawaited(widget.readiness.refresh());
  }

  bool _pollingActive = false;
  bool _pollingForeground = true;

  void _syncPolling() {
    final shouldPoll =
        _layout.windowVisible.value &&
        widget.readiness.readiness?.level == ReadinessLevel.ready;
    final foreground = _layout.windowKey.value;
    if (shouldPoll == _pollingActive &&
        (!shouldPoll || foreground == _pollingForeground)) {
      return;
    }
    _pollingActive = shouldPoll;
    _pollingForeground = foreground;
    if (shouldPoll) {
      _lastPollErrorRefresh = null;
      widget.containers.startPolling(
        foreground: foreground,
        onError: _handlePollingError,
      );
    } else {
      widget.containers.stopPolling();
    }
  }

  void _showMenuBarError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 4)),
      );
  }

  void _handleNavigation(String page) {
    final route = GcmRoute.fromName(page);
    if (mounted && route != null) {
      setState(() => _selected = route.index);
    }
  }

  void _selectRoute(GcmRoute route) {
    if (_selected == route.index) return;
    setState(() => _selected = route.index);
  }

  void _openContainer(String id) {
    _selectContainerId.value = null;
    _selectContainerId.value = id;
    _selectRoute(GcmRoute.containers);
  }

  void _runFromImage(String imageRef) {
    _runImageRequest.value = null;
    _runImageRequest.value = imageRef;
    _selectRoute(GcmRoute.containers);
  }

  void _openDirectory(String path) {
    _selectDirectoryPath.value = null;
    _selectDirectoryPath.value = path;
    _selectRoute(GcmRoute.directories);
  }

  static List<String> _routeKeywords(GcmRoute route) => switch (route) {
    GcmRoute.containers => const ['container', 'ps', 'docker'],
    GcmRoute.directories => const ['directory', 'project', 'workspace', 'dir'],
    GcmRoute.compose => const ['stack', 'service'],
    GcmRoute.images => const ['image', 'pull', 'tag'],
    GcmRoute.mounts => const ['volume', 'bind', 'storage'],
    GcmRoute.networks => const ['network', 'bridge'],
    GcmRoute.runtime => const [
      'docker',
      'engine',
      'system',
      'disk',
      'registry',
    ],
    GcmRoute.settings => const ['preferences', 'config', 'theme'],
    GcmRoute.mcp => const ['server', 'tools', 'agent'],
    GcmRoute.kubernetes => const ['k8s', 'pod', 'deployment', 'cluster'],
    GcmRoute.reclamation => const ['cleanup', 'reclaim', 'prune'],
  };

  void _openQuickJump() {
    if (_quickJumpOpen || !mounted) return;
    final dialogContext = _scaffoldKey.currentContext ?? context;
    if (ModalRoute.of(dialogContext)?.isCurrent == false) return;
    _quickJumpOpen = true;
    unawaited(_runQuickJump(dialogContext));
  }

  Future<void> _runQuickJump(BuildContext dialogContext) async {
    final QuickJumpTarget? target;
    try {
      final ready = widget.readiness.readiness?.ready == true;
      target = await showQuickJumpPalette(
        dialogContext,
        currentPageId: GcmRoute.values[_selected].name,
        pages: [
          for (final route in GcmRoute.values)
            QuickJumpPageEntry(
              id: route.name,
              label: route.label,
              icon: route.icon,
              keywords: _routeKeywords(route),
            ),
        ],
        initialContainers: widget.containers.currentContainers,
        loadDirectories: widget.projects.registeredCleanupDirectories,
        loadContainers: ready
            ? () => widget.containers.listContainers(
                const ContainerQuery(includeStopped: false),
              )
            : null,
      );
    } finally {
      _quickJumpOpen = false;
    }
    if (!mounted || target == null) return;
    switch (target) {
      case QuickJumpRouteTarget(:final routeId):
        final route = GcmRoute.fromName(routeId);
        if (route != null) _selectRoute(route);
      case QuickJumpDirectoryTarget(:final path):
        _openDirectory(path);
      case QuickJumpContainerTarget(:final id):
        _openContainer(id);
    }
  }

  void _refreshActivePage() {
    final route = GcmRoute.values[_selected];
    switch (route) {
      case GcmRoute.containers:
        _lastPollErrorRefresh = null;
        _refreshBus.bump(ResourceDomain.containers);
        _refreshContainersIfReady();
      case GcmRoute.directories:
        _refreshBus.bumpAll(const {
          ResourceDomain.directories,
          ResourceDomain.projects,
        });
      case GcmRoute.compose:
        _refreshBus.bump(ResourceDomain.compose);
      case GcmRoute.images:
        _refreshBus.bump(ResourceDomain.images);
      case GcmRoute.mounts:
        _refreshBus.bump(ResourceDomain.mounts);
      case GcmRoute.networks:
        _refreshBus.bump(ResourceDomain.networks);
      case GcmRoute.runtime:
        _lastPollErrorRefresh = null;
        unawaited(widget.readiness.refresh());
        _refreshBus.bumpAll(const {
          ResourceDomain.system,
          ResourceDomain.registry,
        });
      case GcmRoute.settings:
      case GcmRoute.mcp:
        _refreshBus.bump(ResourceDomain.projects);
      case GcmRoute.kubernetes:
        _refreshBus.bump(ResourceDomain.kubernetes);
      case GcmRoute.reclamation:
        _refreshBus.bumpAll(const {
          ResourceDomain.projects,
          ResourceDomain.directories,
        });
    }
  }

  static const _groups = <String, List<GcmRoute>>{
    '工作区': [GcmRoute.directories, GcmRoute.reclamation],
    'Docker': [
      GcmRoute.containers,
      GcmRoute.compose,
      GcmRoute.images,
      GcmRoute.mounts,
      GcmRoute.networks,
    ],
    'Kubernetes': [GcmRoute.kubernetes],
    '系统': [GcmRoute.runtime, GcmRoute.mcp, GcmRoute.settings],
  };

  Widget _quickJumpTrigger(BuildContext context, bool compact) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final trigger = compact
        ? Padding(
            padding: const EdgeInsets.fromLTRB(8, 2, 8, 4),
            child: IconButton(
              key: const Key('quick-jump-trigger'),
              tooltip: '快速跳转 (⌘K)',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 36, minHeight: 30),
              icon: Icon(
                Icons.search,
                size: 16,
                color: scheme.onSurfaceVariant,
              ),
              onPressed: _openQuickJump,
            ),
          )
        : Padding(
            padding: const EdgeInsets.fromLTRB(8, 2, 8, 6),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final showShortcut =
                    MediaQuery.textScalerOf(context).scale(1) < 1.4 &&
                    constraints.maxWidth >= 140;
                return Material(
                  key: const Key('quick-jump-trigger'),
                  color: GcmColors.sidebarControlSurface(context),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(7),
                    side: BorderSide(color: scheme.outlineVariant),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Tooltip(
                    message: '快速跳转 (⌘K)',
                    child: InkWell(
                      onTap: _openQuickJump,
                      canRequestFocus: false,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 5,
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.search,
                              size: 14,
                              color: scheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                '快速跳转',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: GcmColors.textSecondary(context),
                                ),
                              ),
                            ),
                            if (showShortcut) ...[
                              const SizedBox(width: 4),
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  color: GcmColors.surfaceSidebar(context),
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(
                                    color: scheme.outlineVariant,
                                  ),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 1,
                                  ),
                                  child: Text(
                                    '⌘K',
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: GcmColors.textSecondary(context),
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          );
    return Focus(
      canRequestFocus: false,
      descendantsAreFocusable: false,
      skipTraversal: true,
      child: trigger,
    );
  }

  Widget _sidebarItem(
    BuildContext context,
    GcmRoute route,
    bool compact,
    int running,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final selected = route.index == _selected;
    final iconColor = selected ? scheme.primary : scheme.onSurfaceVariant;
    final icon = Icon(route.icon, size: 16, color: iconColor);
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(7),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      child: Material(
        type: selected ? MaterialType.canvas : MaterialType.transparency,
        color: selected ? GcmColors.sidebarSelectedSurface(context) : null,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: Semantics(
          selected: selected,
          child: compact
              ? IconButton(
                  tooltip: route.label,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 36,
                    minHeight: 34,
                  ),
                  onPressed: () => _selectRoute(route),
                  icon: icon,
                )
              : ListTile(
                  dense: true,
                  shape: shape,
                  selected: selected,
                  selectedColor: scheme.onSurface,
                  minTileHeight: 29,
                  minVerticalPadding: 2,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                  visualDensity: VisualDensity.compact,
                  horizontalTitleGap: 8,
                  leading: icon,
                  title: Text(
                    route.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                      color: selected ? scheme.onSurface : null,
                    ),
                  ),
                  trailing: route == GcmRoute.containers && running > 0
                      ? CountBadge(count: running)
                      : null,
                  onTap: () => _selectRoute(route),
                ),
        ),
      ),
    );
  }

  Widget _sidebar(BuildContext context, bool compact, bool forcedCompact) {
    return Material(
      color: GcmColors.surfaceSidebar(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 36,
            child: Padding(
              padding: EdgeInsets.only(left: compact ? 0 : 68, right: 4),
              child: Align(
                alignment: compact ? Alignment.center : Alignment.centerRight,
                child: IconButton(
                  tooltip: compact ? '展开侧栏' : '折叠侧栏',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  icon: const Icon(Icons.view_sidebar_outlined, size: 16),
                  onPressed: forcedCompact
                      ? null
                      : () => _layout.setSidebarCollapsed(!compact),
                ),
              ),
            ),
          ),
          Expanded(
            child: StreamBuilder<List<ContainerSnapshotInfo>>(
              stream: widget.containers.snapshots,
              initialData: widget.containers.currentContainers,
              builder: (context, snapshot) {
                final running = (snapshot.data ?? const [])
                    .where((c) => c.state == ContainerState.running)
                    .length;
                return SingleChildScrollView(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _quickJumpTrigger(context, compact),
                      for (final group in _groups.entries) ...[
                        if (compact)
                          const Divider(indent: 10, endIndent: 10)
                        else
                          SidebarSection(title: group.key),
                        for (final route in group.value)
                          _sidebarItem(context, route, compact, running),
                      ],
                    ],
                  ),
                );
              },
            ),
          ),
          _SidebarStatusStrip(
            compact: compact,
            readiness: widget.readiness,
            mcp: widget.mcp,
            onOpenRuntime: () => _selectRoute(GcmRoute.runtime),
            onOpenMcp: () => _selectRoute(GcmRoute.mcp),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    if (_pollingActive) {
      widget.containers.stopPolling();
      _pollingActive = false;
    }
    widget.readiness.removeListener(_syncPolling);
    _layout.windowVisible.removeListener(_syncPolling);
    _layout.windowKey.removeListener(_syncPolling);
    _detachRefreshSources(widget.refreshSignal);
    unawaited(_navigationSubscription.cancel());
    unawaited(_containerNavigationSubscription.cancel());
    unawaited(_errorSubscription.cancel());
    _refreshBus.dispose();
    _selectContainerId.dispose();
    _selectDirectoryPath.dispose();
    _runImageRequest.dispose();
    _shellFocusScope.dispose();
    if (widget.layout == null) _layout.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final content = CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.comma, meta: true): () =>
            _selectRoute(GcmRoute.settings),
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true):
            _openQuickJump,
        const SingleActivator(LogicalKeyboardKey.keyR, meta: true):
            _refreshActivePage,
        const SingleActivator(
          LogicalKeyboardKey.keyS,
          meta: true,
          alt: true,
        ): () =>
            _layout.setSidebarCollapsed(!_layout.sidebarCollapsed),
        for (var i = 0; i < 9; i++)
          SingleActivator(
            LogicalKeyboardKey(LogicalKeyboardKey.digit1.keyId + i),
            meta: true,
          ): () {
            if (i < GcmRoute.values.length) {
              _selectRoute(GcmRoute.values[i]);
            }
          },
      },
      child: FocusScope(
        node: _shellFocusScope,
        autofocus: true,
        child: Scaffold(
          key: _scaffoldKey,
          body: ListenableBuilder(
            listenable: _layout,
            builder: (context, _) => LayoutBuilder(
              builder: (context, constraints) {
                final narrow = constraints.maxWidth < 720;
                final compact = narrow || _layout.sidebarCollapsed;
                return Row(
                  children: [
                    SizedBox(
                      key: const Key('navigation-pane'),
                      width: compact ? 56 : _layout.sidebarWidth,
                      child: _sidebar(context, compact, narrow),
                    ),
                    if (compact)
                      const VerticalDivider(width: 1)
                    else
                      PaneDivider(
                        key: const Key('navigation-divider'),
                        label: '调整侧栏宽度',
                        onResize: (delta) => _layout.setSidebarWidth(
                          _layout.sidebarWidth + delta,
                        ),
                      ),
                    Expanded(
                      child: ListenableBuilder(
                        listenable: widget.readiness,
                        builder: (context, _) {
                          return Column(
                            children: [
                              if (_showDegradedBanner)
                                _DegradedBanner(
                                  controller: widget.readiness,
                                  onOpenRuntime: () =>
                                      _selectRoute(GcmRoute.runtime),
                                ),
                              Expanded(
                                child: AppRefreshScope(
                                  bus: _refreshBus,
                                  child: ValueListenableBuilder<bool>(
                                    valueListenable: _layout.windowVisible,
                                    builder: (context, windowVisible, _) {
                                      _pages[_selected] ??= _buildPage(
                                        context,
                                        GcmRoute.values[_selected],
                                      );
                                      return IndexedStack(
                                        index: _selected,
                                        children: [
                                          for (
                                            var i = 0;
                                            i < GcmRoute.values.length;
                                            i++
                                          )
                                            if (_pages[i] case final page?)
                                              TickerMode(
                                                enabled:
                                                    windowVisible &&
                                                    i == _selected,
                                                child: page,
                                              )
                                            else
                                              const SizedBox.shrink(),
                                        ],
                                      );
                                    },
                                  ),
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );

    return ListenableBuilder(
      listenable: Listenable.merge([_layout.themeMode, _layout.accent]),
      builder: (context, _) {
        final mode = _layout.themeMode.value;
        if (mode == ThemeMode.system) return content;
        final brightness = mode == ThemeMode.dark
            ? Brightness.dark
            : Brightness.light;
        return Theme(
          data: GcmColors.desktopTheme(brightness, _layout.accent.value),
          child: content,
        );
      },
    );
  }

  bool get _showDegradedBanner {
    final level = widget.readiness.readiness?.level;
    return level == ReadinessLevel.serviceNotRunning &&
        GcmRoute.values[_selected] != GcmRoute.kubernetes;
  }

  Widget _buildPage(BuildContext context, GcmRoute route) {
    switch (route) {
      case GcmRoute.reclamation:
        return ReclamationPage(
          service: widget.projects,
          kubernetes: widget.kubernetes,
        );
      case GcmRoute.containers:
        return ContainersPage(
          service: widget.containers,
          layout: _layout,
          directoryRegistry: widget.projects.directoryRegistry,
          onOpenKubernetes: () => _selectRoute(GcmRoute.kubernetes),
          onOpenCompose: () => _selectRoute(GcmRoute.compose),
          onOpenProtection: (directory) {
            unawaited(
              showDialog<void>(
                context: context,
                builder: (_) => DirectoryCleanupPreviewDialog(
                  service: widget.projects,
                  kubernetes: widget.kubernetes,
                  initialDirectory: directory,
                ),
              ),
            );
          },
          controller: widget.readiness,
          onOpenRuntime: () => _selectRoute(GcmRoute.runtime),
          selectContainerId: _selectContainerId,
          runImageRequest: _runImageRequest,
        );
      case GcmRoute.kubernetes:
        return KubernetesPage(
          service: widget.kubernetes,
          containers: widget.containers,
          layout: _layout,
          onOpenContainer: _openContainer,
        );
      case GcmRoute.compose:
        return ComposePage(
          service: widget.compose,
          layout: _layout,
          controller: widget.readiness,
          onOpenRuntime: () => _selectRoute(GcmRoute.runtime),
        );
      case GcmRoute.images:
        return ImagesPage(
          service: widget.images,
          layout: _layout,
          readProtection: (kind) => widget.projects.readResourceProtection(
            kind,
            kubernetes: widget.kubernetes,
          ),
          controller: widget.readiness,
          onOpenRuntime: () => _selectRoute(GcmRoute.runtime),
          onRunFromImage: _runFromImage,
          onOpenContainer: _openContainer,
          onOpenDirectory: _openDirectory,
        );
      case GcmRoute.mounts:
        return MountsPage(
          service: widget.mounts,
          layout: _layout,
          readProtection: (kind) => widget.projects.readResourceProtection(
            kind,
            kubernetes: widget.kubernetes,
          ),
          controller: widget.readiness,
          onOpenRuntime: () => _selectRoute(GcmRoute.runtime),
          onOpenContainer: _openContainer,
        );
      case GcmRoute.networks:
        return NetworksPage(
          service: widget.networks,
          layout: _layout,
          readProtection: (kind) => widget.projects.readResourceProtection(
            kind,
            kubernetes: widget.kubernetes,
          ),
          containerService: widget.containers,
          controller: widget.readiness,
          onOpenRuntime: () => _selectRoute(GcmRoute.runtime),
          onOpenContainer: _openContainer,
        );
      case GcmRoute.directories:
        return ManagementDirectoriesPage(
          service: widget.projects,
          layout: _layout,
          kubernetes: widget.kubernetes,
          containerService: widget.containers,
          imageService: widget.images,
          onRegisterDirectory: widget.projects.registerDirectory,
          onUnregisterDirectory: widget.projects.unregisterDirectory,
          selectDirectoryPath: _selectDirectoryPath,
        );
      case GcmRoute.runtime:
        return RuntimePage(
          controller: widget.readiness,
          system: widget.system,
          registry: widget.registry,
        );
      case GcmRoute.settings:
        return SettingsPage(
          mcp: widget.mcp,
          menuBar: widget.menuBar,
          readiness: widget.readiness,
          layout: _layout,
          projects: widget.projects,
        );
      case GcmRoute.mcp:
        return SettingsPage(
          mcp: widget.mcp,
          menuBar: widget.menuBar,
          readiness: widget.readiness,
          layout: _layout,
          projects: widget.projects,
          mcpFirst: true,
        );
    }
  }
}

class _SidebarStatusStrip extends StatelessWidget {
  const _SidebarStatusStrip({
    required this.compact,
    required this.readiness,
    required this.mcp,
    required this.onOpenRuntime,
    required this.onOpenMcp,
  });

  final bool compact;
  final ReadinessController readiness;
  final McpSettingsController mcp;
  final VoidCallback onOpenRuntime;
  final VoidCallback onOpenMcp;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([readiness, mcp]),
      builder: (context, _) {
        final level = readiness.readiness?.level;
        final runtimeState = switch (level) {
          ReadinessLevel.ready => 'running',
          ReadinessLevel.serviceNotRunning => 'warning',
          ReadinessLevel.notInstalled => 'failed',
          null => 'stopped',
        };
        final mcpState = mcp.running
            ? 'running'
            : (mcp.lastError != null ? 'failed' : 'stopped');
        var abnormalCount = 0;
        if (level != null && level != ReadinessLevel.ready) abnormalCount++;
        if (mcp.enabled && !mcp.running && mcp.lastError != null) {
          abnormalCount++;
        }

        if (compact) {
          return Container(
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: Theme.of(context).dividerColor),
              ),
            ),
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Tooltip(
                  message: level == ReadinessLevel.ready
                      ? 'Docker 运行中'
                      : 'Docker 未就绪',
                  child: InkWell(
                    onTap: onOpenRuntime,
                    borderRadius: BorderRadius.circular(6),
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: StateDot(state: runtimeState, size: 8),
                    ),
                  ),
                ),
                Tooltip(
                  message: mcp.running
                      ? 'MCP :${mcp.boundPort ?? mcp.port}'
                      : 'MCP 未运行',
                  child: InkWell(
                    onTap: onOpenMcp,
                    borderRadius: BorderRadius.circular(6),
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: StateDot(state: mcpState, size: 8),
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        final theme = Theme.of(context);
        return Container(
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: theme.dividerColor)),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Wrap(
            spacing: 4,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              InkWell(
                onTap: onOpenRuntime,
                borderRadius: BorderRadius.circular(4),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 3,
                    vertical: 1,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      StateDot(state: runtimeState, size: 8),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          level == ReadinessLevel.ready ? 'Docker' : '离线',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: GcmColors.textSecondary(context),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              InkWell(
                onTap: onOpenMcp,
                borderRadius: BorderRadius.circular(4),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 3,
                    vertical: 1,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      StateDot(state: mcpState, size: 8),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          mcp.running
                              ? 'MCP :${mcp.boundPort ?? mcp.port}'
                              : 'MCP 停用',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: GcmColors.textSecondary(context),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (abnormalCount > 0)
                Tooltip(
                  message: '$abnormalCount 项异常',
                  child: InkWell(
                    onTap: onOpenRuntime,
                    child: CountBadge(
                      count: abnormalCount,
                      tone: theme.colorScheme.errorContainer,
                      foreground: theme.colorScheme.onErrorContainer,
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _DegradedBanner extends StatelessWidget {
  const _DegradedBanner({
    required this.controller,
    required this.onOpenRuntime,
  });

  final ReadinessController controller;
  final VoidCallback onOpenRuntime;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Material(
      color: theme.colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final stacked =
                constraints.maxWidth < 540 ||
                MediaQuery.textScalerOf(context).scale(1) >= 1.5;
            final message = Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.warning_amber_outlined,
                    size: 16,
                    color: theme.colorScheme.onSecondaryContainer,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Docker 端点不可达，请检查 context 或引擎状态',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSecondaryContainer,
                    ),
                  ),
                ),
              ],
            );
            final actions = Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton(
                  onPressed: onOpenRuntime,
                  child: const Text('打开引导检查'),
                ),
                FilledButton(
                  onPressed: controller.busy
                      ? null
                      : () => unawaited(controller.refresh()),
                  child: Text(controller.busy ? '正在处理…' : '检查连接'),
                ),
              ],
            );
            if (stacked) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [message, const SizedBox(height: 6), actions],
              );
            }
            return Row(
              children: [
                Expanded(child: message),
                const SizedBox(width: 8),
                actions,
              ],
            );
          },
        ),
      ),
    );
  }
}

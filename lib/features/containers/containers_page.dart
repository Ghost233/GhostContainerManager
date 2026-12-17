/// 容器页（#17/#18）：列表 + 检查器标签页 + 生命周期写操作。
///
/// 数据源 = ContainerService：snapshots 与 activityChanges broadcast。
/// 原生四态和创建/启动/停止/重启/删除合成态都在列表即时呈现；
/// UI 只收集确认和表单输入，状态分叉与 per-resource 锁归 Service。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/placeholders.dart';
import '../../services/compose_service.dart';
import '../../services/container_models.dart';
import '../../services/directory_registry.dart';
import '../../services/container_service.dart';
import '../../services/errors.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/desktop_layout.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart';
import '../resource_browser.dart';
import '../system/readiness_controller.dart';
import 'container_detail.dart';
import 'container_dialogs.dart';

/// 容器列表页：工具栏（搜索/计数/刷新）+ 表头 + 行列表。
class ContainersPage extends StatefulWidget {
  const ContainersPage({
    super.key,
    required this.service,
    required this.controller,
    required this.onOpenRuntime,
    this.layout,
    this.directoryRegistry,
    this.onOpenKubernetes,
    this.onOpenCompose,
    this.onOpenProtection,
    this.managePolling = false,
  });

  final ContainerService service;
  final ReadinessController controller;
  final DesktopLayout? layout;
  final DirectoryRegistry? directoryRegistry;
  final VoidCallback? onOpenKubernetes;
  final VoidCallback? onOpenCompose;
  final ValueChanged<String>? onOpenProtection;
  final bool managePolling;

  /// 「打开引导检查」次按钮（跳到运行时页），与占位页语义一致。
  final VoidCallback onOpenRuntime;

  @override
  State<ContainersPage> createState() => _ContainersPageState();
}

class _ContainersPageState extends State<ContainersPage> {
  List<ContainerSnapshotInfo> _snapshot = const [];
  bool _loading = true;
  Object? _error;
  final _search = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: '容器搜索');
  final _searchButtonFocus = FocusNode(debugLabel: '打开容器搜索');
  bool _searchVisible = false;
  late final DesktopLayout _layout = widget.layout ?? DesktopLayout();
  final _collapsedGroups = <(String, String, String, String?)>{};
  String? _selectedIdentity;
  String? _createdIdentity;
  int _detailTab = 0;
  int _detailRequest = 0;
  bool _rawView = false;
  Map<String, String> _owners = const {};
  bool _ownershipError = false;

  String _identity(ContainerSnapshotInfo row) => row.dockerId ?? row.id;
  StreamSubscription<List<ContainerSnapshotInfo>>? _sub;
  StreamSubscription<Map<String, ContainerActivity>>? _activitySub;
  Map<String, ContainerActivity> _activities = const {};

  bool get _ready => widget.controller.readiness?.ready ?? false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_syncWithReadiness);
    _syncWithReadiness();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncWithReadiness);
    _teardown();
    _search.dispose();
    _searchFocus.dispose();
    _searchButtonFocus.dispose();
    if (widget.layout == null) _layout.dispose();
    super.dispose();
  }

  /// 就绪状态变化时接/断数据流（D8：未就绪是全局态）。
  void _syncWithReadiness() {
    if (_ready && _sub == null) {
      _activities = widget.service.currentActivities;
      _activitySub = widget.service.activityChanges.listen(_onActivities);
      _sub = widget.service.snapshots.listen(_onSnapshot);
      if (widget.managePolling) {
        widget.service.startPolling(
          foreground: true,
          onError: _showInventoryError,
        );
      }
      _refresh();
    } else if (!_ready && _sub != null) {
      _teardown();
    }
    if (mounted) setState(() {});
  }

  void _teardown() {
    _sub?.cancel();
    _sub = null;
    _activitySub?.cancel();
    _activitySub = null;
    _activities = const {};
    if (widget.managePolling) {
      widget.service.stopPolling();
    }
  }

  void _onActivities(Map<String, ContainerActivity> activities) {
    if (!mounted) return;
    setState(() => _activities = activities);
  }

  void _onSnapshot(List<ContainerSnapshotInfo> snapshot) {
    if (!mounted) return;
    setState(() {
      final seen = <String>{};
      _snapshot = snapshot.where((row) => seen.add(_identity(row))).toList();
      _loading = false;
      _error = null;
      // 选中项被外部删除时退回列表（service 层 hint 语义）。
      if (_selected == null) _selectedIdentity = null;
    });
  }

  Future<void> _refresh() async {
    unawaited(_loadOwners());
    try {
      await widget.service.refresh();
    } catch (error) {
      _showInventoryError(error);
    }
  }

  void _showInventoryError(Object error) {
    if (!mounted || !_ready) return;
    setState(() {
      _loading = false;
      _error = error;
    });
  }

  Future<void> _loadOwners() async {
    final registry = widget.directoryRegistry;
    if (registry == null) return;
    try {
      final owners = await registry.containerOwners();
      if (!mounted) return;
      setState(() {
        _owners = owners;
        _ownershipError = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _owners = const {};
        _ownershipError = true;
      });
    }
  }

  Future<void> _createContainer() async {
    String? createdId;
    final draft = await showContainerCreateDialog(
      context,
      loadLocalImages: widget.service.listLocalImages,
      onSubmit: (draft) async {
        createdId = await widget.service.create(
          id: draft.id,
          image: draft.image,
          command: draft.command,
          env: draft.env,
          ports: draft.ports,
          network: draft.network,
          mounts: draft.mounts,
          labels: draft.labels,
          start: draft.start,
        );
      },
    );
    if (draft == null || !mounted || draft.start || createdId == null) return;
    for (final row in widget.service.currentContainers) {
      if (row.id == createdId) {
        setState(() => _createdIdentity = _identity(row));
        break;
      }
    }
  }

  Future<void> _handleContainerAction(
    ContainerSnapshotInfo container,
    String action,
  ) async {
    if (!_stillPresent(container)) return;
    switch (action) {
      case 'inspect':
        _showDetail(container);
        return;
      case 'logs':
        _showDetail(container, tab: 2);
        return;
      case 'terminal':
        _showDetail(container, tab: 3);
        return;
    }
    if (container.kubernetesManaged) return;
    final id = container.id;
    final dockerId = container.dockerId;
    if (action == 'quick-start' || action == 'quick-stop') {
      await _runAction(
        () => action == 'quick-start'
            ? widget.service.start(id, dockerId: dockerId)
            : _stopContainer(id, dockerId),
      );
      return;
    }
    if (action == 'delete') {
      final force = await showContainerDeleteConfirmation(context, container);
      if (!mounted || force == null || !_stillPresent(container)) return;
      await _runAction(
        () => widget.service.delete(id, force: force, dockerId: dockerId),
      );
      return;
    }
    final (title, message, confirmText) = switch (action) {
      'start' => ('启动容器', '确定启动容器「${container.id}」吗？', '启动'),
      'stop' => (
        '停止容器',
        '将先优雅停止「${container.id}」，5 秒后仍未退出会由 runtime 发送 SIGKILL。',
        '停止',
      ),
      'restart' => ('重启容器', '将先停止再启动「${container.id}」，该合成操作不是原子操作。', '重启'),
      _ => ('', '', ''),
    };
    if (title.isEmpty) return;
    final confirmed = await showContainerConfirmation(
      context,
      title: title,
      message: message,
      confirmText: confirmText,
    );
    if (!mounted || !confirmed || !_stillPresent(container)) return;
    await _runAction(
      () => switch (action) {
        'start' => widget.service.start(id, dockerId: dockerId),
        'stop' => _stopContainer(id, dockerId),
        'restart' => widget.service.restart(id, dockerId: dockerId),
        _ => Future<void>.value(),
      },
    );
  }

  bool _stillPresent(ContainerSnapshotInfo container) {
    if (_snapshot.any((row) => _identity(row) == _identity(container))) {
      return true;
    }
    _showActionError('容器已变化，请重新选择');
    return false;
  }

  Future<void> _stopContainer(String id, String? dockerId) {
    return widget.service
        .stop(id, dockerId: dockerId)
        .timeout(
          const Duration(seconds: 15),
          onTimeout: () {
            throw const GcmException(
              GcmErrorCode.timeout,
              '停止容器等待超过 15 秒。',
              hint: '后台停止操作仍会继续，请稍后刷新状态。',
            );
          },
        );
  }

  Future<void> _runAction(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      _showActionError(error);
    }
  }

  void _showActionError(Object error) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          error is GcmException
              ? '${error.code.name}: ${error.message}'
                    '${error.hint == null ? '' : '\n${error.hint}'}'
              : '$error',
        ),
      ),
    );
  }

  String get _query => _search.text.trim().toLowerCase();

  bool _matches(ContainerSnapshotInfo container) {
    final query = _query;
    if (query.isEmpty) return true;
    final (kind, name, path) = _groupOf(container);
    return [
      container.id,
      container.dockerId,
      container.image,
      _owners[container.dockerId],
      kind,
      name,
      path,
    ].whereType<String>().any((value) => value.toLowerCase().contains(query));
  }

  (String, String, String?) _groupOf(ContainerSnapshotInfo container) {
    if (container.kubernetesManaged) return ('kubernetes', 'Kubernetes', null);
    final compose = container.labels[ComposeService.projectLabel];
    if (compose == null || compose.isEmpty) return ('standalone', '', null);
    return (
      'compose',
      compose,
      container.labels[ComposeService.workingDirectoryLabel],
    );
  }

  void _showDetail(
    ContainerSnapshotInfo container, {
    int tab = 0,
    bool toggle = false,
  }) {
    setState(() {
      _detailTab = tab;
      if (!toggle) _detailRequest++;
      final identity = _identity(container);
      _selectedIdentity = toggle && _selectedIdentity == identity
          ? null
          : identity;
    });
  }

  void _closeDetail() {
    setState(() => _selectedIdentity = null);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        (_searchVisible ? _searchFocus : _searchButtonFocus).requestFocus();
      }
    });
  }

  ContainerSnapshotInfo? get _selected {
    final identity = _selectedIdentity;
    if (identity == null) return null;
    for (final container in _snapshot) {
      if (_identity(container) == identity && _matches(container)) {
        return container;
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) {
      return PlaceholderSectionPage(
        title: '容器',
        controller: widget.controller,
        onOpenRuntime: widget.onOpenRuntime,
      );
    }
    return ListenableBuilder(
      listenable: _layout,
      builder: (context, _) => LayoutBuilder(
        builder: (context, constraints) {
          final narrow = constraints.maxWidth < kWideDetailBreakpoint;
          final selected = _selected;
          final list = Column(
            key: const Key('containers-list-pane'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildToolbar(context),
              Expanded(child: _buildBody(context)),
            ],
          );
          final detail = selected == null
              ? const _DetailEmptyState()
              : ContainerDetailView(
                  key: ValueKey(_identity(selected)),
                  service: widget.service,
                  containerId: selected.id,
                  dockerId: selected.dockerId,
                  snapshot: selected,
                  initialTab: _detailTab,
                  tabRequest: _detailRequest,
                  showBack: narrow,
                  registeredDirectory: _owners[selected.dockerId],
                  ownershipUnknown: _ownershipError,
                  onOpenKubernetes: widget.onOpenKubernetes,
                  onOpenProtection: widget.onOpenProtection,
                  onBack: _closeDetail,
                );
          final width = _layout.listWidth('containers');
          final visibleWidth = width.clamp(
            280.0,
            (constraints.maxWidth - 370).clamp(280.0, 680.0),
          );
          return CallbackShortcuts(
            bindings: {
              if (_searchVisible)
                const SingleActivator(LogicalKeyboardKey.escape): _hideSearch,
              const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
                  _focusSearch,
              const SingleActivator(LogicalKeyboardKey.keyF, control: true):
                  _focusSearch,
            },
            child: Focus(
              autofocus: true,
              child: narrow
                  ? (selected == null ? list : detail)
                  : Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(width: visibleWidth, child: list),
                        PaneDivider(
                          key: const Key('containers-divider'),
                          label: '调整容器列表宽度',
                          onResize: (delta) => _layout.setListWidth(
                            'containers',
                            visibleWidth + delta,
                          ),
                        ),
                        Expanded(
                          key: const Key('containers-detail-pane'),
                          child: detail,
                        ),
                      ],
                    ),
            ),
          );
        },
      ),
    );
  }

  void _focusSearch() {
    setState(() {
      if (_searchFocus.context == null && _searchVisible) {
        _selectedIdentity = null;
      }
      _searchVisible = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_searchFocus.context == null && _selectedIdentity != null) {
        _closeDetail();
      } else {
        _searchFocus.requestFocus();
      }
    });
  }

  void _hideSearch() {
    if (!_searchVisible) return;
    _search.clear();
    setState(() => _searchVisible = false);
    _searchButtonFocus.requestFocus();
  }

  Widget _buildToolbar(BuildContext context) {
    final theme = Theme.of(context);
    final running = _snapshot
        .where((c) => c.state == ContainerState.running)
        .length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text('容器', style: theme.textTheme.titleMedium)),
              _toolbarButton(
                tooltip: _searchVisible ? '关闭容器搜索' : '搜索容器',
                icon: _searchVisible ? Icons.close : Icons.search,
                onPressed: _searchVisible ? _hideSearch : _focusSearch,
                focusNode: _searchButtonFocus,
              ),
              _toolbarButton(
                key: const Key('create-container-button'),
                tooltip: '新建容器',
                icon: Icons.add,
                onPressed: _createContainer,
              ),
              _toolbarButton(
                tooltip: '刷新',
                icon: Icons.refresh,
                onPressed: _refresh,
              ),
              SizedBox(
                width: 34,
                child: PopupMenuButton<bool>(
                  tooltip: '容器视图',
                  padding: EdgeInsets.zero,
                  icon: const Icon(Icons.filter_list, size: 17),
                  onSelected: (value) => setState(() => _rawView = value),
                  itemBuilder: (_) => [
                    CheckedPopupMenuItem(
                      value: false,
                      checked: !_rawView,
                      child: const Text('按运行环境分组'),
                    ),
                    CheckedPopupMenuItem(
                      value: true,
                      checked: _rawView,
                      child: const Text('原始容器'),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (_searchVisible) ...[
            const SizedBox(height: 4),
            TextField(
              controller: _search,
              focusNode: _searchFocus,
              decoration: const InputDecoration(
                hintText: '名称、镜像或目录',
                isDense: true,
                contentPadding: EdgeInsets.symmetric(
                  vertical: 8,
                  horizontal: 8,
                ),
                border: OutlineInputBorder(),
              ),
              style: theme.textTheme.bodyMedium,
              onChanged: (_) => _searchChanged(),
            ),
            const SizedBox(height: 6),
          ],
          Text(
            _query.isEmpty
                ? '$running 运行中 / 共 ${_snapshot.length}'
                : '${_snapshot.where(_matches).length} 个匹配 / 共 ${_snapshot.length}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: GcmColors.textSecondary(context),
            ),
          ),
        ],
      ),
    );
  }

  Widget _toolbarButton({
    Key? key,
    required String tooltip,
    required IconData icon,
    required VoidCallback onPressed,
    FocusNode? focusNode,
  }) {
    return IconButton(
      key: key,
      tooltip: tooltip,
      icon: Icon(icon, size: 17),
      onPressed: onPressed,
      focusNode: focusNode,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 34, height: 34),
    );
  }

  void _searchChanged() => setState(() {
    if (_selected == null) _selectedIdentity = null;
  });

  Widget _buildBody(BuildContext context) {
    if (_snapshot.isEmpty) {
      if (_loading) return const Center(child: CircularProgressIndicator());
      if (_error case final Object error) {
        return _ErrorState(error: error, onRetry: _refresh);
      }
    }
    final rows = _snapshot.where(_matches).toList();
    final active = rows
        .where((row) => row.state != ContainerState.stopped)
        .toList();
    final stopped = rows
        .where((row) => row.state == ContainerState.stopped)
        .toList();
    final shownStopped = _query.isNotEmpty || _layout.stoppedExpanded;
    final visibleStopped = shownStopped
        ? stopped
        : stopped
              .where(
                (row) =>
                    _abnormal(row) ||
                    _activities.containsKey(row.id) ||
                    _identity(row) == _createdIdentity ||
                    _identity(row) == _selectedIdentity,
              )
              .toList();
    final entries = <Widget>[
      if (_rawView)
        for (final row in rows) _buildRow(row)
      else ...[
        ..._buildGroups(active, 'active'),
        if (stopped.isNotEmpty)
          _heading(
            key: const Key('stopped-containers'),
            title: '已停止容器',
            count: stopped.length,
            abnormal: stopped.where(_abnormal).length,
            expanded: shownStopped,
            onToggle: _query.isEmpty
                ? () {
                    _createdIdentity = null;
                    _layout.setStoppedExpanded(!shownStopped);
                  }
                : null,
          ),
        ..._buildGroups(visibleStopped, 'stopped'),
      ],
    ];
    return Column(
      children: [
        if (_error != null)
          ListTile(
            dense: true,
            leading: Icon(
              Icons.error_outline,
              color: GcmColors.stateFailed(context),
            ),
            title: const Text('容器列表刷新失败'),
            subtitle: Text(
              '$_error',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: IconButton(
              tooltip: '重试',
              onPressed: _refresh,
              icon: const Icon(Icons.refresh),
            ),
          ),
        if (_ownershipError)
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text('管理目录登记暂时无法读取'),
          ),
        Expanded(
          child: entries.isEmpty
              ? (_query.isEmpty
                    ? _EmptyState(onCreate: _createContainer)
                    : const Center(child: Text('没有匹配的容器')))
              : ListView.builder(
                  itemCount: entries.length,
                  itemBuilder: (context, index) => entries[index],
                ),
        ),
      ],
    );
  }

  bool _abnormal(ContainerSnapshotInfo row) =>
      row.failure != null || row.state == ContainerState.unknown;

  Iterable<Widget> _buildGroups(
    List<ContainerSnapshotInfo> rows,
    String section,
  ) sync* {
    final groups = <(String, String, String?), List<ContainerSnapshotInfo>>{};
    for (final row in rows) {
      groups.putIfAbsent(_groupOf(row), () => []).add(row);
    }
    for (final entry in groups.entries) {
      final (kind, name, path) = entry.key;
      final members = entry.value;
      if (kind == 'standalone') {
        yield* members.map(_buildRow);
        continue;
      }
      final group = (section, kind, name, path);
      final expanded = _query.isNotEmpty || !_collapsedGroups.contains(group);
      yield _heading(
        key: ValueKey(group),
        title: name,
        subtitle: path == null ? null : 'Compose 工作目录 · $path',
        count: members.length,
        abnormal: members.where(_abnormal).length,
        expanded: expanded,
        onToggle: _query.isNotEmpty
            ? null
            : () => setState(() {
                if (expanded) {
                  _collapsedGroups.add(group);
                } else {
                  _collapsedGroups.remove(group);
                }
              }),
        icon: kind == 'kubernetes'
            ? Icons.account_tree_outlined
            : Icons.widgets_outlined,
        onOpen: kind == 'kubernetes'
            ? widget.onOpenKubernetes
            : widget.onOpenCompose,
        openLabel: kind == 'kubernetes' ? '打开 Kubernetes 管理' : '打开 Compose 项目',
      );
      if (expanded) yield* members.map((row) => _buildRow(row, nested: true));
    }
  }

  Widget _heading({
    required Key key,
    required String title,
    String? subtitle,
    required int count,
    required int abnormal,
    required bool expanded,
    required VoidCallback? onToggle,
    IconData? icon,
    VoidCallback? onOpen,
    String? openLabel,
  }) {
    final theme = Theme.of(context);
    return Semantics(
      key: key,
      expanded: expanded,
      child: Material(
        color: theme.colorScheme.surfaceContainerLow,
        child: Row(
          children: [
            Expanded(
              child: InkWell(
                onTap: onToggle,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        expanded ? Icons.expand_more : Icons.chevron_right,
                        size: 18,
                      ),
                      if (icon != null) ...[
                        const SizedBox(width: 4),
                        Icon(icon, size: 16, color: theme.colorScheme.primary),
                      ],
                      const SizedBox(width: 6),
                      Expanded(
                        child: Tooltip(
                          message: subtitle == null
                              ? title
                              : '$title\n$subtitle',
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                style: theme.textTheme.titleSmall,
                                overflow: TextOverflow.ellipsis,
                              ),
                              if (subtitle != null)
                                Text(
                                  subtitle,
                                  style: theme.textTheme.bodySmall,
                                  overflow: TextOverflow.ellipsis,
                                ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text('$count 项'),
                      if (abnormal > 0) ...[
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            '$abnormal 异常或未知',
                            style: TextStyle(
                              color: GcmColors.stateFailed(context),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            if (onOpen != null)
              IconButton(
                tooltip: openLabel,
                onPressed: onOpen,
                icon: const Icon(Icons.open_in_new, size: 16),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildRow(ContainerSnapshotInfo row, {bool nested = false}) {
    return _ContainerRow(
      key: Key('container-row-${_identity(row)}'),
      container: row,
      activity: _activities[row.id],
      selected: _selectedIdentity == _identity(row),
      nested: nested,
      onTap: () => _showDetail(row, toggle: true),
      onAction: (action) => _handleContainerAction(row, action),
    );
  }
}

/// 双行数据行（≥56；状态点 + 名称[本应用创建标记]）。
///
/// 次行展示镜像与端口，状态、运行时长与操作保持独立列。
class _ContainerRow extends StatelessWidget {
  const _ContainerRow({
    super.key,
    required this.container,
    required this.activity,
    required this.onTap,
    required this.onAction,
    this.selected = false,
    this.nested = false,
  });

  final ContainerSnapshotInfo container;
  final ContainerActivity? activity;
  final bool selected;
  final bool nested;
  final VoidCallback onTap;
  final ValueChanged<String> onAction;

  bool get _ownedByApp =>
      container.labels.keys.any((k) => k.startsWith('com.ghost233.'));

  bool get _busy =>
      activity != null || container.state == ContainerState.stopping;

  String get _status =>
      activity?.label ?? container.failure ?? container.state.label;

  String get _stateName {
    final current = activity;
    if (current == null) {
      return container.failure == null ? container.state.wireName : 'failed';
    }
    return switch (current) {
      ContainerActivity.creating || ContainerActivity.starting => 'starting',
      ContainerActivity.stopping => 'stopping',
      ContainerActivity.restarting => 'restarting',
      ContainerActivity.deleting => 'deleting',
    };
  }

  String get _ports => container.publishedPorts.isEmpty
      ? '—'
      : container.publishedPorts
            .map((p) => '${p.hostPort}→${p.containerPort}')
            .join(', ');

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final stateName = _stateName;
    final stateColor = GcmColors.stateColorOf(context, stateName);
    final secondaryStyle = monoTextStyle(context)?.copyWith(
      color: GcmColors.textSecondary(context),
      fontSize: theme.textTheme.bodySmall?.fontSize,
    );
    final imageName = container.image.split('/').last;
    final secondaryText = container.publishedPorts.isEmpty
        ? imageName
        : '$imageName · $_ports';
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      focusColor: scheme.primary.withValues(alpha: 0.18),
      highlightColor: scheme.primaryContainer.withValues(alpha: 0.35),
      splashColor: scheme.primaryContainer.withValues(alpha: 0.5),
      child: Container(
        constraints: const BoxConstraints(minHeight: 56),
        padding: EdgeInsets.fromLTRB(nested ? 28 : 14, 6, 6, 6),
        decoration: BoxDecoration(
          color: selected ? GcmColors.selectedRowSurface(context) : null,
          border: Border(
            left: BorderSide(
              width: 2,
              color: selected ? scheme.primary : Colors.transparent,
            ),
          ),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          children: [
            SizedBox(width: 22, child: StateDot(state: stateName, size: 8)),
            Expanded(
              flex: 8,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Tooltip(
                          message: container.id,
                          child: Text(
                            container.id,
                            style: theme.textTheme.bodyMedium,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      if (_ownedByApp) ...[
                        const SizedBox(width: 6),
                        const Flexible(child: AppOwnedTag()),
                      ],
                    ],
                  ),
                  const SizedBox(height: 4),
                  Tooltip(
                    message: '${container.image} · 端口 $_ports',
                    child: Text(
                      secondaryText,
                      style: secondaryStyle,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(
              width: 64,
              child: Tooltip(
                message: _status,
                child: Text(
                  _status,
                  key: Key(
                    'container-status-${container.dockerId ?? container.id}',
                  ),
                  style: theme.textTheme.bodySmall?.copyWith(color: stateColor),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            if (!_busy &&
                !container.kubernetesManaged &&
                (container.state == ContainerState.running ||
                    container.state == ContainerState.stopped))
              IconButton(
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 32,
                ),
                padding: EdgeInsets.zero,
                tooltip: container.state == ContainerState.running
                    ? '停止 ${container.id}'
                    : '启动 ${container.id}',
                onPressed: () => onAction(
                  container.state == ContainerState.running
                      ? 'quick-stop'
                      : 'quick-start',
                ),
                icon: Icon(
                  container.state == ContainerState.running
                      ? Icons.stop_outlined
                      : Icons.play_arrow_outlined,
                  size: 17,
                ),
              )
            else
              const SizedBox(width: 32),
            SizedBox(
              width: 36,
              child: PopupMenuButton<String>(
                key: Key(
                  'container-actions-${container.dockerId ?? container.id}',
                ),
                tooltip: _busy ? _status : '容器操作',
                enabled: !_busy,
                icon: _busy ? const GcmInlineSpinner() : null,
                onSelected: onAction,
                itemBuilder: (context) => [
                  const PopupMenuItem(value: 'inspect', child: Text('检查')),
                  const PopupMenuItem(value: 'logs', child: Text('查看日志')),
                  if (!container.kubernetesManaged) ...[
                    const PopupMenuItem(value: 'terminal', child: Text('打开终端')),
                    PopupMenuItem(
                      value: 'start',
                      enabled:
                          container.state == ContainerState.stopped ||
                          container.state == ContainerState.unknown,
                      child: const Text('启动'),
                    ),
                    PopupMenuItem(
                      value: 'stop',
                      enabled:
                          container.state == ContainerState.running ||
                          container.state == ContainerState.unknown,
                      child: const Text('停止'),
                    ),
                    const PopupMenuItem(value: 'restart', child: Text('重启')),
                    const PopupMenuItem(value: 'delete', child: Text('删除')),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

extension ContainerStateLabel on ContainerState {
  String get label => switch (this) {
    ContainerState.unknown => '未知',
    ContainerState.stopped => '已停止',
    ContainerState.running => '运行中',
    ContainerState.stopping => '停止中',
  };
}

extension ContainerActivityLabel on ContainerActivity {
  String get label => switch (this) {
    ContainerActivity.creating => '创建中',
    ContainerActivity.starting => '启动中',
    ContainerActivity.stopping => '停止中',
    ContainerActivity.restarting => '重启中',
    ContainerActivity.deleting => '删除中',
  };
}

/// 生命周期状态点（语义色经 GcmColors 映射，配文字标签使用）。
class ContainerStateDot extends StatelessWidget {
  const ContainerStateDot({super.key, required this.state});

  final ContainerState state;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 8,
      height: 8,
      decoration: BoxDecoration(
        color: GcmColors.stateColorOf(context, state.wireName),
        shape: BoxShape.circle,
      ),
    );
  }
}

/// 「本应用创建」标记（labels 含 com.ghost233.* 前缀）。
class AppOwnedTag extends StatelessWidget {
  const AppOwnedTag({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        '本应用创建',
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: scheme.onSecondaryContainer, fontSize: 10),
      ),
    );
  }
}

class _DetailEmptyState extends StatelessWidget {
  const _DetailEmptyState();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.inventory_2_outlined,
            size: 40,
            color: GcmColors.textSecondary(context),
          ),
          const SizedBox(height: 12),
          Text('选择一个容器查看详情', style: theme.textTheme.bodyMedium),
          const SizedBox(height: 4),
          Text(
            '列表会保持显示，可随时切换容器',
            style: theme.textTheme.bodySmall?.copyWith(
              color: GcmColors.textSecondary(context),
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onCreate});

  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.inbox_outlined,
            size: 40,
            color: theme.colorScheme.outline,
          ),
          const SizedBox(height: 12),
          Text('暂无容器', style: theme.textTheme.bodyMedium),
          const SizedBox(height: 4),
          Text(
            '从本地镜像创建第一个容器',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.outline,
            ),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            key: const Key('empty-create-container-button'),
            onPressed: onCreate,
            icon: const Icon(Icons.add, size: 16),
            label: const Text('新建容器'),
          ),
        ],
      ),
    );
  }
}

class _ErrorState extends StatelessWidget {
  const _ErrorState({required this.error, required this.onRetry});

  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.error_outline, size: 40, color: theme.colorScheme.error),
          const SizedBox(height: 12),
          Text('容器列表加载失败', style: theme.textTheme.bodyMedium),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 48),
            child: Text(
              error.toString(),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.outline,
              ),
              textAlign: TextAlign.center,
            ),
          ),
          const SizedBox(height: 16),
          FilledButton(onPressed: onRetry, child: const Text('重试')),
        ],
      ),
    );
  }
}

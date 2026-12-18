/// 容器页（#17/#18）：列表 + 检查器标签页 + 生命周期写操作。
///
/// 数据源 = ContainerService：snapshots 与 activityChanges broadcast。
/// 原生四态和创建/启动/停止/重启/删除合成态都在列表即时呈现；
/// UI 只收集确认和表单输入，状态分叉与 per-resource 锁归 Service。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/placeholders.dart';
import '../../app/refresh_scope.dart';
import '../../services/compose_service.dart';
import '../../services/container_models.dart';
import '../../services/directory_registry.dart';
import '../../services/container_service.dart';
import '../../services/errors.dart';
import '../../services/resource_events.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/desktop_layout.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart' hide formatBytes;
import '../resource_browser.dart';
import '../system/readiness_controller.dart';
import 'container_detail.dart';
import 'container_dialogs.dart';

export 'container_dialogs.dart'
    show
        ContainerCreateDraft,
        showContainerCreateDialog,
        showCreateContainerDialog;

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
    this.selectContainerId,
    this.runImageRequest,
  });

  final ContainerService service;
  final ReadinessController controller;
  final DesktopLayout? layout;
  final DirectoryRegistry? directoryRegistry;
  final VoidCallback? onOpenKubernetes;
  final VoidCallback? onOpenCompose;
  final ValueChanged<String>? onOpenProtection;
  final bool managePolling;

  /// Optional external request selecting a container by `dockerId` or `id`.
  final ValueListenable<String?>? selectContainerId;

  /// Optional external request opening the create dialog with a prefilled image.
  final ValueListenable<String?>? runImageRequest;

  /// 「打开引导检查」次按钮（跳到运行时页），与占位页语义一致。
  final VoidCallback onOpenRuntime;

  @override
  State<ContainersPage> createState() => _ContainersPageState();
}

class _ContainersPageState extends State<ContainersPage>
    with AppRefreshSubscriber<ContainersPage> {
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
  int _ownersGeneration = 0;
  late bool _ownersLoaded = widget.directoryRegistry == null;
  bool _ownershipError = false;
  bool _multiSelect = false;
  bool _batchBusy = false;
  bool _pruning = false;
  final Set<String> _selectedBatchIds = <String>{};
  String? _pendingSelectContainerId;
  String? _pendingRunImage;
  String? _lastHandledRunImage;
  bool _createDialogOpen = false;

  String _identity(ContainerSnapshotInfo row) => row.dockerId ?? row.id;
  StreamSubscription<List<ContainerSnapshotInfo>>? _sub;
  StreamSubscription<Map<String, ContainerActivity>>? _activitySub;
  Map<String, ContainerActivity> _activities = const {};

  bool get _ready => widget.controller.readiness?.ready ?? false;

  @override
  Set<ResourceDomain> get refreshDomains => const {
    ResourceDomain.containers,
    ResourceDomain.projects,
    ResourceDomain.directories,
    ResourceDomain.system,
  };

  @override
  void onAppRefresh(Set<ResourceDomain> domains) {
    if (!_ready) return;
    if (widget.directoryRegistry != null) {
      unawaited(_loadOwners());
    }
  }

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_syncWithReadiness);
    widget.selectContainerId?.addListener(_handleSelectContainerRequest);
    widget.runImageRequest?.addListener(_handleRunImageRequest);
    _pendingSelectContainerId = widget.selectContainerId?.value?.trim();
    if (_pendingSelectContainerId?.isEmpty ?? false) {
      _pendingSelectContainerId = null;
    }
    final initialRunImage = widget.runImageRequest?.value?.trim();
    if (initialRunImage != null && initialRunImage.isNotEmpty) {
      _pendingRunImage = initialRunImage;
    }
    _syncWithReadiness();
  }

  @override
  void didUpdateWidget(covariant ContainersPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectContainerId != widget.selectContainerId) {
      oldWidget.selectContainerId?.removeListener(
        _handleSelectContainerRequest,
      );
      widget.selectContainerId?.addListener(_handleSelectContainerRequest);
      _handleSelectContainerRequest();
    }
    if (oldWidget.directoryRegistry != widget.directoryRegistry) {
      _ownersGeneration++;
      _owners = const {};
      _ownershipError = false;
      _ownersLoaded = widget.directoryRegistry == null;
      _pruneBatchSelection();
      if (_ready && widget.directoryRegistry != null) {
        unawaited(_loadOwners());
      }
    }
    if (oldWidget.runImageRequest != widget.runImageRequest) {
      oldWidget.runImageRequest?.removeListener(_handleRunImageRequest);
      _lastHandledRunImage = null;
      widget.runImageRequest?.addListener(_handleRunImageRequest);
      _handleRunImageRequest();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncWithReadiness);
    widget.selectContainerId?.removeListener(_handleSelectContainerRequest);
    widget.runImageRequest?.removeListener(_handleRunImageRequest);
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
      _tryApplyPendingRunImage();
    } else if (!_ready && _sub != null) {
      _teardown();
    }
    if (mounted) setState(() {});
  }

  void _handleSelectContainerRequest() {
    final target = widget.selectContainerId?.value?.trim();
    if (target == null || target.isEmpty) {
      _pendingSelectContainerId = null;
      return;
    }
    _pendingSelectContainerId = target;
    _tryApplyPendingSelect();
  }

  void _tryApplyPendingSelect() {
    final target = _pendingSelectContainerId;
    if (target == null || !mounted) return;
    for (final row in _snapshot) {
      if (_identity(row) == target || row.id == target) {
        _pendingSelectContainerId = null;
        setState(() {
          if (_query.isNotEmpty && !_matches(row)) {
            _search.clear();
            _searchVisible = false;
          }
          _selectedIdentity = _identity(row);
          _pruneBatchSelection();
        });
        return;
      }
    }
  }

  void _handleRunImageRequest() {
    final image = widget.runImageRequest?.value?.trim();
    if (image == null || image.isEmpty) {
      _lastHandledRunImage = null;
      _pendingRunImage = null;
      return;
    }
    if (image == _lastHandledRunImage) return;
    _pendingRunImage = image;
    _tryApplyPendingRunImage();
  }

  void _tryApplyPendingRunImage() {
    final image = _pendingRunImage;
    if (image == null || !_ready || _createDialogOpen || !mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_ready || _createDialogOpen) return;
      final pending = _pendingRunImage;
      if (pending == null) return;
      _pendingRunImage = null;
      _lastHandledRunImage = pending;
      unawaited(_createContainer(initialImage: pending));
    });
    WidgetsBinding.instance.scheduleFrame();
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
      _pruneBatchSelection();
    });
    _tryApplyPendingSelect();
    _tryApplyPendingRunImage();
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
    final generation = ++_ownersGeneration;
    try {
      final owners = await registry.containerOwners();
      if (!mounted || generation != _ownersGeneration) return;
      setState(() {
        _owners = owners;
        _ownersLoaded = true;
        _ownershipError = false;
        _pruneBatchSelection();
      });
    } catch (_) {
      if (!mounted || generation != _ownersGeneration) return;
      setState(() {
        _owners = const {};
        _ownersLoaded = true;
        _ownershipError = true;
        _pruneBatchSelection();
      });
    }
  }

  Future<void> _createContainer({String? initialImage}) async {
    if (_createDialogOpen) return;
    _createDialogOpen = true;
    String? createdId;
    ContainerCreateDraft? draft;
    try {
      draft = await showContainerCreateDialog(
        context,
        initialImage: initialImage,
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
    } finally {
      _createDialogOpen = false;
    }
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
      case 'copy-id':
        unawaited(_copyContainerId(container.dockerId ?? container.id));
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
    if (action == 'rename') {
      final newName = await showContainerRenameDialog(context, container);
      if (!mounted || newName == null || !_stillPresent(container)) return;
      await _runAction(() async {
        await widget.service.rename(id, newName, dockerId: dockerId);
        if (mounted && dockerId == null && _selectedIdentity == id) {
          setState(() => _selectedIdentity = newName);
        }
      });
      return;
    }
    if (action == 'kill') {
      final signal = await showContainerKillDialog(context, container);
      if (!mounted || signal == null || !_stillPresent(container)) return;
      await _runAction(
        () => widget.service.kill(id, signal: signal, dockerId: dockerId),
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
    final (title, message, confirmText, destructive) = switch (action) {
      'start' => ('启动容器', '确定启动容器「${container.id}」吗？', '启动', false),
      'stop' => (
        '停止容器',
        '将先优雅停止「${container.id}」，5 秒后仍未退出会由 runtime 发送 SIGKILL。',
        '停止',
        true,
      ),
      'restart' => (
        '重启容器',
        '将先停止再启动「${container.id}」，该合成操作不是原子操作。',
        '重启',
        false,
      ),
      'pause' => ('暂停容器', '确定暂停容器「${container.id}」内的所有进程吗？', '暂停', false),
      'unpause' => ('恢复容器', '确定恢复已暂停的容器「${container.id}」吗？', '恢复', false),
      _ => ('', '', '', false),
    };
    if (title.isEmpty) return;
    final confirmed = await showContainerConfirmation(
      context,
      title: title,
      message: message,
      confirmText: confirmText,
      destructive: destructive,
    );
    if (!mounted || !confirmed || !_stillPresent(container)) return;
    await _runAction(
      () => switch (action) {
        'start' => widget.service.start(id, dockerId: dockerId),
        'stop' => _stopContainer(id, dockerId),
        'restart' => widget.service.restart(id, dockerId: dockerId),
        'pause' => widget.service.pause(id, dockerId: dockerId),
        'unpause' => widget.service.unpause(id, dockerId: dockerId),
        _ => Future<void>.value(),
      },
    );
  }

  Future<void> _copyContainerId(String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('已复制容器 ID'),
          duration: Duration(seconds: 1),
        ),
      );
  }

  Future<void> _pruneStopped() async {
    if (_pruning) return;
    final choice = await showContainerPruneDialog(context);
    if (!mounted || choice == null || _pruning) return;
    setState(() => _pruning = true);
    try {
      final result = await widget.service.pruneStopped(
        labelFilter: choice.labelFilter,
      );
      if (!mounted) return;
      final reclaimed = result.reclaimedBytes == null
          ? ''
          : '，释放 ${formatBytes(result.reclaimedBytes)}';
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text('已清理 ${result.deletedIds.length} 个已停止容器$reclaimed'),
          ),
        );
      unawaited(_refresh());
    } catch (error) {
      _showActionError(error);
    } finally {
      if (mounted) setState(() => _pruning = false);
    }
  }

  bool _isRowVisible(ContainerSnapshotInfo row) {
    if (!_matches(row)) return false;
    if (_rawView || row.state != ContainerState.stopped) return true;
    if (_query.isNotEmpty || _layout.stoppedExpanded) return true;
    return _abnormal(row) ||
        _activities.containsKey(row.id) ||
        _identity(row) == _createdIdentity ||
        _identity(row) == _selectedIdentity;
  }

  bool _isBatchEligible(ContainerSnapshotInfo row) {
    if (row.kubernetesManaged) return false;
    if (_groupOf(row).$1 != 'standalone') return false;
    if (row.labels['com.ghost233.resource.role']?.isNotEmpty == true) {
      return false;
    }
    if (widget.directoryRegistry != null &&
        (!_ownersLoaded || _ownershipError)) {
      return false;
    }
    if (row.dockerId != null && _owners.containsKey(row.dockerId)) return false;
    if (_activities.containsKey(row.id) ||
        row.state == ContainerState.stopping) {
      return false;
    }
    return true;
  }

  void _pruneBatchSelection() {
    if (_selectedBatchIds.isEmpty) return;
    final eligible = {
      for (final row in _snapshot)
        if (_isRowVisible(row) && _isBatchEligible(row)) _identity(row),
    };
    _selectedBatchIds.retainAll(eligible);
  }

  void _toggleMultiSelect() {
    setState(() {
      _multiSelect = !_multiSelect;
      _selectedBatchIds.clear();
    });
  }

  Future<void> _runBatchAction(String action) async {
    if (_batchBusy || _selectedBatchIds.isEmpty) return;
    final targets = _snapshot
        .where(
          (row) =>
              _selectedBatchIds.contains(_identity(row)) &&
              _isRowVisible(row) &&
              _isBatchEligible(row),
        )
        .toList(growable: false);
    if (targets.isEmpty) return;
    final (title, confirmText, destructive, allowForce) = switch (action) {
      'start' => ('批量启动容器', '启动 (${targets.length})', false, false),
      'stop' => ('批量停止容器', '停止 (${targets.length})', true, false),
      'delete' => ('批量删除容器', '删除 (${targets.length})', true, true),
      _ => ('', '', false, false),
    };
    if (title.isEmpty) return;
    final choice = await showContainerBatchConfirmDialog(
      context,
      title: title,
      confirmText: confirmText,
      containers: targets,
      destructive: destructive,
      allowForce: allowForce,
    );
    if (!mounted || choice == null) return;
    setState(() => _batchBusy = true);
    var succeeded = 0;
    final failures = <String>[];
    for (final row in targets) {
      if (!_snapshot.any((c) => _identity(c) == _identity(row))) {
        failures.add('${row.id}：容器已变化');
        continue;
      }
      try {
        switch (action) {
          case 'start':
            await widget.service.start(row.id, dockerId: row.dockerId);
          case 'stop':
            await _stopContainer(row.id, row.dockerId);
          case 'delete':
            await widget.service.delete(
              row.id,
              force: choice.force,
              dockerId: row.dockerId,
            );
        }
        succeeded++;
        _selectedBatchIds.remove(_identity(row));
      } catch (error) {
        failures.add('${row.id}：$error');
      }
    }
    if (!mounted) return;
    setState(() {
      _batchBusy = false;
      if (failures.isEmpty) {
        _multiSelect = false;
        _selectedBatchIds.clear();
      }
    });
    final summary = failures.isEmpty
        ? '$title完成：成功 $succeeded 项'
        : '$title完成：成功 $succeeded 项，失败 ${failures.length} 项（${failures.first}）';
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(summary)));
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
      _pruneBatchSelection();
    });
  }

  void _closeDetail() {
    setState(() {
      _selectedIdentity = null;
      _pruneBatchSelection();
    });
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
          final list = CallbackShortcuts(
            bindings: {
              if (_searchVisible)
                const SingleActivator(LogicalKeyboardKey.escape): _hideSearch,
            },
            child: Column(
              key: const Key('containers-list-pane'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildToolbar(context),
                Expanded(child: _buildBody(context)),
              ],
            ),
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
                  onAction: (action) =>
                      _handleContainerAction(selected, action),
                  onBack: _closeDetail,
                );
          final width = _layout.listWidth('containers');
          final visibleWidth = width.clamp(
            280.0,
            (constraints.maxWidth - 370).clamp(280.0, 680.0),
          );
          return CallbackShortcuts(
            bindings: {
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
    final composing = _search.value.composing;
    if (composing.isValid && !composing.isCollapsed) return;
    _search.clear();
    setState(() {
      _searchVisible = false;
      _pruneBatchSelection();
    });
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
                width: 30,
                child: PopupMenuButton<bool>(
                  tooltip: '容器视图',
                  padding: EdgeInsets.zero,
                  icon: const Icon(Icons.filter_list, size: 17),
                  onSelected: (value) => setState(() {
                    _rawView = value;
                    _pruneBatchSelection();
                  }),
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
              SizedBox(
                width: 30,
                child: PopupMenuButton<String>(
                  key: const Key('containers-toolbar-more'),
                  tooltip: '更多操作',
                  padding: EdgeInsets.zero,
                  icon: const Icon(Icons.more_horiz, size: 17),
                  onSelected: (value) {
                    if (value == 'toggle-multi') {
                      _toggleMultiSelect();
                    } else if (value == 'prune') {
                      unawaited(_pruneStopped());
                    }
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'toggle-multi',
                      enabled: _multiSelect || _ownersLoaded,
                      child: Text(_multiSelect ? '退出批量选择' : '批量选择'),
                    ),
                    PopupMenuItem(
                      value: 'prune',
                      enabled: !_pruning,
                      child: Text(_pruning ? '正在清理已停止容器…' : '清理已停止容器'),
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
          if (_multiSelect) ...[
            const SizedBox(height: 6),
            _buildBatchBar(context),
          ],
        ],
      ),
    );
  }

  Widget _buildBatchBar(BuildContext context) {
    final theme = Theme.of(context);
    final hasSelection = _selectedBatchIds.isNotEmpty;
    final eligibleVisible = _snapshot
        .where((row) => _isRowVisible(row) && _isBatchEligible(row))
        .toList(growable: false);
    return Material(
      color: theme.colorScheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Wrap(
          spacing: 4,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              '已选 ${_selectedBatchIds.length} 项',
              style: theme.textTheme.bodySmall,
            ),
            TextButton(
              onPressed: _batchBusy || eligibleVisible.isEmpty
                  ? null
                  : () => setState(() {
                      for (final row in eligibleVisible) {
                        _selectedBatchIds.add(_identity(row));
                      }
                    }),
              child: const Text('全选可选'),
            ),
            TextButton(
              onPressed: _batchBusy || !hasSelection
                  ? null
                  : () => _runBatchAction('start'),
              child: const Text('启动'),
            ),
            TextButton(
              onPressed: _batchBusy || !hasSelection
                  ? null
                  : () => _runBatchAction('stop'),
              child: const Text('停止'),
            ),
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: GcmColors.destructive(context),
              ),
              onPressed: _batchBusy || !hasSelection
                  ? null
                  : () => _runBatchAction('delete'),
              child: const Text('删除'),
            ),
            TextButton(
              onPressed: _batchBusy ? null : _toggleMultiSelect,
              child: const Text('完成'),
            ),
          ],
        ),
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
      constraints: const BoxConstraints.tightFor(width: 30, height: 32),
    );
  }

  void _searchChanged() => setState(() {
    if (_selected == null) _selectedIdentity = null;
    _pruneBatchSelection();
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
                    if (shownStopped) {
                      setState(_pruneBatchSelection);
                    }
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
    final identity = _identity(row);
    final eligible = _isBatchEligible(row);
    final checked = _selectedBatchIds.contains(identity);
    void toggleChecked() {
      if (!eligible) return;
      setState(() {
        if (checked) {
          _selectedBatchIds.remove(identity);
        } else {
          _selectedBatchIds.add(identity);
        }
      });
    }

    return _ContainerRow(
      key: Key('container-row-$identity'),
      container: row,
      activity: _activities[row.id],
      selected: _selectedIdentity == identity,
      nested: nested,
      multiSelect: _multiSelect,
      batchEligible: eligible,
      batchChecked: checked,
      onToggleBatch: toggleChecked,
      onTap: _multiSelect
          ? toggleChecked
          : () => _showDetail(row, toggle: true),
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
    this.multiSelect = false,
    this.batchEligible = false,
    this.batchChecked = false,
    this.onToggleBatch,
  });

  final ContainerSnapshotInfo container;
  final ContainerActivity? activity;
  final bool selected;
  final bool nested;
  final bool multiSelect;
  final bool batchEligible;
  final bool batchChecked;
  final VoidCallback? onToggleBatch;
  final VoidCallback onTap;
  final ValueChanged<String> onAction;

  bool get _ownedByApp =>
      container.labels.keys.any((k) => k.startsWith('com.ghost233.'));

  bool get _busy =>
      activity != null || container.state == ContainerState.stopping;

  String get _status =>
      activity?.label ??
      container.failure ??
      (container.paused ? '已暂停' : container.state.label);

  String get _stateName {
    final current = activity;
    if (current == null) {
      if (container.failure != null) return 'failed';
      return container.paused ? 'paused' : container.state.wireName;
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
    final identity = container.dockerId ?? container.id;
    return LayoutBuilder(
      builder: (context, constraints) {
        final showExtraInline = !multiSelect && constraints.maxWidth >= 320;
        final canQuickToggle =
            !_busy &&
            !container.kubernetesManaged &&
            (container.state == ContainerState.running ||
                container.state == ContainerState.stopped);
        return InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(6),
          focusColor: scheme.primary.withValues(alpha: 0.18),
          highlightColor: scheme.primaryContainer.withValues(alpha: 0.35),
          splashColor: scheme.primaryContainer.withValues(alpha: 0.5),
          child: Container(
            constraints: const BoxConstraints(minHeight: 56),
            padding: EdgeInsets.fromLTRB(nested ? 22 : 10, 6, 4, 6),
            decoration: BoxDecoration(
              color: selected ? GcmColors.selectedRowSurface(context) : null,
              border: Border(
                left: BorderSide(
                  width: 2,
                  color: selected
                      ? scheme.primary
                      : scheme.primary.withValues(alpha: 0),
                ),
              ),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Row(
              children: [
                if (multiSelect)
                  Tooltip(
                    message: batchEligible ? '选择此容器' : '受保护或非独立容器不可批量操作',
                    child: SizedBox(
                      width: 28,
                      height: 28,
                      child: Checkbox(
                        key: Key('container-batch-$identity'),
                        value: batchChecked,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                        onChanged: batchEligible
                            ? (_) => onToggleBatch?.call()
                            : null,
                      ),
                    ),
                  ),
                SizedBox(width: 18, child: StateDot(state: stateName, size: 8)),
                Expanded(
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
                const SizedBox(width: 4),
                SizedBox(
                  width: 54,
                  child: Tooltip(
                    message: _status,
                    child: Text(
                      _status,
                      key: Key('container-status-$identity'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: stateColor,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                if (!multiSelect) ...[
                  if (canQuickToggle)
                    IconButton(
                      constraints: const BoxConstraints.tightFor(
                        width: 24,
                        height: 28,
                      ),
                      padding: EdgeInsets.zero,
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                      ),
                      tooltip: container.state == ContainerState.running
                          ? '停止 ${container.id}'
                          : '启动 ${container.id}',
                      onPressed: () => onAction(
                        container.state == ContainerState.running
                            ? 'stop'
                            : 'quick-start',
                      ),
                      icon: Icon(
                        container.state == ContainerState.running
                            ? Icons.stop_outlined
                            : Icons.play_arrow_outlined,
                        size: 15,
                      ),
                    )
                  else
                    const SizedBox(width: 24),
                  if (showExtraInline &&
                      !_busy &&
                      !container.kubernetesManaged) ...[
                    IconButton(
                      constraints: const BoxConstraints.tightFor(
                        width: 24,
                        height: 28,
                      ),
                      padding: EdgeInsets.zero,
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                      ),
                      tooltip: '重启 ${container.id}',
                      onPressed: () => onAction('restart'),
                      icon: const Icon(Icons.restart_alt, size: 15),
                    ),
                    IconButton(
                      constraints: const BoxConstraints.tightFor(
                        width: 24,
                        height: 28,
                      ),
                      padding: EdgeInsets.zero,
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                      ),
                      tooltip: '删除 ${container.id}',
                      color: GcmColors.destructive(context),
                      onPressed: () => onAction('delete'),
                      icon: const Icon(Icons.delete_outline, size: 15),
                    ),
                  ],
                  SizedBox(
                    width: 28,
                    height: 28,
                    child: PopupMenuButton<String>(
                      key: Key('container-actions-$identity'),
                      tooltip: _busy ? _status : '容器操作',
                      padding: EdgeInsets.zero,
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                      ),
                      enabled: !_busy,
                      icon: _busy
                          ? const GcmInlineSpinner()
                          : const Icon(Icons.more_vert, size: 16),
                      onSelected: onAction,
                      itemBuilder: (context) => [
                        const PopupMenuItem(
                          value: 'inspect',
                          child: Text('检查'),
                        ),
                        const PopupMenuItem(value: 'logs', child: Text('查看日志')),
                        const PopupMenuItem(
                          value: 'copy-id',
                          child: Text('复制 ID'),
                        ),
                        if (!container.kubernetesManaged) ...[
                          const PopupMenuItem(
                            value: 'terminal',
                            child: Text('打开终端'),
                          ),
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
                          const PopupMenuItem(
                            value: 'restart',
                            child: Text('重启'),
                          ),
                          PopupMenuItem(
                            value: container.paused ? 'unpause' : 'pause',
                            enabled:
                                container.state == ContainerState.running ||
                                container.paused,
                            child: Text(container.paused ? '恢复' : '暂停'),
                          ),
                          const PopupMenuItem(
                            value: 'rename',
                            child: Text('重命名'),
                          ),
                          PopupMenuItem(
                            value: 'kill',
                            enabled:
                                container.state == ContainerState.running ||
                                container.state == ContainerState.unknown,
                            child: const Text('发送信号 (kill)'),
                          ),
                          const PopupMenuDivider(),
                          const PopupMenuItem(
                            value: 'delete',
                            child: Text('删除'),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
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
  const ContainerStateDot({
    super.key,
    required this.state,
    this.paused = false,
  });

  final ContainerState state;
  final bool paused;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 8,
      height: 8,
      decoration: BoxDecoration(
        color: GcmColors.stateColorOf(
          context,
          paused ? 'paused' : state.wireName,
        ),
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

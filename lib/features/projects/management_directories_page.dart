/// 管理目录（工作区）主页：三栏/窄窗逐级浏览、目录登记与移除登记、
/// 按能力展示详情标签页（概览/资源/依赖/构建镜像/回收/记录），并收口旧 ProjectsPage 能力。
library;

import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/refresh_scope.dart';
import '../../services/container_models.dart';
import '../../services/container_service.dart';
import '../../services/directory_registry.dart';
import '../../services/errors.dart';
import '../../services/image_service.dart';
import '../../services/kubernetes_service.dart';
import '../../services/project_cleanup.dart';
import '../../services/project_service.dart';
import '../../services/resource_events.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/desktop_layout.dart';
import '../../ui/text.dart';
import '../containers/container_detail.dart' show ContainerLogTab;
import '../containers/container_dialogs.dart' show showContainerConfirmation;
import '../keyboard_shortcuts.dart';
import '../resource_browser.dart' show kWideDetailBreakpoint;
import 'cleanup_labels.dart';
import 'cleanup_preview_panel.dart';
import 'cleanup_result_view.dart';
import 'directory_build_images_tab.dart';
import 'directory_cleanup_policy_dialog.dart';
import 'directory_cleanup_preview_dialog.dart';
import 'projects_page.dart';
import 'startup_inventory_dialog.dart';

class ManagementDirectoriesPage extends StatefulWidget {
  const ManagementDirectoriesPage({
    super.key,
    required this.service,
    required this.layout,
    this.legacyProjects,
    this.kubernetes,
    this.containerService,
    this.imageService,
    this.selectDirectory,
    this.selectDirectoryPath,
    this.onRegisterDirectory,
    this.onUnregisterDirectory,
  });

  final ProjectService service;
  final DesktopLayout layout;

  /// 旧版「按项目名称管理」兼容入口（Wave 2a 合并后可移除）。
  final Widget? legacyProjects;
  final KubernetesService? kubernetes;
  final ContainerService? containerService;
  final ImageService? imageService;

  /// 可选目录选择钩子（测试注入；缺省使用 `file_selector` 的 `getDirectoryPath`）。
  final Future<String?> Function()? selectDirectory;

  /// 可选外部目录跳转请求（与 `ContainersPage.selectContainerId` 一致）。
  final ValueListenable<String?>? selectDirectoryPath;

  /// 可选目录登记回调（缺省使用 `service.directoryRegistry.registerImageHistoryDirectory`）。
  /// 若返回非空规范路径 [String]，将用于选中新登记的目录。
  final Future<Object?> Function(String path)? onRegisterDirectory;

  /// 可选移除登记回调（仅移除本地登记，绝不删除磁盘、Docker 或 Kubernetes 对象）。
  /// 接入 `service.unregisterDirectory`；[forceUnverifiedLegacy] 仅在用户二次明确确认后用于清除旧版遗留的未核实创建意图。
  final Future<void> Function(String path, {bool forceUnverifiedLegacy})?
  onUnregisterDirectory;

  @override
  State<ManagementDirectoriesPage> createState() =>
      _ManagementDirectoriesPageState();
}

class _ManagementDirectoriesPageState extends State<ManagementDirectoriesPage>
    with AppRefreshSubscriber<ManagementDirectoriesPage> {
  static const _layoutPage = 'management-directory';
  static const _registeredGroup = 'registered';

  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  late Future<Map<String, String>> _directories;
  Map<String, String> _knownPaths = const <String, String>{};
  int _loadGeneration = 0;
  bool _loadingDirectories = false;
  String? _selectedPath;
  String? _pendingSelectDirectoryPath;
  bool _refreshedForPendingSelect = false;
  bool _legacy = false;
  bool _wide = false;
  bool _registering = false;
  bool _unregistering = false;

  ContainerService? get _effectiveContainerService =>
      widget.containerService ??
      (widget.legacyProjects is ProjectsPage
          ? (widget.legacyProjects! as ProjectsPage).containerService
          : null);

  ImageService? get _effectiveImageService =>
      widget.imageService ??
      (widget.legacyProjects is ProjectsPage
          ? (widget.legacyProjects! as ProjectsPage).imageService
          : null);

  @override
  Set<ResourceDomain> get refreshDomains => const {
    ResourceDomain.projects,
    ResourceDomain.directories,
    ResourceDomain.compose,
    ResourceDomain.kubernetes,
  };

  @override
  void onAppRefresh(Set<ResourceDomain> domains) {
    if (_loadingDirectories || _registering || _unregistering) return;
    _refresh();
  }

  @override
  void initState() {
    super.initState();
    widget.selectDirectoryPath?.addListener(_handleSelectDirectoryRequest);
    final initialPath = widget.selectDirectoryPath?.value?.trim();
    if (initialPath != null && initialPath.isNotEmpty) {
      _pendingSelectDirectoryPath = initialPath;
    }
    _directories = _fetchDirectories();
  }

  @override
  void didUpdateWidget(covariant ManagementDirectoriesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectDirectoryPath != widget.selectDirectoryPath) {
      oldWidget.selectDirectoryPath?.removeListener(
        _handleSelectDirectoryRequest,
      );
      widget.selectDirectoryPath?.addListener(_handleSelectDirectoryRequest);
      _handleSelectDirectoryRequest();
    }
  }

  @override
  void dispose() {
    widget.selectDirectoryPath?.removeListener(_handleSelectDirectoryRequest);
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<Map<String, String>> _fetchDirectories() async {
    final generation = ++_loadGeneration;
    _loadingDirectories = true;
    try {
      final result = await widget.service.managedDirectoryStatuses();
      if (mounted && generation == _loadGeneration) {
        _knownPaths = result;
        _loadingDirectories = false;
        _tryApplyPendingSelect(allowRefresh: false);
      }
      return result;
    } catch (_) {
      if (mounted && generation == _loadGeneration) {
        _loadingDirectories = false;
      }
      rethrow;
    }
  }

  void _handleSelectDirectoryRequest() {
    final target = widget.selectDirectoryPath?.value?.trim();
    if (target == null || target.isEmpty) {
      _pendingSelectDirectoryPath = null;
      _refreshedForPendingSelect = false;
      return;
    }
    _pendingSelectDirectoryPath = target;
    _refreshedForPendingSelect = false;
    _tryApplyPendingSelect(allowRefresh: true);
  }

  void _tryApplyPendingSelect({required bool allowRefresh}) {
    final target = _pendingSelectDirectoryPath;
    if (target == null || !mounted) return;
    if (_knownPaths.containsKey(target)) {
      _pendingSelectDirectoryPath = null;
      _refreshedForPendingSelect = false;
      setState(() {
        final query = _search.text.trim().toLowerCase();
        if (query.isNotEmpty && !target.toLowerCase().contains(query)) {
          _search.clear();
        }
        _legacy = false;
        _selectedPath = target;
      });
      return;
    }
    if (allowRefresh && !_loadingDirectories && !_refreshedForPendingSelect) {
      _refreshedForPendingSelect = true;
      _refresh();
    }
  }

  void _refresh() => setState(() {
    _directories = _fetchDirectories();
  });

  void _returnToSearch() {
    setState(() {
      _selectedPath = null;
      _legacy = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  Future<void> _registerDirectory() async {
    if (_registering) return;
    setState(() => _registering = true);
    try {
      final picked =
          await (widget.selectDirectory?.call() ??
              getDirectoryPath(confirmButtonText: '登记管理目录'));
      if (!mounted || picked == null) return;
      String selectedPath = picked;
      final custom = widget.onRegisterDirectory;
      if (custom != null) {
        final returned = await custom(picked);
        if (returned is String && returned.isNotEmpty) {
          selectedPath = returned;
        }
      } else {
        final registry = widget.service.directoryRegistry;
        final canonical = await registry.canonicalPath(picked);
        final identity = await registry.directoryIdentity(canonical);
        if (identity == null) {
          throw const GcmException(GcmErrorCode.conflict, '无法核实管理目录身份。');
        }
        await registry.registerImageHistoryDirectory(canonical, identity);
        selectedPath = canonical;
      }
      if (!mounted) return;
      setState(() {
        _selectedPath = selectedPath;
        _directories = _fetchDirectories();
      });
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('已登记管理目录 ${_directoryName(selectedPath)}')),
        );
    } on Object catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('登记管理目录失败：$error')));
      }
    } finally {
      if (mounted) setState(() => _registering = false);
    }
  }

  static bool _isUnverifiedLegacyIntentConflict(Object error) =>
      error is GcmException &&
      error.code == GcmErrorCode.conflict &&
      (error.hint?.contains('forceUnverifiedLegacy') ?? false);

  Future<bool?> _confirmForceClearLegacyUnregister(String path) =>
      showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('强制清除旧版遗留意图'),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(path, style: monoTextStyle(context)),
                const SizedBox(height: 10),
                const Text(
                  '该管理目录存在缺少目录身份记录的旧版（v1.1.9）未完成创建意图，常规移除已拦截。\n'
                  '若确认来自旧版迁移，可强制清除这些未核实的遗留意图并移除本地登记。\n'
                  '仅清除本地登记与遗留意图记录，不会删除磁盘文件、容器、镜像、数据卷或 Kubernetes 对象；已核实的未完成意图仍会被阻止。',
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: GcmColors.destructive(context),
                foregroundColor: Theme.of(context).colorScheme.onError,
              ),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('强制清除遗留意图并移除'),
            ),
          ],
        ),
      );

  void _completeUnregister(String path) {
    setState(() {
      if (_selectedPath == path) _selectedPath = null;
      _directories = _fetchDirectories();
    });
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('已移除登记 ${_directoryName(path)}')));
  }

  void _showUnregisterFailure(Object error) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('移除登记失败：$error')));
  }

  Future<void> _confirmUnregisterDirectory(String path) async {
    final unregister = widget.onUnregisterDirectory;
    if (unregister == null || _unregistering) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移除目录登记'),
        content: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(path, style: monoTextStyle(context)),
              const SizedBox(height: 10),
              const Text(
                '确认移除此管理目录的本地登记？\n'
                '仅移除登记记录，不会删除磁盘文件、容器、镜像、数据卷或 Kubernetes 对象。',
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: GcmColors.destructive(context),
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('移除登记'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || _unregistering) return;
    setState(() => _unregistering = true);
    try {
      await unregister(path, forceUnverifiedLegacy: false);
      if (!mounted) return;
      _completeUnregister(path);
    } on Object catch (error) {
      if (!mounted) return;
      if (_isUnverifiedLegacyIntentConflict(error)) {
        final forceConfirmed = await _confirmForceClearLegacyUnregister(path);
        if (!mounted || forceConfirmed != true) return;
        try {
          await unregister(path, forceUnverifiedLegacy: true);
          if (!mounted) return;
          _completeUnregister(path);
        } on Object catch (retryError) {
          if (mounted) _showUnregisterFailure(retryError);
        }
        return;
      }
      _showUnregisterFailure(error);
    } finally {
      if (mounted) setState(() => _unregistering = false);
    }
  }

  void _openPreview({
    String? path,
    CleanupPreviewMode mode = CleanupPreviewMode.history,
    WorkspacePowerAction? powerAction,
  }) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (_) => DirectoryCleanupPreviewDialog(
          service: widget.service,
          kubernetes: widget.kubernetes,
          initialDirectory: path,
          initialMode: mode,
          initialPowerAction: powerAction,
          onChanged: _refresh,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final legacyProjects = widget.legacyProjects;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): () {
          if (_wide) {
            _searchFocus.requestFocus();
          } else {
            _returnToSearch();
          }
        },
      },
      child: Focus(
        autofocus: true,
        onKeyEvent: (_, event) =>
            handleEscapeKeyEvent(event, _legacy ? _returnToSearch : null),
        child: _legacy && legacyProjects != null
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextButton.icon(
                    onPressed: _returnToSearch,
                    icon: const Icon(Icons.chevron_left),
                    label: const Text('返回管理目录'),
                  ),
                  Expanded(child: legacyProjects),
                ],
              )
            : FutureBuilder<Map<String, String>>(
                future: _directories,
                builder: (context, snapshot) => ListenableBuilder(
                  listenable: widget.layout,
                  builder: (context, _) => LayoutBuilder(
                    builder: (context, constraints) =>
                        _buildBrowser(context, snapshot, constraints.maxWidth),
                  ),
                ),
              ),
      ),
    );
  }

  Widget _buildBrowser(
    BuildContext context,
    AsyncSnapshot<Map<String, String>> snapshot,
    double width,
  ) {
    _wide = width >= kWideDetailBreakpoint;
    final paths = snapshot.data ?? const <String, String>{};
    final selected = _selectedPath;
    final status = paths[selected];
    final detail = selected == null || status == null
        ? null
        : _DirectoryDetail(
            key: ValueKey(selected),
            path: selected,
            status: status,
            service: widget.service,
            kubernetes: widget.kubernetes,
            containerService: _effectiveContainerService,
            imageService: _effectiveImageService,
            layout: widget.layout,
            showBack: !_wide,
            onBack: _returnToSearch,
            onRefresh: _refresh,
            onPreview: () => _openPreview(path: selected),
            onPauseWorkspace: () => _openPreview(
              path: selected,
              mode: CleanupPreviewMode.workspace,
              powerAction: WorkspacePowerAction.pause,
            ),
            onUnregister: widget.onUnregisterDirectory == null || _unregistering
                ? null
                : () => _confirmUnregisterDirectory(selected),
            revision: _directories,
          );
    if (!_wide && detail != null) {
      return EscapeShortcut(onEscape: _returnToSearch, child: detail);
    }
    final list = _buildList(context, snapshot);
    if (!_wide) return list;
    final listWidth = widget.layout
        .listWidth(_layoutPage)
        .clamp(280.0, width - 320.0);
    return Row(
      children: [
        SizedBox(width: listWidth, child: list),
        PaneDivider(
          label: '调整管理目录列表宽度',
          onResize: (delta) =>
              widget.layout.setListWidth(_layoutPage, listWidth + delta),
        ),
        Expanded(child: detail ?? const Center(child: Text('选择管理目录以查看详情'))),
      ],
    );
  }

  Widget _buildList(
    BuildContext context,
    AsyncSnapshot<Map<String, String>> snapshot,
  ) {
    final paths = snapshot.data ?? const <String, String>{};
    final query = _search.text.trim().toLowerCase();
    final matches = paths.entries
        .where((entry) => entry.key.toLowerCase().contains(query))
        .toList();
    final issues = matches.where((entry) => entry.value != 'available');
    final parents = paths.keys.map((path) => File(path).parent.path).toSet();
    final registered = matches
        .where((entry) => entry.value == 'available')
        .toList();
    final hidden =
        paths.values.where((status) => status != 'available').length -
        issues.length;
    final saved = widget.layout.resourceDisclosure(_layoutPage);
    final expanded = query.isNotEmpty || !saved.contains(_registeredGroup);
    final loading = snapshot.connectionState != ConnectionState.done;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '管理目录',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新管理目录',
                    onPressed: _refresh,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              TextField(
                controller: _search,
                focusNode: _searchFocus,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  labelText: '搜索名称或父路径',
                  prefixIcon: const Icon(Icons.search),
                  isDense: true,
                  suffixIcon: _search.text.isEmpty
                      ? null
                      : Focus(
                          canRequestFocus: false,
                          descendantsAreFocusable: false,
                          child: IconButton(
                            tooltip: '清除搜索',
                            icon: const Icon(Icons.clear, size: 16),
                            onPressed: () {
                              setState(_search.clear);
                              _searchFocus.requestFocus();
                            },
                          ),
                        ),
                ),
                onChanged: (_) => setState(() {
                  if (_selectedPath != null &&
                      !_selectedPath!.toLowerCase().contains(
                        _search.text.trim().toLowerCase(),
                      )) {
                    _selectedPath = null;
                  }
                }),
                onSubmitted: (_) {
                  if (!loading && !snapshot.hasError && matches.length == 1) {
                    setState(() => _selectedPath = matches.single.key);
                  }
                },
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  FilledButton.icon(
                    key: const Key('register-directory-button'),
                    onPressed: _registering ? null : _registerDirectory,
                    icon: const Icon(
                      Icons.create_new_folder_outlined,
                      size: 16,
                    ),
                    label: const Text('登记管理目录'),
                  ),
                  TextButton(
                    onPressed: _openPreview,
                    child: const Text('目录清理预览…'),
                  ),
                  TextButton(
                    onPressed: () =>
                        showStartupInventory(context, widget.service),
                    child: const Text('启动盘点'),
                  ),
                  if (widget.legacyProjects != null)
                    TextButton(
                      onPressed: () => setState(() => _legacy = true),
                      child: const Text('按项目名称管理…'),
                    ),
                ],
              ),
            ],
          ),
        ),
        if (loading) const LinearProgressIndicator(),
        Expanded(
          child: snapshot.hasError
              ? _ReadFailure(
                  message: '读取管理目录失败',
                  error: snapshot.error!,
                  onRetry: _refresh,
                )
              : matches.isEmpty && hidden == 0
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          loading
                              ? '正在读取登记…'
                              : query.isEmpty
                              ? '尚无已登记的管理目录'
                              : '没有匹配的管理目录',
                        ),
                        if (!loading && query.isEmpty) ...[
                          const SizedBox(height: 8),
                          Text(
                            '登记目录不会自动认领未关联的历史资源。',
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(
                                  color: GcmColors.textSecondary(context),
                                ),
                            textAlign: TextAlign.center,
                          ),
                        ],
                      ],
                    ),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  children: [
                    if (hidden > 0)
                      TextButton(
                        onPressed: () => setState(() => _search.clear()),
                        child: Text('查看筛选范围外的 $hidden 项异常目录'),
                      ),
                    for (final entry in issues) _row(entry, parents),
                    if (registered.isNotEmpty)
                      ListTile(
                        leading: Icon(
                          expanded ? Icons.expand_more : Icons.chevron_right,
                        ),
                        title: Text('已登记 · ${registered.length}'),
                        dense: true,
                        onTap: query.isNotEmpty
                            ? null
                            : () {
                                if (!saved.add(_registeredGroup)) {
                                  saved.remove(_registeredGroup);
                                }
                                widget.layout.setResourceDisclosure(
                                  _layoutPage,
                                  saved,
                                );
                              },
                      ),
                    if (expanded)
                      for (final entry in registered) _row(entry, parents),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _row(MapEntry<String, String> entry, Set<String> parents) {
    final isSelected = entry.key == _selectedPath;
    final severity = directoryStatusSeverity(entry.value);
    return Tooltip(
      message: entry.key,
      child: DecoratedBox(
        decoration: isSelected
            ? BoxDecoration(
                border: Border(
                  left: BorderSide(
                    color: Theme.of(context).colorScheme.primary,
                    width: 3,
                  ),
                ),
              )
            : const BoxDecoration(),
        child: ListTile(
          key: ValueKey(entry.key),
          dense: true,
          selected: isSelected,
          selectedTileColor: GcmColors.selectedRowSurface(context),
          leading: Icon(
            entry.value == 'available'
                ? Icons.folder_outlined
                : Icons.warning_amber,
            color: entry.value == 'available'
                ? GcmColors.textSecondary(context)
                : GcmColors.stateColorOf(context, severity),
          ),
          title: Text(
            _directoryName(entry.key),
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                compactPathDisplay(File(entry.key).parent.path, peers: parents),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: monoTextStyle(context),
              ),
              if (entry.value != 'available')
                Text(
                  directoryStatusLabel(entry.value),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: GcmColors.stateColorOf(context, severity),
                  ),
                ),
            ],
          ),
          onTap: () => setState(() => _selectedPath = entry.key),
        ),
      ),
    );
  }
}

String _directoryName(String path) {
  final trimmed = path.replaceAll(RegExp(r'/+$'), '');
  if (trimmed.isEmpty) return '/';
  return trimmed.split('/').last;
}

enum _DirectorySection {
  overview('概览'),
  resources('资源'),
  dependencies('依赖'),
  buildAndImages('构建/镜像'),
  reclamation('回收'),
  history('记录');

  const _DirectorySection(this.label);
  final String label;
}

class _OverviewSummary {
  const _OverviewSummary({
    this.containerCount,
    this.runningContainerCount,
    this.namespaceCount,
    this.policy,
    this.policyError,
    this.recentRecords = const [],
  });

  final int? containerCount;
  final int? runningContainerCount;
  final int? namespaceCount;
  final DirectoryCleanupPolicy? policy;
  final String? policyError;
  final List<Map<String, Object?>> recentRecords;
}

class _DirectoryDetail extends StatefulWidget {
  const _DirectoryDetail({
    super.key,
    required this.path,
    required this.status,
    required this.service,
    required this.layout,
    required this.showBack,
    required this.onBack,
    required this.onPreview,
    required this.onPauseWorkspace,
    required this.onRefresh,
    required this.revision,
    required this.kubernetes,
    this.containerService,
    this.imageService,
    this.onUnregister,
  });

  final String path, status;
  final KubernetesService? kubernetes;
  final ContainerService? containerService;
  final ImageService? imageService;
  final ProjectService service;
  final DesktopLayout layout;
  final bool showBack;
  final VoidCallback onBack, onPreview, onPauseWorkspace, onRefresh;
  final VoidCallback? onUnregister;
  final Future<Map<String, String>> revision;

  @override
  State<_DirectoryDetail> createState() => _DirectoryDetailState();
}

class _DirectoryDetailState extends State<_DirectoryDetail> {
  _DirectorySection _section = _DirectorySection.overview;
  Future<WidgetBuilder>? _content;
  Future<_OverviewSummary>? _overview;
  bool _hasProjectConfig = false;
  bool _hasDockerfile = false;
  int _overviewGeneration = 0;
  final Set<String> _busyContainers = {};

  bool get _available => widget.status == 'available';

  List<_DirectorySection> get _visibleSections => [
    _DirectorySection.overview,
    if (_available) _DirectorySection.resources,
    _DirectorySection.dependencies,
    if (_available && (_hasProjectConfig || _hasDockerfile))
      _DirectorySection.buildAndImages,
    _DirectorySection.reclamation,
    _DirectorySection.history,
  ];

  @override
  void initState() {
    super.initState();
    _reloadOverview();
    unawaited(_inspectCapabilities());
  }

  @override
  void didUpdateWidget(covariant _DirectoryDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision ||
        oldWidget.status != widget.status ||
        oldWidget.path != widget.path) {
      if (!_visibleSections.contains(_section)) {
        _section = _DirectorySection.overview;
      }
      _content = _loadSection(_section);
      _reloadOverview();
      unawaited(_inspectCapabilities());
    }
  }

  void _reloadOverview() {
    final generation = ++_overviewGeneration;
    _overview = _fetchOverview(widget.path, generation);
  }

  Future<void> _inspectCapabilities() async {
    final path = widget.path;
    if (!_available) {
      if (mounted && (_hasProjectConfig || _hasDockerfile)) {
        setState(() {
          _hasProjectConfig = false;
          _hasDockerfile = false;
          if (!_visibleSections.contains(_section)) {
            _section = _DirectorySection.overview;
            _content = null;
          }
        });
      }
      return;
    }
    var hasConfig = false;
    var hasDockerfile = false;
    try {
      hasConfig = await File('$path/ghostcontainer.toml').exists();
      hasDockerfile = await File('$path/Dockerfile').exists();
    } on FileSystemException {
      // 文件不可读时保守隐藏构建标签。
    }
    if (!mounted || widget.path != path) return;
    if (hasConfig != _hasProjectConfig || hasDockerfile != _hasDockerfile) {
      setState(() {
        _hasProjectConfig = hasConfig;
        _hasDockerfile = hasDockerfile;
        if (!_visibleSections.contains(_section)) {
          _section = _DirectorySection.overview;
          _content = null;
        }
      });
    }
  }

  Future<_OverviewSummary> _fetchOverview(String path, int generation) async {
    int? containerCount;
    int? runningCount;
    int? namespaceCount;
    DirectoryCleanupPolicy? policy;
    String? policyError;
    var recent = const <Map<String, Object?>>[];

    if (_available) {
      try {
        final inventory = await widget.service.readManagedDirectoryResources(
          path,
        );
        containerCount = inventory.containerIds.length;
        runningCount = inventory.containers
            .where((c) => c.state == ContainerState.running)
            .length;
        namespaceCount = inventory.namespaces.values.fold<int>(
          0,
          (sum, items) => sum + items.length,
        );
      } on Object {
        // 概览计数失败不阻塞其余区块。
      }
      try {
        policy = await widget.service.readDirectoryCleanupPolicy(path);
      } on Object catch (error) {
        policyError = error is GcmException ? error.message : '$error';
      }
    }
    try {
      final records = await widget.service.retainedCleanupRecords(path);
      final imageRecords = await widget.service.imageHistoryRecords(path);
      recent = mergeReclamationRecords(records, imageRecords).take(3).toList();
    } on Object {
      // 忽略最近记录读取失败。
    }
    if (generation != _overviewGeneration) return const _OverviewSummary();
    return _OverviewSummary(
      containerCount: containerCount,
      runningContainerCount: runningCount,
      namespaceCount: namespaceCount,
      policy: policy,
      policyError: policyError,
      recentRecords: recent,
    );
  }

  void _switchSection(_DirectorySection section) => setState(() {
    _section = section;
    _content = _loadSection(section);
  });

  Future<void> _openPolicyDialog() async {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => DirectoryCleanupPolicyDialog(
        path: widget.path,
        service: widget.service,
        onChanged: () {
          if (mounted) setState(_reloadOverview);
        },
      ),
    );
  }

  Future<void> _openInFinder() async {
    if (!Platform.isMacOS || !widget.path.startsWith('/')) return;
    try {
      final result = await Process.run('open', [
        '--',
        widget.path,
      ], runInShell: false);
      if (result.exitCode != 0 && mounted) {
        final detail = '${result.stderr}'.trim();
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(
                '无法在访达中打开：'
                '${detail.isEmpty ? '退出码 ${result.exitCode}' : detail}',
              ),
            ),
          );
      }
    } on Object catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('无法在访达中打开：$error')));
      }
    }
  }

  Future<void> _promptInitProject() async {
    final defaultPrefix = _directoryName(widget.path)
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_-]'), '-');
    final chosen = await showDialog<String>(
      context: context,
      builder: (_) => _InitProjectPrefixDialog(
        initialPrefix: defaultPrefix.isEmpty ? 'project' : defaultPrefix,
      ),
    );
    if (!mounted || chosen == null) return;
    try {
      final result = await widget.service.initProject(
        path: widget.path,
        prefix: chosen.isEmpty ? null : chosen,
      );
      if (!mounted) return;
      setState(() {
        _hasProjectConfig = true;
        _section = _DirectorySection.buildAndImages;
        _content = null;
      });
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('已初始化 ghostcontainer.toml（${result.prefix}）')),
        );
    } on Object catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('初始化项目失败：$error')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final severity = directoryStatusSeverity(widget.status);
    final sections = _visibleSections;
    return Focus(
      autofocus: widget.showBack,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (widget.showBack)
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed: widget.onBack,
                            icon: const Icon(Icons.chevron_left),
                            label: const Text('返回列表'),
                          ),
                        ),
                      )
                    else
                      const Spacer(),
                    IconButton(
                      tooltip: '刷新目录详情',
                      onPressed: () {
                        widget.onRefresh();
                        setState(_reloadOverview);
                        unawaited(_inspectCapabilities());
                      },
                      icon: const Icon(Icons.refresh),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 10,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      _directoryName(widget.path),
                      style: theme.textTheme.titleLarge,
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        StateDot(
                          state: severity,
                          size: 8,
                          label: directoryStatusLabel(widget.status),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          directoryStatusLabel(widget.status),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: GcmColors.stateColorOf(context, severity),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Tooltip(
                  message: widget.path,
                  child: CopyValue(value: widget.path),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    if (_available) ...[
                      OutlinedButton.icon(
                        onPressed: _openPolicyDialog,
                        icon: const Icon(Icons.tune, size: 15),
                        label: const Text('配置策略…'),
                      ),
                      OutlinedButton.icon(
                        onPressed: widget.onPauseWorkspace,
                        icon: const Icon(Icons.pause_circle_outline, size: 15),
                        label: const Text('暂停工作区…'),
                      ),
                      if (Platform.isMacOS)
                        OutlinedButton.icon(
                          onPressed: _openInFinder,
                          icon: const Icon(Icons.folder_open, size: 15),
                          label: const Text('在访达中打开'),
                        ),
                    ],
                    Tooltip(
                      message: widget.onUnregister == null
                          ? '当前后端尚未接入目录注销接口（移除登记不会删除磁盘或 Docker 对象）'
                          : '仅移除本地登记记录，不会删除磁盘文件或 Docker/Kubernetes 对象',
                      child: OutlinedButton.icon(
                        key: const Key('unregister-directory-button'),
                        style: widget.onUnregister == null
                            ? null
                            : OutlinedButton.styleFrom(
                                foregroundColor: GcmColors.destructive(context),
                              ),
                        onPressed: widget.onUnregister,
                        icon: const Icon(Icons.link_off, size: 15),
                        label: const Text('移除登记'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final section in sections)
                      ChoiceChip(
                        visualDensity: VisualDensity.compact,
                        label: Text(section.label),
                        selected: _section == section,
                        onSelected: (selected) {
                          if (selected) _switchSection(section);
                        },
                      ),
                  ],
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(child: _buildSection()),
        ],
      ),
    );
  }

  Widget _buildSection() {
    if (_section == _DirectorySection.reclamation) {
      return CleanupPreviewPanel(
        key: ValueKey('cleanup:${widget.path}'),
        service: widget.service,
        kubernetes: widget.kubernetes,
        initialDirectory: widget.path,
        lockDirectory: true,
        autoLoad: true,
        showCrossDirectoryBatch: false,
        showPolicyButton: false,
        showRecordsButton: false,
        onChanged: () {
          widget.onRefresh();
          if (mounted) setState(_reloadOverview);
        },
      );
    }
    if (_section == _DirectorySection.buildAndImages) {
      return DirectoryBuildImagesTab(
        key: ValueKey('build:${widget.path}'),
        path: widget.path,
        service: widget.service,
        imageService: widget.imageService,
        hasProjectConfig: _hasProjectConfig,
        hasDockerfile: _hasDockerfile,
        onProjectInitialized: () {
          if (mounted) {
            setState(() => _hasProjectConfig = true);
            _reloadOverview();
          }
        },
        onChanged: () {
          if (mounted) setState(_reloadOverview);
        },
      );
    }

    Widget scroll(Widget child) => ListView(
      key: ValueKey(_section),
      padding: const EdgeInsets.all(16),
      children: [child],
    );

    if (_content case final content?) {
      return FutureBuilder<WidgetBuilder>(
        future: content,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return _ReadFailure(
              message: '读取目录${_section.label}失败',
              error: snapshot.error!,
              onRetry: () => _switchSection(_section),
            );
          }
          return scroll(snapshot.requireData(context));
        },
      );
    }

    return scroll(_buildOverview(context));
  }

  Widget _buildOverview(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = GcmColors.textSecondary(context);
    return FutureBuilder<_OverviewSummary>(
      future: _overview,
      builder: (context, snapshot) {
        final summary = snapshot.data;
        final pending = snapshot.connectionState != ConnectionState.done;
        final policy = summary?.policy;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SectionCard(
              title: '登记状态',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(directoryStatusLabel(widget.status)),
                  if (!_available) ...[
                    const SizedBox(height: 6),
                    Text(
                      '当前目录不可用或身份未核实，请在「回收」标签查看原登记的保护原因，或在「记录」标签查看历史回执。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: secondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (_available) ...[
              const SizedBox(height: 12),
              SectionCard(
                title: '资源统计',
                actions: [
                  TextButton(
                    onPressed: () =>
                        _switchSection(_DirectorySection.resources),
                    child: const Text('查看资源'),
                  ),
                ],
                child: Wrap(
                  spacing: 20,
                  runSpacing: 8,
                  children: [
                    Text(
                      'Docker 登记容器：${summary?.containerCount == null ? (pending ? '读取中…' : '—') : '${summary!.containerCount}（运行中 ${summary.runningContainerCount ?? 0}）'}',
                    ),
                    Text(
                      'Kubernetes 命名空间：${summary?.namespaceCount == null ? (pending ? '读取中…' : '—') : '${summary!.namespaceCount}'}',
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              SectionCard(
                title: '清理策略摘要',
                actions: [
                  TextButton(
                    onPressed: _openPolicyDialog,
                    child: const Text('编辑策略…'),
                  ),
                ],
                child: policy != null
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'A 级自动回收：${policy.imageHistoryEnabled
                                ? '已启用'
                                : !policy.imageHistoryGlobalEnabled
                                ? '全局已关闭（仅预览）'
                                : '未启用'}',
                          ),
                          const SizedBox(height: 4),
                          Text(switch (policy) {
                            DirectoryCleanupPolicy(longTermRetention: true) =>
                              '工作区保护：已长期保留（释放前须先解除）',
                            DirectoryCleanupPolicy(
                              workspaceReleasePreauthorized: true,
                            ) =>
                              '工作区保护：允许按 B 级预授权检查释放',
                            _ => '工作区保护：需要逐次确认',
                          }),
                          if (policy case DirectoryCleanupPolicy(
                            workspacePreauthorization: null,
                            inheritedFrom: final String parent,
                          ))
                            Text(
                              '继承自 $parent',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: secondary,
                              ),
                            ),
                        ],
                      )
                    : Text(
                        pending
                            ? '读取中…'
                            : '无法读取策略：${summary?.policyError ?? '未知错误'}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: pending ? secondary : theme.colorScheme.error,
                        ),
                      ),
              ),
              const SizedBox(height: 12),
              SectionCard(
                title: '项目构建与镜像',
                actions: [
                  if (_hasProjectConfig)
                    TextButton(
                      onPressed: () =>
                          _switchSection(_DirectorySection.buildAndImages),
                      child: const Text('打开构建/镜像'),
                    )
                  else
                    OutlinedButton(
                      key: const Key('overview-init-project-button'),
                      onPressed: _promptInitProject,
                      child: const Text('初始化项目配置…'),
                    ),
                ],
                child: Text(
                  _hasProjectConfig
                      ? '已检测到 ghostcontainer.toml，可在「构建/镜像」标签构建、推送及查看失败日志。'
                      : _hasDockerfile
                      ? '已检测到 Dockerfile，初始化 ghostcontainer.toml 后即可构建与推送镜像。'
                      : '尚未初始化 ghostcontainer.toml；初始化后可按目录构建、推送镜像并查看失败日志。',
                  style: theme.textTheme.bodySmall?.copyWith(color: secondary),
                ),
              ),
            ],
            const SizedBox(height: 12),
            SectionCard(
              title: '最近回收活动',
              actions: [
                TextButton(
                  onPressed: () => _switchSection(_DirectorySection.history),
                  child: const Text('查看全部记录'),
                ),
              ],
              child: pending && summary == null
                  ? Text(
                      '读取中…',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: secondary,
                      ),
                    )
                  : (summary?.recentRecords.isEmpty ?? true)
                  ? Text(
                      '暂无回收记录',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: secondary,
                      ),
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final row in summary!.recentRecords)
                          ReclamationReceiptTile(row: row),
                      ],
                    ),
            ),
          ],
        );
      },
    );
  }

  Future<WidgetBuilder>? _loadSection(_DirectorySection section) =>
      switch (section) {
        _DirectorySection.resources when _available => _loadResources(
          widget.path,
        ),
        _DirectorySection.dependencies => _loadDependencies(widget.path),
        _DirectorySection.history => _loadHistory(widget.path),
        _ => null,
      };

  Future<void> _toggleContainer(ContainerSnapshotInfo container) async {
    final containers = widget.containerService;
    if (containers == null ||
        container.kubernetesManaged ||
        _busyContainers.contains(container.id)) {
      return;
    }
    final running = container.state == ContainerState.running;
    final confirmed = await showContainerConfirmation(
      context,
      title: running ? '停止容器' : '启动容器',
      message: running
          ? '将先优雅停止「${container.id}」，5 秒后仍未退出会由 runtime 发送 SIGKILL。'
          : '确定启动容器「${container.id}」吗？',
      confirmText: running ? '停止' : '启动',
      destructive: running,
    );
    if (!mounted || !confirmed || _busyContainers.contains(container.id)) {
      return;
    }
    setState(() => _busyContainers.add(container.id));
    try {
      if (running) {
        await containers
            .stop(container.id, dockerId: container.dockerId)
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
      } else {
        await containers.start(container.id, dockerId: container.dockerId);
      }
      if (mounted) {
        _switchSection(_DirectorySection.resources);
        setState(_reloadOverview);
      }
    } on Object catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('容器操作失败：$error')));
      }
    } finally {
      if (mounted) setState(() => _busyContainers.remove(container.id));
    }
  }

  Future<void> _deleteContainer(ContainerSnapshotInfo container) async {
    final containers = widget.containerService;
    if (containers == null ||
        container.kubernetesManaged ||
        _busyContainers.contains(container.id)) {
      return;
    }
    final running = container.state == ContainerState.running;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除容器'),
        content: Text(
          running
              ? '容器 ${container.id} 正在运行，删除将强制停止。确认删除？'
              : '确认删除容器 ${container.id}？',
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: GcmColors.destructive(context),
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (!mounted ||
        confirmed != true ||
        _busyContainers.contains(container.id)) {
      return;
    }
    setState(() => _busyContainers.add(container.id));
    try {
      await containers.delete(
        container.id,
        force: running,
        dockerId: container.dockerId,
      );
      if (mounted) {
        _switchSection(_DirectorySection.resources);
        setState(_reloadOverview);
      }
    } on Object catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('删除容器失败：$error')));
      }
    } finally {
      if (mounted) setState(() => _busyContainers.remove(container.id));
    }
  }

  void _showContainerLogs(ContainerSnapshotInfo container) {
    final containers = widget.containerService;
    if (containers == null) return;
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => Dialog(
          child: SizedBox(
            width: 640,
            height: 480,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '容器日志 ${container.id}',
                          style: Theme.of(context).textTheme.titleSmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: ContainerLogTab(
                    service: containers,
                    containerId: container.id,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<WidgetBuilder> _loadResources(String path) async {
    final inventory = await widget.service.readManagedDirectoryResources(path);
    final observed = {
      for (final container in inventory.containers)
        container.dockerId: container,
    };
    return (context) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _resourceGroup('containers', 'Docker 登记容器', [
          if (inventory.containerIds.isEmpty)
            const Padding(padding: EdgeInsets.all(12), child: Text('没有登记容器')),
          for (final id in inventory.containerIds)
            Builder(
              builder: (context) {
                final container = observed[id];
                final running = container?.state == ContainerState.running;
                final busy =
                    container != null && _busyContainers.contains(container.id);
                return ListTile(
                  dense: true,
                  leading: StateDot(
                    state: container == null
                        ? 'stopped'
                        : container.failure != null
                        ? 'failed'
                        : container.state.wireName,
                    size: 8,
                    label: container == null
                        ? '未观察到'
                        : _containerStateLabel(container.state.wireName),
                  ),
                  title: Text(container?.id ?? '当前端点未观察到此容器'),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      CopyValue(value: id),
                      if (container != null)
                        Text(
                          container.failure ??
                              _containerStateLabel(container.state.wireName),
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(
                                color: container.failure != null
                                    ? Theme.of(context).colorScheme.error
                                    : GcmColors.textSecondary(context),
                              ),
                        ),
                    ],
                  ),
                  trailing: container == null || widget.containerService == null
                      ? null
                      : Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (!container.kubernetesManaged)
                              IconButton(
                                tooltip: running ? '停止' : '启动',
                                icon: Icon(
                                  running ? Icons.stop : Icons.play_arrow,
                                  size: 16,
                                ),
                                onPressed: busy
                                    ? null
                                    : () => _toggleContainer(container),
                              ),
                            IconButton(
                              tooltip: '日志',
                              icon: const Icon(
                                Icons.article_outlined,
                                size: 16,
                              ),
                              onPressed: () => _showContainerLogs(container),
                            ),
                            if (!container.kubernetesManaged)
                              IconButton(
                                tooltip: '删除',
                                color: GcmColors.destructive(context),
                                icon: const Icon(
                                  Icons.delete_outline,
                                  size: 16,
                                ),
                                onPressed: busy
                                    ? null
                                    : () => _deleteContainer(container),
                              ),
                          ],
                        ),
                );
              },
            ),
        ]),
        _resourceGroup('namespaces', 'Kubernetes 命名空间登记', [
          if (inventory.namespaces.values.every((entries) => entries.isEmpty))
            const Padding(padding: EdgeInsets.all(12), child: Text('没有命名空间登记')),
          for (final target in inventory.namespaces.entries)
            for (final namespace in target.value)
              ListTile(
                dense: true,
                title: Text(namespace),
                subtitle: CopyValue(value: target.key),
              ),
        ]),
      ],
    );
  }

  Future<WidgetBuilder> _loadDependencies(String path) async {
    final report = await widget.service.previewDirectoryCleanup(
      path: path,
      mode: CleanupPreviewMode.history,
      kubernetes: widget.kubernetes,
    );
    return (_) => SectionCard(
      title: '引用与保护',
      actions: [
        OutlinedButton(
          onPressed: widget.onPreview,
          child: const Text('查看完整回收预览…'),
        ),
      ],
      child: CleanupPreviewResults(
        report: {
          for (final name in [
            'retained',
            'confirmationRequired',
            'unavailable',
          ])
            name: report[name],
        },
      ),
    );
  }

  Future<WidgetBuilder> _loadHistory(String path) async {
    final records = await widget.service.retainedCleanupRecords(path);
    final imageRecords = await widget.service.imageHistoryRecords(path);
    final merged = mergeReclamationRecords(records, imageRecords);
    return (_) => SectionCard(
      title: '回收记录',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (merged.isEmpty) const Text('没有已记录的回收结果'),
          for (final row in merged) ReclamationReceiptTile(row: row),
        ],
      ),
    );
  }

  Widget _resourceGroup(String key, String title, List<Widget> rows) =>
      ExpansionTile(
        key: ValueKey('${widget.path}:$key'),
        title: Text(title),
        initiallyExpanded: !widget.layout
            .resourceDisclosure('management-directory.resources')
            .contains(key),
        onExpansionChanged: (expanded) {
          final collapsed = widget.layout.resourceDisclosure(
            'management-directory.resources',
          );
          if (expanded) {
            collapsed.remove(key);
          } else {
            collapsed.add(key);
          }
          widget.layout.setResourceDisclosure(
            'management-directory.resources',
            collapsed,
          );
        },
        children: rows,
      );
}

class _InitProjectPrefixDialog extends StatefulWidget {
  const _InitProjectPrefixDialog({required this.initialPrefix});

  final String initialPrefix;

  @override
  State<_InitProjectPrefixDialog> createState() =>
      _InitProjectPrefixDialogState();
}

class _InitProjectPrefixDialogState extends State<_InitProjectPrefixDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialPrefix,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('初始化项目配置'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('将在当前目录创建 ghostcontainer.toml，启用构建、推送与失败日志查看。'),
            const SizedBox(height: 10),
            TextField(
              controller: _controller,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '项目前缀（prefix）',
                hintText: '例如 myapp',
              ),
              onSubmitted: (value) => Navigator.of(context).pop(value.trim()),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: const Text('初始化'),
        ),
      ],
    );
  }
}

String _containerStateLabel(String wireName) => switch (wireName) {
  'running' || 'started' => '运行中',
  'stopped' || 'exited' => '已停止',
  'created' => '已创建',
  'paused' => '已暂停',
  'starting' => '启动中',
  'stopping' => '停止中',
  'restarting' => '重启中',
  'deleting' => '删除中',
  'failed' || 'error' || 'dead' => '异常',
  _ => wireName,
};

class _ReadFailure extends StatelessWidget {
  const _ReadFailure({
    required this.message,
    required this.error,
    required this.onRetry,
  });
  final String message;
  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          Text(message),
          SelectableText(
            '$error',
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
          OutlinedButton(onPressed: onRetry, child: const Text('重试')),
        ],
      ),
    ),
  );
}

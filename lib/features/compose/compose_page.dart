/// Compose 页（ui-ia.md D6）：插件检测（缺失→引导）、label 聚合的项目列表、
/// 多标签详情（概览/服务/日志/配置/事件/任务）以及 up/down/stop/exec/校验/事件/任务操作。
library;

// Controller constructors assign private fields from named parameters.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/placeholders.dart';
import '../../app/refresh_scope.dart';
import '../../app/section_widgets.dart';
import '../../services/compose_project_input.dart';
import '../../services/compose_service.dart';
import '../../services/errors.dart';
import '../../services/project_cleanup.dart';
import '../../services/resource_events.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/desktop_layout.dart';
import '../../ui/text.dart' hide formatBytes;
import '../keyboard_shortcuts.dart';
import '../projects/directory_cleanup_preview_dialog.dart';
import '../resource_browser.dart';
import '../system/readiness_controller.dart';
import 'compose_detail_tabs.dart';
import 'compose_dialogs.dart';

/// Compose 页数据状态（页面级 ChangeNotifier）。
class ComposeController extends ChangeNotifier {
  ComposeController({required ComposeService service}) : _service = service;

  final ComposeService _service;

  ComposePluginStatus? plugin;
  List<ComposeBrowseProject> projects = const [];
  ComposeRunResult? lastRun;
  bool loading = false;
  bool running = false;
  GcmException? lastError;
  final List<ComposeTaskRecord> _tasks = [];
  bool _disposed = false;
  int _inventoryRequest = 0;

  List<ComposeTaskRecord> get tasks => List.unmodifiable(_tasks);

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void clearLastRun() {
    if (lastRun == null) return;
    lastRun = null;
    notifyListeners();
  }

  /// 每次进入/重试都重新探测（绝不缓存旧插件状态）。
  Future<void> refresh() async {
    if (loading) return;
    final request = ++_inventoryRequest;
    loading = true;
    lastError = null;
    notifyListeners();
    try {
      final detected = await _service.detect();
      final found = await _service.listBrowseProjects();
      if (_disposed || request != _inventoryRequest) return;
      plugin = detected;
      projects = found;
      _mergeListedTasks(includeCompleted: true);
    } on GcmException catch (error) {
      lastError = error;
    } catch (error) {
      lastError = GcmException(GcmErrorCode.internal, '未预期的错误', cause: error);
    } finally {
      if (!_disposed) {
        loading = false;
        notifyListeners();
      }
    }
  }

  Future<GcmException?> up({
    required String file,
    String? projectName,
    bool dryRun = false,
    String? path,
    String? protectedService,
  }) => _run(() {
    if (path == null) {
      return _service.up(file: file, projectName: projectName, dryRun: dryRun);
    }
    return _service.upProject(
      ComposeProjectInput(files: [file], projectName: projectName),
      path: path,
      services: protectedService == null ? const [] : [protectedService],
      protectRollout: protectedService != null,
      dryRun: dryRun,
    );
  });

  Future<GcmException?> upProject(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const [],
    bool noDeps = false,
    bool wait = false,
    bool build = false,
    bool noBuild = false,
    bool dryRun = false,
    bool forceRecreate = false,
    String? pull,
    bool protectRollout = false,
  }) => _run(
    () => _service.upProject(
      input,
      path: path,
      services: services,
      noDeps: noDeps,
      wait: wait,
      build: build,
      noBuild: noBuild,
      dryRun: dryRun,
      forceRecreate: forceRecreate,
      pull: pull,
      protectRollout: protectRollout,
    ),
  );

  Future<GcmException?> down({
    String? file,
    String? projectName,
    bool removeOrphans = false,
  }) => _run(
    () => _service.down(
      file: file,
      projectName: projectName,
      removeOrphans: removeOrphans,
    ),
  );

  Future<GcmException?> downProject(
    ComposeProjectInput input, {
    String? path,
    bool removeOrphans = false,
    bool removeVolumes = false,
  }) => _run(
    () => _service.downProject(
      input,
      path: path,
      removeOrphans: removeOrphans,
      removeVolumes: removeVolumes,
    ),
  );

  Future<GcmException?> buildServices(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const [],
    bool noCache = false,
    bool pull = false,
  }) => _run(
    () => _service.buildServices(
      input,
      path: path,
      services: services,
      noCache: noCache,
      pull: pull,
    ),
  );

  Future<GcmException?> pullServices(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const [],
    bool ignorePullFailures = false,
    String? policy,
  }) => _run(
    () => _service.pullServices(
      input,
      path: path,
      services: services,
      ignorePullFailures: ignorePullFailures,
      policy: policy,
    ),
  );

  Future<GcmException?> restartServices(
    ComposeProjectInput input, {
    String? path,
    List<String> services = const [],
  }) => _run(
    () => _service.restartServices(input, path: path, services: services),
  );

  void syncTasks({String? project, bool includeCompleted = true}) {
    _mergeListedTasks(project: project, includeCompleted: includeCompleted);
    if (!_disposed) notifyListeners();
  }

  void _mergeListedTasks({String? project, bool includeCompleted = true}) {
    final existingById = {for (final task in _tasks) task.taskId: task};
    final listed = _service.listTasks(
      project: project,
      includeCompleted: includeCompleted,
    );
    final merged = <ComposeTaskRecord>[];
    final seen = <String>{};
    for (final payload in listed) {
      final taskId = (payload['taskId'] ?? '').toString();
      if (taskId.isEmpty || !seen.add(taskId)) continue;
      final prev = existingById[taskId];
      final next = ComposeTaskRecord.fromPayload(
        payload,
        projectIdentity: prev?.projectIdentity,
        projectName: prev?.projectName ?? payload['project'] as String?,
        serviceName: prev?.serviceName ?? payload['service'] as String?,
      );
      merged.add(
        prev == null
            ? next
            : ComposeTaskRecord(
                taskId: next.taskId,
                state: next.state,
                projectIdentity: next.projectIdentity,
                projectName: next.projectName,
                serviceName: next.serviceName,
                containerId: next.containerId ?? prev.containerId,
                createdAt: next.createdAt ?? prev.createdAt,
                exitCode: next.exitCode ?? prev.exitCode,
                stdout: next.stdout ?? prev.stdout,
                stderr: next.stderr ?? prev.stderr,
                resourceWarning: next.resourceWarning ?? prev.resourceWarning,
                stopStatus: next.stopStatus ?? prev.stopStatus,
                error: next.error ?? prev.error,
              ),
      );
    }
    for (final prev in _tasks) {
      if (seen.contains(prev.taskId)) continue;
      merged.add(prev);
    }
    _tasks
      ..clear()
      ..addAll(merged);
  }

  Future<GcmException?> stopService(
    ComposeProjectInput input, {
    required String path,
    required String service,
  }) => _run(() => _service.stopService(input, path: path, service: service));

  Future<String?> submitTask(
    ComposeBrowseProject project,
    ComposeTaskSubmission submission,
  ) async {
    final source = project.source;
    final directory = project.managedDirectory;
    if (source == null || directory == null) {
      return '当前项目缺少可核实的目录和配置来源，无法提交任务。';
    }
    try {
      final payload = _service.submitTask(
        source,
        path: directory,
        service: submission.service,
        command: submission.command,
        entrypoint: submission.entrypoint,
        noDeps: submission.noDeps,
        rm: submission.rm,
      );
      _upsertTask(
        ComposeTaskRecord.fromPayload(
          payload,
          projectIdentity: project.identity,
          projectName: project.name,
          serviceName: submission.service,
        ),
      );
      return null;
    } catch (error) {
      return composeErrorText(error);
    }
  }

  Future<String?> refreshTask(String taskId, {String? projectIdentity}) async {
    try {
      final payload = await _service.taskStatus(taskId);
      if (_disposed) return null;
      final existing = _tasks.where((t) => t.taskId == taskId).firstOrNull;
      _upsertTask(
        ComposeTaskRecord.fromPayload(
          payload,
          projectIdentity: existing?.projectIdentity ?? projectIdentity,
          projectName: existing?.projectName,
          serviceName: existing?.serviceName,
        ),
      );
      return null;
    } catch (error) {
      return composeErrorText(error);
    }
  }

  Future<String?> cancelTask(String taskId) async {
    try {
      final payload = await _service.cancelTask(taskId);
      if (_disposed) return null;
      final existing = _tasks.where((t) => t.taskId == taskId).firstOrNull;
      _upsertTask(
        ComposeTaskRecord.fromPayload(
          payload,
          projectIdentity: existing?.projectIdentity,
          projectName: existing?.projectName,
          serviceName: existing?.serviceName,
        ),
      );
      return null;
    } catch (error) {
      return composeErrorText(error);
    }
  }

  void _upsertTask(ComposeTaskRecord record) {
    final index = _tasks.indexWhere((t) => t.taskId == record.taskId);
    if (index >= 0) {
      _tasks[index] = record;
    } else {
      _tasks.insert(0, record);
    }
    notifyListeners();
  }

  Future<GcmException?> _run(Future<ComposeRunResult> Function() action) async {
    if (running) return null;
    ++_inventoryRequest;
    running = true;
    lastError = null;
    lastRun = null;
    notifyListeners();
    try {
      final result = await action();
      if (_disposed) return null;
      lastRun = result;
      final request = ++_inventoryRequest;
      // up/down/stop 改变项目集合或状态，成功后刷新一次。
      final found = await _service.listBrowseProjects();
      if (_disposed || request != _inventoryRequest) return null;
      projects = found;
      return null;
    } on GcmException catch (error) {
      lastError = error;
      return error;
    } catch (error) {
      final wrapped = GcmException(
        GcmErrorCode.internal,
        '未预期的错误',
        cause: error,
      );
      lastError = wrapped;
      return wrapped;
    } finally {
      if (!_disposed) {
        running = false;
        notifyListeners();
      }
    }
  }
}

class ComposePage extends StatefulWidget {
  const ComposePage({
    super.key,
    required this.service,
    required this.controller,
    required this.onOpenRuntime,
    this.layout,
  });

  final ComposeService service;
  final ReadinessController controller;
  final VoidCallback onOpenRuntime;
  final DesktopLayout? layout;

  @override
  State<ComposePage> createState() => _ComposePageState();
}

class _ComposePageState extends State<ComposePage>
    with AppRefreshSubscriber<ComposePage> {
  late final ComposeController _compose;
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  final _browserFocus = FocusNode();
  late final DesktopLayout _layout = widget.layout ?? DesktopLayout();
  String? _selectedProject;
  int _detailTab = 0;
  String? _requestedLogService;
  bool _showList = false;
  bool _isNarrow = false;
  int _detailRequest = 0;
  bool _ready = false;
  bool _includeCompletedTasks = true;

  @override
  Set<ResourceDomain> get refreshDomains => const {
    ResourceDomain.compose,
    ResourceDomain.containers,
  };

  @override
  void onAppRefresh(Set<ResourceDomain> domains) {
    if (!_ready || _compose.loading || _compose.running) return;
    setState(() => _detailRequest++);
    unawaited(_compose.refresh());
  }

  @override
  void initState() {
    super.initState();
    _compose = ComposeController(service: widget.service);
    widget.controller.addListener(_syncWithReadiness);
    _syncWithReadiness();
  }

  void _syncWithReadiness() {
    final ready = widget.controller.readiness?.ready ?? false;
    if (ready == _ready) return;
    _ready = ready;
    if (ready) {
      unawaited(_compose.refresh());
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncWithReadiness);
    _compose.dispose();
    _searchController.dispose();
    _searchFocus.dispose();
    _browserFocus.dispose();
    if (widget.layout == null) _layout.dispose();
    super.dispose();
  }

  bool _matchesProject(ComposeBrowseProject project, String query) =>
      '${project.name} ${project.managedDirectory ?? ""} '
              '${project.workingDirectory ?? ""} ${project.configFiles ?? ""}'
          .toLowerCase()
          .contains(query);

  Future<void> _openUpDialog({ComposeBrowseProject? project}) async {
    await showDialog<bool>(
      context: context,
      builder: (_) => ComposeUpOptionsDialog(
        service: widget.service,
        initialProject: project,
        onSubmit: (request) => _compose.upProject(
          request.input,
          path: request.path,
          services: request.services,
          noDeps: request.noDeps,
          wait: request.wait,
          build: request.build,
          noBuild: request.noBuild,
          dryRun: request.dryRun,
          forceRecreate: request.forceRecreate,
          pull: request.pull,
          protectRollout: request.protectRollout,
        ),
      ),
    );
  }

  Future<void> _quickStartProject(ComposeBrowseProject project) async {
    if (_compose.running) return;
    final source = project.source;
    final directory = project.managedDirectory;
    if (source == null || directory == null) {
      await _openUpDialog(project: project);
      return;
    }
    if (project.services.length > 1) {
      final confirmed = await showComposeActionConfirmDialog(
        context,
        title: '启动 ${project.name}',
        message:
            '确认启动 Compose 项目「${project.name}」的全部 ${project.services.length} 个服务？',
        confirmLabel: '确认启动',
      );
      if (!mounted || !confirmed) return;
    }
    await _compose.upProject(source, path: directory);
  }

  Future<void> _confirmDown(ComposeBrowseProject project) async {
    if (_compose.running) return;
    final choice = await showComposeDownConfirmDialog(
      context,
      project: project,
    );
    if (!mounted || choice == null) return;
    final source = project.source;
    if (source != null) {
      await _compose.downProject(
        source,
        path: project.managedDirectory,
        removeOrphans: choice.removeOrphans,
        removeVolumes: choice.removeVolumes,
      );
      return;
    }
    await _compose.down(
      projectName: project.name,
      removeOrphans: choice.removeOrphans,
    );
  }

  Future<void> _buildServices(
    ComposeBrowseProject project, {
    String? serviceName,
  }) async {
    final source = project.source;
    final directory = project.managedDirectory;
    if (source == null || directory == null || _compose.running) return;
    final choice = await showComposeBuildConfirmDialog(
      context,
      title: serviceName == null ? '构建 ${project.name}' : '构建服务 $serviceName',
      message: serviceName == null
          ? '确认构建 Compose 项目「${project.name}」的镜像？'
          : '确认构建项目「${project.name}」中的服务 $serviceName？',
    );
    if (!mounted || choice == null) return;
    await _compose.buildServices(
      source,
      path: directory,
      services: serviceName == null ? const [] : [serviceName],
      noCache: choice.noCache,
      pull: choice.pull,
    );
  }

  Future<void> _pullServices(
    ComposeBrowseProject project, {
    String? serviceName,
  }) async {
    final source = project.source;
    final directory = project.managedDirectory;
    if (source == null || directory == null || _compose.running) return;
    final choice = await showComposePullConfirmDialog(
      context,
      title: serviceName == null ? '拉取 ${project.name}' : '拉取服务 $serviceName',
      message: serviceName == null
          ? '确认拉取 Compose 项目「${project.name}」的服务镜像？'
          : '确认拉取项目「${project.name}」中服务 $serviceName 的镜像？',
    );
    if (!mounted || choice == null) return;
    await _compose.pullServices(
      source,
      path: directory,
      services: serviceName == null ? const [] : [serviceName],
      policy: choice.policy,
      ignorePullFailures: choice.ignorePullFailures,
    );
  }

  Future<void> _restartServices(
    ComposeBrowseProject project, {
    String? serviceName,
  }) async {
    final source = project.source;
    final directory = project.managedDirectory;
    if (source == null || directory == null || _compose.running) return;
    final confirmed = await showComposeActionConfirmDialog(
      context,
      title: serviceName == null ? '重启 ${project.name}' : '重启服务 $serviceName',
      message: serviceName == null
          ? '确认重启 Compose 项目「${project.name}」的全部 ${project.services.length} 个服务？'
          : '确认重启项目「${project.name}」中的服务 $serviceName？',
      confirmLabel: '确认重启',
    );
    if (!mounted || !confirmed) return;
    await _compose.restartServices(
      source,
      path: directory,
      services: serviceName == null ? const [] : [serviceName],
    );
  }

  Future<void> _startService(
    ComposeBrowseProject project,
    String serviceName,
  ) async {
    final source = project.source;
    final directory = project.managedDirectory;
    if (source == null || directory == null || _compose.running) return;
    await _compose.upProject(source, path: directory, services: [serviceName]);
  }

  Future<void> _stopService(
    ComposeBrowseProject project,
    String serviceName,
  ) async {
    final source = project.source;
    final directory = project.managedDirectory;
    if (source == null || directory == null || _compose.running) return;
    final confirmed = await showComposeActionConfirmDialog(
      context,
      title: '停止服务 $serviceName',
      message: '确认停止项目「${project.name}」中的服务 $serviceName？',
      confirmLabel: '确认停止',
      destructive: true,
    );
    if (!mounted || !confirmed) return;
    await _compose.stopService(source, path: directory, service: serviceName);
  }

  Future<void> _openExecDialog(
    ComposeBrowseProject project,
    String serviceName,
  ) async {
    final source = project.source;
    final directory = project.managedDirectory;
    if (source == null || directory == null) return;
    await showDialog<void>(
      context: context,
      builder: (_) => ComposeExecDialog(
        service: widget.service,
        source: source,
        directory: directory,
        serviceName: serviceName,
      ),
    );
  }

  void _openServiceLogs(String serviceName) {
    setState(() {
      _requestedLogService = serviceName;
      _detailTab = 2;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!(widget.controller.readiness?.ready ?? false)) {
      return PlaceholderSectionPage(
        title: 'Compose 项目',
        controller: widget.controller,
        onOpenRuntime: widget.onOpenRuntime,
      );
    }
    return ListenableBuilder(
      listenable: _compose,
      builder: (context, _) {
        final plugin = _compose.plugin;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SectionHeader(
              title: 'Compose 项目',
              subtitle: '标准 Docker Compose · 项目按容器 label 聚合',
              loading: _compose.loading,
              onRefresh: () {
                setState(() => _detailRequest++);
                unawaited(_compose.refresh());
              },
            ),
            if (_compose.lastError case final error?)
              SectionErrorBanner(error: error, onRetry: _compose.refresh),
            if (plugin != null && !plugin.installed)
              _PluginMissingBanner(status: plugin, onRetry: _compose.refresh)
            else
              Expanded(child: _buildBrowser(context)),
          ],
        );
      },
    );
  }

  Widget _buildBrowser(BuildContext context) {
    final query = _searchController.text.trim().toLowerCase();
    final projects = _compose.projects
        .where((p) => _matchesProject(p, query))
        .toList();
    final selected = _compose.projects
        .where((p) => p.identity == _selectedProject)
        .firstOrNull;
    final lastRun = _compose.lastRun;

    final list = CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _searchController,
                  focusNode: _searchFocus,
                  decoration: InputDecoration(
                    labelText: '搜索 Compose 项目',
                    prefixIcon: const Icon(Icons.search, size: 18),
                    suffixIcon: query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '清空搜索',
                            icon: const Icon(Icons.close, size: 16),
                            onPressed: () {
                              _searchController.clear();
                              setState(() {});
                            },
                          ),
                  ),
                  onChanged: (value) => setState(() {
                    final trimmed = value.trim().toLowerCase();
                    if (_selectedProject != null &&
                        !_compose.projects.any(
                          (p) =>
                              p.identity == _selectedProject &&
                              _matchesProject(p, trimmed),
                        )) {
                      _selectedProject = null;
                      _detailRequest++;
                    }
                  }),
                  onSubmitted: (_) {
                    if (projects.length == 1) _selectProject(projects.single);
                  },
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    FilledButton.icon(
                      onPressed: _compose.running ? null : _openUpDialog,
                      icon: const Icon(Icons.play_arrow_outlined, size: 18),
                      label: const Text('启动 Compose'),
                    ),
                  ],
                ),
                if (lastRun != null) ...[
                  const SizedBox(height: 12),
                  _OutputCard(result: lastRun, onClose: _compose.clearLastRun),
                ],
              ],
            ),
          ),
        ),
        if (_compose.loading && _compose.projects.isEmpty)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(child: CircularProgressIndicator()),
          )
        else if (projects.isEmpty)
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            sliver: SliverToBoxAdapter(
              child: Text(
                query.isNotEmpty && _compose.projects.isNotEmpty
                    ? '没有匹配的 Compose 项目'
                    : '当前没有 Compose 项目（由 com.docker.compose.project label 聚合）',
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            sliver: SliverList.builder(
              itemCount: projects.length,
              itemBuilder: (context, index) {
                final project = projects[index];
                final isSelected = project.identity == _selectedProject;
                return Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: InkWell(
                    key: ValueKey(project.identity),
                    onTap: () => _selectProject(project),
                    child: DecoratedBox(
                      decoration: isSelected
                          ? BoxDecoration(
                              color: GcmColors.selectedRowSurface(context),
                              border: Border(
                                left: BorderSide(
                                  color: Theme.of(context).colorScheme.primary,
                                  width: 3,
                                ),
                              ),
                              borderRadius: BorderRadius.circular(10),
                            )
                          : const BoxDecoration(),
                      child: _ProjectCard(
                        project: project,
                        peers: projects,
                        busy: _compose.running,
                        onQuickStart: () => _quickStartProject(project),
                        onDown: () => _confirmDown(project),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): () {
          setState(() => _showList = true);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _searchFocus.requestFocus();
          });
        },
      },
      child: Focus(
        focusNode: _browserFocus,
        autofocus: true,
        onKeyEvent: (_, event) => handleEscapeKeyEvent(
          event,
          _isNarrow && !_showList && selected != null ? _backToList : null,
        ),
        child: ListenableBuilder(
          listenable: _layout,
          builder: (context, _) => LayoutBuilder(
            builder: (context, constraints) {
              final narrow = constraints.maxWidth < kWideDetailBreakpoint;
              _isNarrow = narrow;
              final detail = selected == null
                  ? const Center(child: Text('选择 Compose 项目以查看详情'))
                  : _buildDetails(context, selected, showBack: narrow);
              if (narrow) {
                return selected == null || _showList ? list : detail;
              }
              final width = _layout
                  .listWidth('compose')
                  .clamp(280.0, constraints.maxWidth - 320);
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(width: width, child: list),
                  PaneDivider(
                    label: '调整 Compose 列表宽度',
                    onResize: (delta) =>
                        _layout.setListWidth('compose', width + delta),
                  ),
                  Expanded(child: detail),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  void _selectProject(ComposeBrowseProject project) {
    setState(() {
      if (_selectedProject != project.identity) {
        _detailRequest++;
        _detailTab = 0;
        _requestedLogService = null;
      }
      _selectedProject = project.identity;
      _showList = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _browserFocus.requestFocus();
    });
  }

  void _backToList() {
    setState(() => _showList = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  Widget _buildOverviewTab(BuildContext context, ComposeBrowseProject project) {
    final failing = project.services.where((s) => s.failure != null).length;
    final source = project.source;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        SectionCard(
          title: '运行摘要',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              KeyValueRow(
                label: '运行状态',
                value:
                    '${project.runningCount}/${project.services.length} 个服务运行中',
              ),
              if (failing > 0)
                KeyValueRow(
                  label: '异常服务',
                  value: '$failing',
                  valueColor: GcmColors.stateFailed(context),
                ),
              composePathRow('管理目录', project.managedDirectory),
              composePathRow('工作目录', project.workingDirectory),
              composePathRow('配置来源', project.configFiles),
              if (source != null) ...[
                KeyValueRow(label: '配置文件数', value: '${source.files.length}'),
                if (source.envFiles.isNotEmpty)
                  KeyValueRow(
                    label: 'env 文件',
                    value: source.envFiles.join('\n'),
                    mono: true,
                  ),
                if (source.profiles.isNotEmpty)
                  KeyValueRow(
                    label: 'Profiles',
                    value: source.profiles.join(', '),
                    mono: true,
                  ),
              ],
            ],
          ),
        ),
        if (project.managedDirectory != null &&
            project.directoryIdentity != null &&
            widget.service.projectService != null) ...[
          const SizedBox(height: 12),
          SectionCard(
            title: '管理目录释放',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('审批范围是整个管理目录，可能包含该目录中的其他项目。'),
                const SizedBox(height: 8),
                OutlinedButton(
                  onPressed: () => _openReleasePreview(project),
                  child: const Text('打开管理目录释放预览'),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildServicesTab(BuildContext context, ComposeBrowseProject project) {
    final canManage =
        project.source != null && project.managedDirectory != null;
    if (project.services.isEmpty) {
      return const Center(child: Text('当前项目暂无服务容器'));
    }
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (!canManage)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              '当前项目缺少已核实的管理目录和配置来源，无法执行逐服务停止、日志或命令。',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: GcmColors.textSecondary(context)),
            ),
          ),
        for (final service in project.services)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: ComposeServiceRow(
                  service: service,
                  showActions: true,
                  canManage: canManage,
                  busy: _compose.running,
                  onStart: () => _startService(project, service.serviceName),
                  onStop: () => _stopService(project, service.serviceName),
                  onRestart: () => _restartServices(
                    project,
                    serviceName: service.serviceName,
                  ),
                  onBuild: () =>
                      _buildServices(project, serviceName: service.serviceName),
                  onPull: () =>
                      _pullServices(project, serviceName: service.serviceName),
                  onLogs: () => _openServiceLogs(service.serviceName),
                  onExec: () => _openExecDialog(project, service.serviceName),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildDetails(
    BuildContext context,
    ComposeBrowseProject project, {
    required bool showBack,
  }) {
    final canManage =
        project.source != null && project.managedDirectory != null;
    final allProjectTasks = _compose.tasks.where((t) {
      if (t.projectIdentity != null) {
        return t.projectIdentity == project.identity;
      }
      if (t.projectName != null) {
        return t.projectName == project.name;
      }
      return true;
    }).toList();
    final visibleTasks = _includeCompletedTasks
        ? allProjectTasks
        : allProjectTasks.where((t) => !t.isTerminal).toList();
    return DetailTabScaffold(
      key: ValueKey(project.identity),
      title: project.name,
      subtitle: '${project.runningCount}/${project.services.length} 个服务运行中',
      leading: StateDot(state: composeProjectStateTone(project)),
      showBack: showBack,
      onBack: _backToList,
      backLabel: '返回列表',
      selectedIndex: _detailTab,
      onTabChanged: (index) {
        setState(() => _detailTab = index);
        if (index == 5) {
          _compose.syncTasks(includeCompleted: _includeCompletedTasks);
        }
      },
      headerBottom: _compose.running ? const LinearProgressIndicator() : null,
      actions: [
        OutlinedButton(
          style: OutlinedButton.styleFrom(
            visualDensity: VisualDensity.compact,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            minimumSize: const Size(0, 30),
            padding: const EdgeInsets.symmetric(horizontal: 10),
          ),
          onPressed: _compose.running
              ? null
              : () => _openUpDialog(project: project),
          child: const Text('up 选项'),
        ),
        Tooltip(
          message: canManage ? '构建项目服务镜像' : '需先核实管理目录与配置来源',
          child: OutlinedButton(
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              minimumSize: const Size(0, 30),
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            onPressed: _compose.running || !canManage
                ? null
                : () => _buildServices(project),
            child: const Text('构建'),
          ),
        ),
        Tooltip(
          message: canManage ? '拉取项目服务镜像' : '需先核实管理目录与配置来源',
          child: OutlinedButton(
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              minimumSize: const Size(0, 30),
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            onPressed: _compose.running || !canManage
                ? null
                : () => _pullServices(project),
            child: const Text('拉取'),
          ),
        ),
        Tooltip(
          message: canManage ? '重启项目服务' : '需先核实管理目录与配置来源',
          child: OutlinedButton(
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              minimumSize: const Size(0, 30),
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            onPressed: _compose.running || !canManage
                ? null
                : () => _restartServices(project),
            child: const Text('重启'),
          ),
        ),
        OutlinedButton(
          style: OutlinedButton.styleFrom(
            foregroundColor: GcmColors.destructive(context),
            visualDensity: VisualDensity.compact,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            minimumSize: const Size(0, 30),
            padding: const EdgeInsets.symmetric(horizontal: 10),
          ),
          onPressed: _compose.running ? null : () => _confirmDown(project),
          child: const Text('down'),
        ),
      ],
      tabs: [
        DetailTab(label: '概览', child: _buildOverviewTab(context, project)),
        DetailTab(
          label: '服务',
          badge: project.services.length,
          child: _buildServicesTab(context, project),
        ),
        DetailTab(
          label: '日志',
          child: ComposeLogsTab(
            service: widget.service,
            project: project,
            refreshToken: _detailRequest,
            requestedService: _requestedLogService,
          ),
        ),
        DetailTab(
          label: '配置',
          child: ComposeConfigTab(
            service: widget.service,
            project: project,
            refreshToken: _detailRequest,
          ),
        ),
        DetailTab(
          label: '事件',
          child: ComposeEventsTab(
            service: widget.service,
            project: project,
            refreshToken: _detailRequest,
          ),
        ),
        DetailTab(
          label: '任务',
          badge: allProjectTasks.where((t) => !t.isTerminal).length,
          child: ComposeTasksTab(
            project: project,
            tasks: visibleTasks,
            includeCompleted: _includeCompletedTasks,
            onIncludeCompletedChanged: (value) {
              setState(() => _includeCompletedTasks = value);
              _compose.syncTasks(includeCompleted: value);
            },
            onRefreshList: () =>
                _compose.syncTasks(includeCompleted: _includeCompletedTasks),
            onSubmitTask: (submission) =>
                _compose.submitTask(project, submission),
            onLookupTask: (taskId) =>
                _compose.refreshTask(taskId, projectIdentity: project.identity),
            onRefreshTask: (taskId) => _compose.refreshTask(taskId),
            onCancelTask: _compose.cancelTask,
          ),
        ),
      ],
    );
  }

  Future<void> _openReleasePreview(ComposeBrowseProject project) async {
    try {
      final fresh = await widget.service.listBrowseProjects();
      if (!mounted || _selectedProject != project.identity) return;
      if (!fresh.any(
        (p) =>
            p.identity == project.identity &&
            p.managedDirectory == project.managedDirectory &&
            p.directoryIdentity == project.directoryIdentity &&
            p.directoryIdentity != null &&
            p.managedDirectory != null,
      )) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('目录身份已变化，请刷新后重试。')));
        return;
      }
      await showDialog<void>(
        context: context,
        builder: (_) => DirectoryCleanupPreviewDialog(
          service: widget.service.projectService!,
          kubernetes: widget.service.kubernetes,
          initialDirectory: project.managedDirectory,
          initialMode: CleanupPreviewMode.workspace,
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('无法核实目录：$error')));
      }
    }
  }
}

/// 插件缺失引导（每次使用前的官方探测失败时显示）。
class _PluginMissingBanner extends StatelessWidget {
  const _PluginMissingBanner({required this.status, required this.onRetry});

  final ComposePluginStatus status;
  final VoidCallback onRetry;

  static const String installCommand =
      'brew install docker-compose && docker compose version';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Expanded(
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        children: [
          Card(
            color: theme.colorScheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('未检测到 compose 插件', style: theme.textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Text(
                    '需要标准 Docker Compose，请安装后核验 docker compose version：',
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          installCommand,
                          style: monoTextStyle(context),
                        ),
                      ),
                      IconButton(
                        tooltip: '复制安装命令',
                        icon: const Icon(Icons.copy, size: 16),
                        onPressed: () => Clipboard.setData(
                          const ClipboardData(text: installCommand),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '若使用独立 Docker CLI，可按上述命令安装 Compose 插件，或在运行时中启用 Docker Compose 支持。\n'
                    '探测结果：${status.detail}',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton(onPressed: onRetry, child: const Text('重新检测')),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ProjectCard extends StatefulWidget {
  const _ProjectCard({
    required this.project,
    required this.peers,
    required this.busy,
    required this.onQuickStart,
    required this.onDown,
  });

  final ComposeBrowseProject project;
  final List<ComposeBrowseProject> peers;
  final bool busy;
  final VoidCallback onQuickStart;
  final VoidCallback onDown;

  @override
  State<_ProjectCard> createState() => _ProjectCardState();
}

class _ProjectCardState extends State<_ProjectCard> {
  bool _servicesExpanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final project = widget.project;
    return SectionCard(
      title: project.name,
      actions: [
        IconButton(
          tooltip: '启动项目',
          padding: const EdgeInsets.all(4),
          constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
          iconSize: 18,
          onPressed: widget.busy ? null : widget.onQuickStart,
          icon: const Icon(Icons.play_arrow_outlined),
        ),
        IconButton(
          tooltip: '停止并移除 (down)',
          padding: const EdgeInsets.all(4),
          constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
          iconSize: 18,
          color: GcmColors.destructive(context),
          onPressed: widget.busy ? null : widget.onDown,
          icon: const Icon(Icons.stop_circle_outlined),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          KeyValueRow(
            label: '运行状态',
            value: '${project.runningCount}/${project.services.length} 个服务运行中',
          ),
          KeyValueRow(label: '服务数', value: '${project.services.length} 个'),
          if (project.services.any((s) => s.failure != null))
            KeyValueRow(
              label: '异常',
              value:
                  '${project.services.where((s) => s.failure != null).length} 个服务异常',
              valueColor: GcmColors.stateFailed(context),
            ),
          composePathRow(
            '工作目录',
            project.workingDirectory,
            peers: widget.peers.map((p) => p.workingDirectory).nonNulls,
          ),
          composePathRow(
            '管理目录',
            project.managedDirectory,
            peers: widget.peers.map((p) => p.managedDirectory).nonNulls,
          ),
          const SizedBox(height: 8),
          InkWell(
            key: ValueKey(('compose-services', project.identity)),
            borderRadius: BorderRadius.circular(4),
            onTap: () {
              setState(() => _servicesExpanded = !_servicesExpanded);
            },
            child: SizedBox(
              height: 32,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '服务与容器',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: GcmColors.textSecondary(context),
                      ),
                    ),
                  ),
                  Icon(
                    _servicesExpanded ? Icons.expand_less : Icons.expand_more,
                    size: 18,
                    color: GcmColors.textSecondary(context),
                  ),
                ],
              ),
            ),
          ),
          if (_servicesExpanded) ...[
            const SizedBox(height: 4),
            for (final service in project.services)
              ComposeServiceRow(service: service),
          ],
        ],
      ),
    );
  }
}

/// 插件输出原样透传（等宽字体 + 截断标记）。
class _OutputCard extends StatelessWidget {
  const _OutputCard({required this.result, this.onClose});

  final ComposeRunResult result;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text('插件输出', style: theme.textTheme.titleSmall),
                const SizedBox(width: 8),
                Text(
                  'exit ${result.exitCode}',
                  style: theme.textTheme.bodySmall,
                ),
                if (result.truncated) ...[
                  const SizedBox(width: 8),
                  Text(
                    '（前段已截断）',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ],
                const Spacer(),
                if (onClose != null)
                  IconButton(
                    tooltip: '关闭输出',
                    iconSize: 16,
                    padding: const EdgeInsets.all(2),
                    constraints: const BoxConstraints(
                      minWidth: 24,
                      minHeight: 24,
                    ),
                    onPressed: onClose,
                    icon: const Icon(Icons.close),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              constraints: const BoxConstraints(maxHeight: 280),
              padding: const EdgeInsets.all(8),
              color: theme.colorScheme.surfaceContainerHighest,
              child: SingleChildScrollView(
                child: SelectableText(
                  result.output.isEmpty ? '（无输出）' : result.output,
                  style: monoTextStyle(context),
                ),
              ),
            ),
            if (result.imageHistory.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('旧镜像回收', style: theme.textTheme.titleSmall),
              for (final row in result.imageHistory)
                SelectableText(
                  '${row['identity'] ?? row['id'] ?? ''} · '
                  '${row['result']}（${row['reason']}）',
                  style: theme.textTheme.bodySmall,
                ),
            ],
          ],
        ),
      ),
    );
  }
}

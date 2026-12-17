/// Compose 页（ui-ia.md D6）：插件检测（缺失→引导）、label 聚合的项目列表、
/// up/down 操作与插件原文输出透传（截断标记）。
///
/// v1 只做 up/down（插件没有 ps/diff/logs）；项目发现走容器 label 聚合，
/// 不依赖插件。
library;

// Controller constructors assign private fields from named parameters.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/compose_project_input.dart';
import '../../services/compose_service.dart';
import '../../services/errors.dart';
import '../../services/project_cleanup.dart';
import '../resource_browser.dart';
import '../system/readiness_controller.dart';
import '../projects/directory_cleanup_preview_dialog.dart';
import '../../app/placeholders.dart';
import '../../app/section_widgets.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/desktop_layout.dart';
import '../../ui/text.dart';

/// Compose 页数据状态（页面级 ChangeNotifier）。up/down 参数（文件路径等）
/// 是页面局部 State，不进 controller。
class ComposeController extends ChangeNotifier {
  ComposeController({required ComposeService service}) : _service = service;

  final ComposeService _service;

  ComposePluginStatus? plugin;
  List<ComposeBrowseProject> projects = const [];
  ComposeRunResult? lastRun;
  bool loading = false;
  bool running = false;
  GcmException? lastError;
  bool _disposed = false;
  int _inventoryRequest = 0;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// 每次进入/重试都重新探测（升级 container 会清空插件目录，绝不缓存）。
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

  Future<void> up({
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

  Future<void> down({String? file, String? projectName}) =>
      _run(() => _service.down(file: file, projectName: projectName));

  Future<void> _run(Future<ComposeRunResult> Function() action) async {
    if (running) return;
    ++_inventoryRequest;
    running = true;
    lastError = null;
    lastRun = null;
    notifyListeners();
    try {
      final result = await action();
      if (_disposed) return;
      lastRun = result;
      final request = ++_inventoryRequest;
      // up/down 改变项目集合，成功后刷新一次。
      final found = await _service.listBrowseProjects();
      if (_disposed || request != _inventoryRequest) return;
      projects = found;
    } on GcmException catch (error) {
      lastError = error;
    } catch (error) {
      lastError = GcmException(GcmErrorCode.internal, '未预期的错误', cause: error);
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

class _ComposePageState extends State<ComposePage> {
  late final ComposeController _compose;
  final _fileController = TextEditingController();
  final _projectController = TextEditingController();
  final _directoryController = TextEditingController();
  final _serviceController = TextEditingController();
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  final _browserFocus = FocusNode();
  bool _protected = false;
  bool _dryRun = false;
  late final DesktopLayout _layout = widget.layout ?? DesktopLayout();
  String? _selectedProject;
  int _detailTab = 0;
  bool _showList = false;
  int _detailRequest = 0;
  bool _detailLoading = false;
  String? _detailText;
  bool _ready = false;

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
    _fileController.dispose();
    _projectController.dispose();
    _directoryController.dispose();
    _serviceController.dispose();
    _searchController.dispose();
    _searchFocus.dispose();
    _browserFocus.dispose();
    if (widget.layout == null) _layout.dispose();
    super.dispose();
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
              subtitle: '标准 Docker Compose· 项目按容器 label 聚合',
              loading: _compose.loading,
              onRefresh: () {
                final selected = _compose.projects
                    .where((p) => p.identity == _selectedProject)
                    .firstOrNull;
                final shouldReload =
                    selected != null && _detailTab >= 2 && !_detailLoading;
                setState(() {
                  _detailRequest++;
                  if (!shouldReload) {
                    _detailText = null;
                    _detailLoading = false;
                  }
                });
                unawaited(_compose.refresh());
                if (shouldReload) {
                  unawaited(_loadDetail(selected, _detailTab));
                }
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
        .where(
          (p) =>
              '${p.name} ${p.managedDirectory ?? ""} ${p.workingDirectory ?? ""} ${p.configFiles ?? ""}'
                  .toLowerCase()
                  .contains(query),
        )
        .toList();
    final selected = _compose.projects
        .where((p) => p.identity == _selectedProject)
        .firstOrNull;
    final list = ListView(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      children: [
        TextField(
          controller: _searchController,
          focusNode: _searchFocus,
          decoration: const InputDecoration(labelText: '搜索 Compose 项目'),
          onChanged: (value) => setState(() {
            final trimmed = value.trim().toLowerCase();
            if (_selectedProject != null &&
                !_compose.projects.any(
                  (p) =>
                      p.identity == _selectedProject &&
                      '${p.name} ${p.managedDirectory ?? ""} ${p.workingDirectory ?? ""} ${p.configFiles ?? ""}'
                          .toLowerCase()
                          .contains(trimmed),
                )) {
              _selectedProject = null;
              _detailRequest++;
            }
          }),
          onSubmitted: (_) {
            if (projects.length == 1) _selectProject(projects.single);
          },
        ),
        if (_compose.lastError == null && !_compose.loading)
          _ProjectList(
            projects: projects,
            selectedIdentity: _selectedProject,
            onSelect: _selectProject,
          ),
        const SizedBox(height: 16),
        _buildRunCard(context),
        if (_compose.lastRun case final run?) _OutputCard(result: run),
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
        const SingleActivator(LogicalKeyboardKey.escape): _backToList,
      },
      child: Focus(
        focusNode: _browserFocus,
        autofocus: true,
        child: ListenableBuilder(
          listenable: _layout,
          builder: (context, _) => LayoutBuilder(
            builder: (context, constraints) {
              final narrow = constraints.maxWidth < kWideDetailBreakpoint;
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
        _detailText = null;
        _detailLoading = false;
        _detailTab = 0;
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

  Widget _buildDetails(
    BuildContext context,
    ComposeBrowseProject project, {
    required bool showBack,
  }) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (showBack)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: _backToList,
              icon: const Icon(Icons.arrow_back),
              label: const Text('返回列表'),
            ),
          ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(project.name, style: Theme.of(context).textTheme.titleMedium),
            Wrap(
              spacing: 8,
              children: [
                for (final (index, label) in ['概览', '服务', '日志', '配置'].indexed)
                  ChoiceChip(
                    label: Text(label),
                    selected: _detailTab == index,
                    onSelected: (_) {
                      setState(() {
                        _detailTab = index;
                        _detailText = null;
                        _detailLoading = false;
                        _detailRequest++;
                      });
                      if (index >= 2) unawaited(_loadDetail(project, index));
                    },
                  ),
              ],
            ),
            if (_detailTab == 0)
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${project.runningCount}/${project.services.length} 个服务运行中',
                  ),
                  if (project.services.any((s) => s.failure != null))
                    Text(
                      '异常服务：${project.services.where((s) => s.failure != null).length}',
                    ),
                  if (project.managedDirectory != null &&
                      project.directoryIdentity != null &&
                      widget.service.projectService != null) ...[
                    const Text('审批范围是整个管理目录，可能包含该目录中的其他项目。'),
                    OutlinedButton(
                      onPressed: () => _openReleasePreview(project),
                      child: const Text('打开管理目录释放预览'),
                    ),
                  ],
                  _pathRow('管理目录', project.managedDirectory),
                  _pathRow('工作目录', project.workingDirectory),
                  _pathRow('配置来源', project.configFiles),
                ],
              )
            else if (_detailTab == 1)
              for (final service in project.services)
                _ComposeServiceRow(service: service)
            else if (_detailLoading)
              const LinearProgressIndicator()
            else
              SelectableText(_detailText ?? '当前项目缺少可核实的目录和配置来源，无法读取。'),
          ],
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

  Future<void> _loadDetail(ComposeBrowseProject project, int tab) async {
    final source = project.source;
    final directory = project.managedDirectory;
    if (source == null || directory == null) return;
    final request = _detailRequest;
    setState(() => _detailLoading = true);
    String text;
    try {
      if (tab == 3) {
        final config = await widget.service.effectiveConfig(source);
        text = const JsonEncoder.withIndent('  ').convert(config);
      } else {
        final entries = <String>[];
        for (final service
            in project.services
                .map((s) => s.serviceName)
                .where((s) => s.isNotEmpty)
                .toSet()) {
          final logs = await widget.service.readServiceLogs(
            source,
            path: directory,
            service: service,
            tail: 200,
          );
          entries.add('$service\n${logs.stdout}${logs.stderr}');
        }
        text = entries.isEmpty ? '没有可读取的服务日志' : entries.join('\n\n');
      }
    } catch (error) {
      text = '读取失败：$error';
    }
    if (!mounted ||
        request != _detailRequest ||
        _selectedProject != project.identity ||
        _detailTab != tab) {
      return;
    }
    setState(() {
      _detailLoading = false;
      _detailText = text;
    });
  }

  Widget _buildRunCard(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('up / down', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            TextField(
              controller: _fileController,
              decoration: const InputDecoration(
                labelText: 'compose 文件绝对路径',
                hintText: '/Users/you/app/compose.yaml',
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _projectController,
              decoration: const InputDecoration(
                labelText: '项目名（可选；缺省取文件 name 或目录名）',
                isDense: true,
              ),
            ),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                Checkbox(
                  value: _dryRun,
                  onChanged: _protected
                      ? null
                      : (value) => setState(() => _dryRun = value ?? false),
                ),
                Text('dry-run（只打印计划，不改动资源）', style: theme.textTheme.bodySmall),
                OutlinedButton(onPressed: null, child: const Text('down')),
                FilledButton(
                  onPressed: _compose.running ? null : _runUp,
                  child: Text(
                    _compose.running
                        ? '执行中…'
                        : _protected
                        ? '换版'
                        : 'up',
                  ),
                ),
              ],
            ),
            const Text('down 暂不可用：无法核实同名项目的全部网络归属。'),
            TextField(
              controller: _directoryController,
              decoration: const InputDecoration(
                labelText: '管理目录绝对路径（执行 up 时必填）',
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _protected,
              title: const Text('受保护的单服务换版'),
              onChanged: _dryRun || _compose.running
                  ? null
                  : (value) => setState(() => _protected = value),
            ),
            if (_protected) ...[
              TextField(
                controller: _serviceController,
                decoration: const InputDecoration(labelText: 'Compose 服务名'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String get _projectOrEmpty => _projectController.text.trim();

  void _runUp() => unawaited(
    _compose.up(
      file: _fileController.text.trim(),
      projectName: _projectOrEmpty.isEmpty ? null : _projectOrEmpty,
      dryRun: _dryRun,
      path: _dryRun ? null : _directoryController.text.trim(),
      protectedService: _protected ? _serviceController.text.trim() : null,
    ),
  );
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
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontFamily: 'Menlo',
                          ),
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

class _ProjectList extends StatelessWidget {
  const _ProjectList({
    required this.projects,
    required this.selectedIdentity,
    required this.onSelect,
  });

  final List<ComposeBrowseProject> projects;
  final String? selectedIdentity;
  final ValueChanged<ComposeBrowseProject> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (projects.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Text(
          '当前没有 Compose 项目（由 com.docker.compose.project label 聚合）',
          style: theme.textTheme.bodyMedium,
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final project in projects)
          Padding(
            padding: const EdgeInsets.only(bottom: 16),
            child: InkWell(
              key: ValueKey(project.identity),
              onTap: () => onSelect(project),
              child: DecoratedBox(
                decoration: project.identity == selectedIdentity
                    ? BoxDecoration(
                        color: GcmColors.selectedRowSurface(context),
                        border: Border(
                          left: BorderSide(
                            color: theme.colorScheme.primary,
                            width: 3,
                          ),
                        ),
                        borderRadius: BorderRadius.circular(8),
                      )
                    : const BoxDecoration(),
                child: _ProjectCard(project: project, peers: projects),
              ),
            ),
          ),
      ],
    );
  }
}

class _ProjectCard extends StatefulWidget {
  const _ProjectCard({required this.project, required this.peers});

  final ComposeBrowseProject project;
  final List<ComposeBrowseProject> peers;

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
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _KvRow(
            '运行状态',
            '${project.runningCount}/${project.services.length} 个服务运行中',
          ),
          _KvRow('服务数', '${project.services.length} 个'),
          if (project.services.any((s) => s.failure != null))
            _KvRow(
              '异常',
              '${project.services.where((s) => s.failure != null).length} 个服务异常',
            ),
          _pathRow(
            '工作目录',
            project.workingDirectory,
            peers: widget.peers.map((p) => p.workingDirectory).nonNulls,
          ),
          _pathRow(
            '管理目录',
            project.managedDirectory,
            peers: widget.peers.map((p) => p.managedDirectory).nonNulls,
          ),
          const SizedBox(height: 8),
          InkWell(
            key: ValueKey(project.identity),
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
              _ComposeServiceRow(service: service),
          ],
        ],
      ),
    );
  }
}

class _ComposeServiceRow extends StatelessWidget {
  const _ComposeServiceRow({required this.service});

  final ComposeProjectService service;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final state = service.state.wireName;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  service.serviceName.isEmpty
                      ? service.containerId
                      : service.serviceName,
                  style: theme.textTheme.bodyMedium,
                ),
              ),
              StateDot(state: state),
              const SizedBox(width: 6),
              Text(
                _composeStateLabel(state),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: GcmColors.stateColorOf(context, state),
                ),
              ),
            ],
          ),
          _KvRow(
            '容器 ID',
            service.containerId,
            valueWidget: CopyValue(value: service.containerId),
          ),
          if (service.failure case final failure?) Text(failure),
          if (service.health case final health?) Text('健康状态：$health'),
        ],
      ),
    );
  }
}

String _composeStateLabel(String state) => switch (state) {
  'running' => '运行中',
  'stopped' || 'exited' => '已停止',
  'paused' => '已暂停',
  'starting' => '启动中',
  'stopping' => '停止中',
  'restarting' => '重启中',
  'unknown' => '未知',
  _ => state,
};

Widget _pathRow(
  String label,
  String? path, {
  Iterable<String> peers = const [],
}) => _KvRow(
  label,
  path ?? '未知',
  valueWidget: path == null
      ? const Text('未知')
      : Tooltip(
          message: path,
          child: CopyValue(
            value: path,
            display: compactPathDisplay(path, peers: peers),
          ),
        ),
);

/// label 灰 + value 两列行。
class _KvRow extends StatelessWidget {
  const _KvRow(this.label, this.value, {this.valueWidget});

  final String label;
  final String value;
  final Widget? valueWidget;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 110,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
          ),
          Expanded(
            child:
                valueWidget ??
                SelectableText(
                  value.isEmpty ? '—' : value,
                  style: theme.textTheme.bodyMedium,
                ),
          ),
        ],
      ),
    );
  }
}

/// 插件输出原样透传（等宽字体 + 截断标记）。
class _OutputCard extends StatelessWidget {
  const _OutputCard({required this.result});

  final ComposeRunResult result;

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
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontFamily: 'Menlo',
                  ),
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

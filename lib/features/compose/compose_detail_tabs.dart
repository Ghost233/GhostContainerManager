library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/compose_event.dart';
import '../../services/compose_service.dart';
import '../../services/container_models.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/text.dart' hide formatBytes;
import '../resource_browser.dart';
import 'compose_dialogs.dart';

/// UI-tracked snapshot of a Compose background task.
class ComposeTaskRecord {
  const ComposeTaskRecord({
    required this.taskId,
    required this.state,
    this.projectIdentity,
    this.projectName,
    this.serviceName,
    this.containerId,
    this.createdAt,
    this.exitCode,
    this.stdout,
    this.stderr,
    this.resourceWarning,
    this.stopStatus,
    this.error,
  });

  factory ComposeTaskRecord.fromPayload(
    Map<String, Object?> payload, {
    String? projectIdentity,
    String? projectName,
    String? serviceName,
  }) => ComposeTaskRecord(
    taskId: (payload['taskId'] ?? '').toString(),
    state: (payload['state'] ?? 'unknown').toString(),
    projectIdentity: projectIdentity,
    projectName: projectName ?? payload['project'] as String?,
    serviceName: serviceName ?? payload['service'] as String?,
    containerId: payload['containerId'] as String?,
    createdAt: payload['createdAt'] as String?,
    exitCode: payload['exitCode'] as int?,
    stdout: payload['stdout'] as String?,
    stderr: payload['stderr'] as String?,
    resourceWarning: payload['resourceWarning'] as String?,
    stopStatus: payload['stopStatus'] as String?,
    error: payload['message'] as String?,
  );

  final String taskId;
  final String state;
  final String? projectIdentity;
  final String? projectName;
  final String? serviceName;
  final String? containerId;
  final String? createdAt;
  final int? exitCode;
  final String? stdout;
  final String? stderr;
  final String? resourceWarning;
  final String? stopStatus;
  final String? error;

  bool get isTerminal => state == 'exited' || state == 'failed';
}

String composeStateLabel(String state) => switch (state) {
  'running' => '运行中',
  'stopped' || 'exited' => '已停止',
  'paused' => '已暂停',
  'starting' => '启动中',
  'stopping' => '停止中',
  'restarting' => '重启中',
  'unknown' => '未知',
  _ => state,
};

String composeProjectStateTone(ComposeBrowseProject project) {
  if (project.services.any((s) => s.failure != null)) return 'failed';
  if (project.services.isEmpty) return 'stopped';
  if (project.runningCount == project.services.length) return 'running';
  if (project.runningCount > 0) return 'starting';
  return 'stopped';
}

Widget composePathRow(
  String label,
  String? path, {
  Iterable<String> peers = const [],
  String emptyLabel = '未知',
}) => KeyValueRow(
  label: label,
  value: path ?? emptyLabel,
  display: path == null ? null : compactPathDisplay(path, peers: peers),
  copyable: path != null,
  mono: path != null,
);

/// Service row shared by expandable project cards and the `服务` detail tab.
class ComposeServiceRow extends StatelessWidget {
  const ComposeServiceRow({
    super.key,
    required this.service,
    this.showActions = false,
    this.canManage = false,
    this.busy = false,
    this.onStart,
    this.onStop,
    this.onRestart,
    this.onBuild,
    this.onPull,
    this.onLogs,
    this.onExec,
  });

  final ComposeProjectService service;
  final bool showActions;
  final bool canManage;
  final bool busy;
  final VoidCallback? onStart;
  final VoidCallback? onStop;
  final VoidCallback? onRestart;
  final VoidCallback? onBuild;
  final VoidCallback? onPull;
  final VoidCallback? onLogs;
  final VoidCallback? onExec;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final state = service.state.wireName;
    final running = service.state == ContainerState.running;
    final hasName = service.serviceName.isNotEmpty;
    final actionEnabled = canManage && hasName && !busy;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  hasName ? service.serviceName : service.containerId,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              StateDot(state: state),
              const SizedBox(width: 6),
              Text(
                composeStateLabel(state),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: GcmColors.stateColorOf(context, state),
                ),
              ),
            ],
          ),
          KeyValueRow(
            label: '容器 ID',
            value: service.containerId,
            valueWidget: CopyValue(value: service.containerId),
          ),
          if (service.failure case final failure?)
            Text(
              failure,
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.stateFailed(context),
              ),
            ),
          if (service.health case final health?)
            Text('健康状态：$health', style: theme.textTheme.bodySmall),
          if (showActions) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                if (!running && onStart != null)
                  OutlinedButton(
                    onPressed: actionEnabled ? onStart : null,
                    child: const Text('启动'),
                  ),
                if (running && onStop != null)
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: GcmColors.destructive(context),
                    ),
                    onPressed: actionEnabled ? onStop : null,
                    child: const Text('停止'),
                  ),
                if (onRestart != null)
                  TextButton(
                    onPressed: actionEnabled ? onRestart : null,
                    child: const Text('重启'),
                  ),
                if (onBuild != null)
                  TextButton(
                    onPressed: actionEnabled ? onBuild : null,
                    child: const Text('构建'),
                  ),
                if (onPull != null)
                  TextButton(
                    onPressed: actionEnabled ? onPull : null,
                    child: const Text('拉取'),
                  ),
                if (onLogs != null)
                  TextButton(
                    onPressed: actionEnabled ? onLogs : null,
                    child: const Text('查看日志'),
                  ),
                if (onExec != null)
                  TextButton(
                    onPressed: actionEnabled && running ? onExec : null,
                    child: const Text('执行命令'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Logs tab for a managed Compose project with service & tail selection.
class ComposeLogsTab extends StatefulWidget {
  const ComposeLogsTab({
    super.key,
    required this.service,
    required this.project,
    required this.refreshToken,
    this.requestedService,
  });

  final ComposeService service;
  final ComposeBrowseProject project;
  final int refreshToken;
  final String? requestedService;

  @override
  State<ComposeLogsTab> createState() => _ComposeLogsTabState();
}

class _ComposeLogsTabState extends State<ComposeLogsTab> {
  static const _tailOptions = [50, 100, 200, 500, 1000];
  String? _selectedService;
  int _tail = 200;
  bool _loading = false;
  bool _truncated = false;
  String? _text;
  String? _error;
  int _requestId = 0;

  List<String> get _serviceNames => widget.project.services
      .map((s) => s.serviceName)
      .where((s) => s.isNotEmpty)
      .toSet()
      .toList();

  @override
  void initState() {
    super.initState();
    _selectedService = widget.requestedService;
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant ComposeLogsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.project.identity != widget.project.identity) {
      _selectedService = widget.requestedService;
      unawaited(_load());
      return;
    }
    if (widget.requestedService != oldWidget.requestedService &&
        widget.requestedService != null) {
      _selectedService = widget.requestedService;
      unawaited(_load());
      return;
    }
    if (widget.refreshToken != oldWidget.refreshToken) {
      if (_loading) {
        _requestId++;
        setState(() {
          _loading = false;
          _text = null;
          _error = null;
          _truncated = false;
        });
      } else {
        unawaited(_load());
      }
    }
  }

  Future<void> _load() async {
    final source = widget.project.source;
    final directory = widget.project.managedDirectory;
    if (source == null || directory == null) return;
    final request = ++_requestId;
    setState(() {
      _loading = true;
      _error = null;
      _truncated = false;
    });
    try {
      final names = _serviceNames;
      final targets =
          _selectedService != null && names.contains(_selectedService)
          ? [_selectedService!]
          : names;
      final entries = <String>[];
      var anyTruncated = false;
      for (final name in targets) {
        final logs = await widget.service.readServiceLogs(
          source,
          path: directory,
          service: name,
          tail: _tail,
        );
        if (logs.truncated) anyTruncated = true;
        entries.add('=== $name ===\n${logs.stdout}${logs.stderr}');
      }
      if (!mounted || request != _requestId) return;
      setState(() {
        _text = entries.isEmpty ? '没有可读取的服务日志' : entries.join('\n\n');
        _truncated = anyTruncated;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || request != _requestId) return;
      setState(() {
        _error = '读取失败：${composeErrorText(error)}';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.project.source == null ||
        widget.project.managedDirectory == null) {
      return const Padding(
        padding: EdgeInsets.all(16),
        child: SelectableText('当前项目缺少可核实的目录和配置来源，无法读取。'),
      );
    }
    final theme = Theme.of(context);
    final names = _serviceNames;
    final currentService = names.contains(_selectedService)
        ? _selectedService
        : null;
    final text = _text ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              DropdownButton<String?>(
                key: const Key('compose-log-service-picker'),
                value: currentService,
                isDense: true,
                items: [
                  const DropdownMenuItem(value: null, child: Text('全部服务')),
                  for (final name in names)
                    DropdownMenuItem(value: name, child: Text(name)),
                ],
                onChanged: _loading
                    ? null
                    : (value) {
                        setState(() => _selectedService = value);
                        unawaited(_load());
                      },
              ),
              DropdownButton<int>(
                value: _tail,
                isDense: true,
                items: [
                  for (final option in _tailOptions)
                    DropdownMenuItem(
                      value: option,
                      child: Text('最近 $option 行'),
                    ),
                ],
                onChanged: _loading
                    ? null
                    : (value) {
                        if (value == null) return;
                        setState(() => _tail = value);
                        unawaited(_load());
                      },
              ),
              if (_truncated)
                Text(
                  '（部分输出已截断）',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              IconButton(
                tooltip: '复制日志',
                onPressed: text.isEmpty
                    ? null
                    : () => Clipboard.setData(ClipboardData(text: text)),
                icon: const Icon(Icons.copy, size: 18),
              ),
              IconButton(
                tooltip: '刷新日志',
                onPressed: _loading ? null : _load,
                icon: const Icon(Icons.refresh, size: 18),
              ),
            ],
          ),
        ),
        if (_loading) const LinearProgressIndicator(),
        Expanded(
          child: _error != null
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: SelectableText(
                    _error!,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                )
              : SelectionArea(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                    child: Text(
                      text.isEmpty
                          ? (_loading ? '正在读取日志…' : '暂无日志，点击刷新重新读取。')
                          : text,
                      style: monoTextStyle(context),
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

/// Effective config & isolated `validateConfig` tab.
class ComposeConfigTab extends StatefulWidget {
  const ComposeConfigTab({
    super.key,
    required this.service,
    required this.project,
    required this.refreshToken,
  });

  final ComposeService service;
  final ComposeBrowseProject project;
  final int refreshToken;

  @override
  State<ComposeConfigTab> createState() => _ComposeConfigTabState();
}

class _ComposeConfigTabState extends State<ComposeConfigTab> {
  bool _loading = false;
  bool _validating = false;
  String? _text;
  String? _error;
  String? _validationMessage;
  bool _validationOk = false;
  int _requestId = 0;
  int _validateRequestId = 0;

  String? get _primaryFile {
    final source = widget.project.source;
    if (source != null && source.files.isNotEmpty) return source.files.first;
    final raw = widget.project.configFiles;
    if (raw == null) return null;
    final first = raw.split(',').first.trim();
    return first.startsWith('/') ? first : null;
  }

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant ComposeConfigTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.project.identity != widget.project.identity) {
      _validationMessage = null;
      unawaited(_load());
      return;
    }
    if (widget.refreshToken != oldWidget.refreshToken) {
      if (_loading) {
        _requestId++;
        setState(() {
          _loading = false;
          _text = null;
          _error = null;
        });
      } else {
        unawaited(_load());
      }
    }
  }

  Future<void> _load() async {
    final source = widget.project.source;
    final directory = widget.project.managedDirectory;
    if (source == null || directory == null) return;
    final request = ++_requestId;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final config = await widget.service.effectiveConfig(source);
      if (!mounted || request != _requestId) return;
      setState(() {
        _text = const JsonEncoder.withIndent('  ').convert(config);
        _loading = false;
      });
    } catch (error) {
      if (!mounted || request != _requestId) return;
      setState(() {
        _error = '读取失败：${composeErrorText(error)}';
        _loading = false;
      });
    }
  }

  Future<void> _validate() async {
    final file = _primaryFile;
    if (file == null || _validating) return;
    final request = ++_validateRequestId;
    setState(() {
      _validating = true;
      _validationMessage = null;
    });
    try {
      final result = await widget.service.validateConfig(file, summary: true);
      if (!mounted || request != _validateRequestId) return;
      setState(() {
        _validationOk = true;
        _validationMessage = formatComposeValidationSummary(result);
        _validating = false;
      });
    } catch (error) {
      if (!mounted || request != _validateRequestId) return;
      setState(() {
        _validationOk = false;
        _validationMessage = composeErrorText(error);
        _validating = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasManagedSource =
        widget.project.source != null &&
        widget.project.managedDirectory != null;
    final text = _text ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (_primaryFile != null)
                OutlinedButton(
                  onPressed: _validating ? null : _validate,
                  child: const Text('校验配置'),
                ),
              TextButton.icon(
                onPressed: text.isEmpty
                    ? null
                    : () => Clipboard.setData(ClipboardData(text: text)),
                icon: const Icon(Icons.copy, size: 16),
                label: const Text('复制'),
              ),
              if (hasManagedSource)
                IconButton(
                  tooltip: '刷新配置',
                  onPressed: _loading ? null : _load,
                  icon: const Icon(Icons.refresh, size: 18),
                ),
            ],
          ),
        ),
        if (_loading || _validating) const LinearProgressIndicator(),
        if (_validationMessage case final message?)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Material(
              color: theme.colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: SelectableText(
                  message,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: _validationOk
                        ? GcmColors.stateColorOf(context, 'running')
                        : GcmColors.stateFailed(context),
                  ),
                ),
              ),
            ),
          ),
        Expanded(
          child: !hasManagedSource
              ? const Padding(
                  padding: EdgeInsets.all(16),
                  child: SelectableText('当前项目缺少可核实的目录和配置来源，无法读取。'),
                )
              : _error != null
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: SelectableText(
                    _error!,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                )
              : SelectionArea(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                    child: Text(
                      text.isEmpty
                          ? (_loading ? '正在读取生效配置…' : '当前项目配置尚未加载，请点击刷新。')
                          : text,
                      style: monoTextStyle(context),
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

/// Container lifecycle events tab backed by `ComposeService.readEvents`.
class ComposeEventsTab extends StatefulWidget {
  const ComposeEventsTab({
    super.key,
    required this.service,
    required this.project,
    required this.refreshToken,
  });

  final ComposeService service;
  final ComposeBrowseProject project;
  final int refreshToken;

  @override
  State<ComposeEventsTab> createState() => _ComposeEventsTabState();
}

class _ComposeEventsTabState extends State<ComposeEventsTab> {
  static const _sinceOptions = <String?, String>{
    '15m': '最近 15 分钟',
    '1h': '最近 1 小时',
    '24h': '最近 24 小时',
    null: '全部保留事件',
  };
  String? _since = '1h';
  String? _serviceFilter;
  bool _loading = false;
  String? _error;
  List<ComposeEvent> _events = const [];
  int _requestId = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant ComposeEventsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.project.identity != widget.project.identity) {
      _serviceFilter = null;
      unawaited(_load());
      return;
    }
    if (widget.refreshToken != oldWidget.refreshToken) {
      if (_loading) {
        _requestId++;
        setState(() => _loading = false);
      } else {
        unawaited(_load());
      }
    }
  }

  Future<void> _load() async {
    final request = ++_requestId;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final events = await widget.service.readEvents(
        path: widget.project.managedDirectory,
        projectName: widget.project.name,
        service: _serviceFilter,
        since: _since,
      );
      if (!mounted || request != _requestId) return;
      final sorted = [...events]
        ..sort((a, b) => b.timeNano.compareTo(a.timeNano));
      setState(() {
        _events = sorted;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || request != _requestId) return;
      setState(() {
        _error = '读取事件失败：${composeErrorText(error)}';
        _loading = false;
      });
    }
  }

  String _eventTone(String action) => switch (action) {
    'start' => 'running',
    'die' || 'oom' => 'failed',
    'create' => 'starting',
    _ => 'unknown',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final serviceNames = widget.project.services
        .map((s) => s.serviceName)
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList();
    final selectedService = serviceNames.contains(_serviceFilter)
        ? _serviceFilter
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              DropdownButton<String?>(
                value: _since,
                isDense: true,
                items: [
                  for (final entry in _sinceOptions.entries)
                    DropdownMenuItem(
                      value: entry.key,
                      child: Text(entry.value),
                    ),
                ],
                onChanged: _loading
                    ? null
                    : (value) {
                        setState(() => _since = value);
                        unawaited(_load());
                      },
              ),
              DropdownButton<String?>(
                value: selectedService,
                isDense: true,
                items: [
                  const DropdownMenuItem(value: null, child: Text('全部服务')),
                  for (final name in serviceNames)
                    DropdownMenuItem(value: name, child: Text(name)),
                ],
                onChanged: _loading
                    ? null
                    : (value) {
                        setState(() => _serviceFilter = value);
                        unawaited(_load());
                      },
              ),
              IconButton(
                tooltip: '刷新事件',
                onPressed: _loading ? null : _load,
                icon: const Icon(Icons.refresh, size: 18),
              ),
            ],
          ),
        ),
        if (_loading) const LinearProgressIndicator(),
        Expanded(
          child: _error != null
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: SelectableText(
                    _error!,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                )
              : _events.isEmpty
              ? Center(child: Text(_loading ? '正在读取事件…' : '暂无相关事件'))
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                  itemCount: _events.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final event = _events[index];
                    final timestamp = DateTime.fromMillisecondsSinceEpoch(
                      event.time * 1000,
                    );
                    final subject =
                        event.service ?? event.name ?? event.containerId;
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              StateDot(
                                state: _eventTone(event.action),
                                size: 8,
                              ),
                              Text(
                                '${event.action} · $subject',
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              if (event.exitCode case final code?)
                                Text(
                                  'exit $code',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: code == 0
                                        ? GcmColors.textSecondary(context)
                                        : GcmColors.stateFailed(context),
                                  ),
                                ),
                              Text(
                                formatDateTime(timestamp),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: GcmColors.textSecondary(context),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          CopyValue(value: event.containerId),
                          if (event.image case final image?)
                            Text(image, style: monoTextStyle(context)),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

/// Background tasks tab backed by `submitTask` / `taskStatus` / `cancelTask`.
class ComposeTasksTab extends StatefulWidget {
  const ComposeTasksTab({
    super.key,
    required this.project,
    required this.tasks,
    required this.onSubmitTask,
    required this.onLookupTask,
    required this.onRefreshTask,
    required this.onCancelTask,
    this.onRefreshList,
    this.includeCompleted = true,
    this.onIncludeCompletedChanged,
  });

  final ComposeBrowseProject project;
  final List<ComposeTaskRecord> tasks;
  final Future<String?> Function(ComposeTaskSubmission submission) onSubmitTask;
  final Future<String?> Function(String taskId) onLookupTask;
  final Future<String?> Function(String taskId) onRefreshTask;
  final Future<String?> Function(String taskId) onCancelTask;
  final VoidCallback? onRefreshList;
  final bool includeCompleted;
  final ValueChanged<bool>? onIncludeCompletedChanged;

  @override
  State<ComposeTasksTab> createState() => _ComposeTasksTabState();
}

class _ComposeTasksTabState extends State<ComposeTasksTab> {
  final _lookup = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _lookup.dispose();
    super.dispose();
  }

  Future<void> _openSubmit() async {
    final services = widget.project.services
        .map((s) => s.serviceName)
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList();
    final submission = await showDialog<ComposeTaskSubmission>(
      context: context,
      builder: (_) => ComposeSubmitTaskDialog(services: services),
    );
    if (!mounted || submission == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.onSubmitTask(submission);
    if (mounted) {
      setState(() {
        _busy = false;
        _error = error;
      });
    }
  }

  Future<void> _doLookup() async {
    final id = _lookup.text.trim();
    if (id.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.onLookupTask(id);
    if (mounted) {
      setState(() {
        _busy = false;
        _error = error;
        if (error == null) _lookup.clear();
      });
    }
  }

  Future<void> _refreshOne(String taskId) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.onRefreshTask(taskId);
    if (mounted) {
      setState(() {
        _busy = false;
        _error = error;
      });
    }
  }

  Future<void> _cancelOne(String taskId) async {
    if (_busy) return;
    final confirmed = await showComposeActionConfirmDialog(
      context,
      title: '取消后台任务',
      message: '确认停止并取消后台任务 $taskId？',
      confirmLabel: '确认取消',
      destructive: true,
    );
    if (!mounted || !confirmed) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.onCancelTask(taskId);
    if (mounted) {
      setState(() {
        _busy = false;
        _error = error;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final canSubmit =
        widget.project.source != null &&
        widget.project.managedDirectory != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Tooltip(
                message: canSubmit ? '提交一次性 compose run 任务' : '需先核实管理目录与配置来源',
                child: FilledButton(
                  onPressed: canSubmit && !_busy ? _openSubmit : null,
                  child: const Text('新建任务'),
                ),
              ),
              SizedBox(
                width: 220,
                child: TextField(
                  controller: _lookup,
                  enabled: !_busy,
                  style: monoTextStyle(context),
                  decoration: const InputDecoration(
                    labelText: '按任务 ID 查询',
                    hintText: 'gcm-task-…',
                  ),
                  onSubmitted: (_) => _doLookup(),
                ),
              ),
              OutlinedButton(
                onPressed: _busy ? null : _doLookup,
                child: const Text('查询'),
              ),
              if (widget.onIncludeCompletedChanged case final onToggle?)
                FilterChip(
                  key: const Key('compose-tasks-include-completed'),
                  label: const Text('显示已完成'),
                  selected: widget.includeCompleted,
                  visualDensity: VisualDensity.compact,
                  onSelected: _busy ? null : onToggle,
                ),
              if (widget.onRefreshList case final onRefresh?)
                IconButton(
                  tooltip: '刷新任务列表',
                  onPressed: _busy ? null : onRefresh,
                  icon: const Icon(Icons.refresh, size: 18),
                ),
            ],
          ),
        ),
        if (_busy) const LinearProgressIndicator(),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: SelectableText(
              error,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ),
        Expanded(
          child: widget.tasks.isEmpty
              ? const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(
                    child: Text('暂无后台任务。可在此提交当前项目的一次性任务，或输入任务 ID 查询状态。'),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                  itemCount: widget.tasks.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 12),
                  itemBuilder: (context, index) {
                    final task = widget.tasks[index];
                    final output = [
                      if ((task.stdout ?? '').isNotEmpty) task.stdout!,
                      if ((task.stderr ?? '').isNotEmpty) task.stderr!,
                    ].join('\n');
                    return SectionCard(
                      title: task.serviceName == null
                          ? task.taskId
                          : '${task.serviceName} · ${task.taskId}',
                      actions: [
                        IconButton(
                          tooltip: '刷新任务状态',
                          onPressed: _busy
                              ? null
                              : () => _refreshOne(task.taskId),
                          icon: const Icon(Icons.refresh, size: 18),
                        ),
                        if (!task.isTerminal)
                          TextButton(
                            style: TextButton.styleFrom(
                              foregroundColor: GcmColors.destructive(context),
                            ),
                            onPressed: _busy
                                ? null
                                : () => _cancelOne(task.taskId),
                            child: const Text('取消任务'),
                          ),
                      ],
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          KeyValueRow(
                            label: '任务 ID',
                            value: task.taskId,
                            mono: true,
                            copyable: true,
                          ),
                          KeyValueRow(
                            label: '状态',
                            value: task.stopStatus == null
                                ? task.state
                                : '${task.state} (${task.stopStatus})',
                            valueWidget: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                StateDot(
                                  state: task.state == 'failed'
                                      ? 'failed'
                                      : task.state == 'exited'
                                      ? (task.exitCode == 0
                                            ? 'stopped'
                                            : 'failed')
                                      : task.state == 'running'
                                      ? 'running'
                                      : 'starting',
                                  size: 8,
                                ),
                                const SizedBox(width: 6),
                                Flexible(
                                  child: Text(
                                    task.exitCode == null
                                        ? task.state
                                        : '${task.state} · exit ${task.exitCode}',
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (task.createdAt case final rawTime?)
                            if (DateTime.tryParse(rawTime) case final created?)
                              KeyValueRow(
                                label: '创建时间',
                                value: formatDateTime(created.toLocal()),
                              ),
                          if (task.containerId case final cid?)
                            KeyValueRow(
                              label: '容器 ID',
                              value: cid,
                              valueWidget: CopyValue(value: cid),
                            ),
                          if (task.resourceWarning case final warning?)
                            Text(
                              warning,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: GcmColors.stateColorOf(
                                  context,
                                  'warning',
                                ),
                              ),
                            ),
                          if (task.error case final error?)
                            Text(
                              error,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: GcmColors.stateFailed(context),
                              ),
                            ),
                          if (output.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Container(
                              constraints: const BoxConstraints(maxHeight: 160),
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: theme.colorScheme.surfaceContainerLow,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: SingleChildScrollView(
                                child: SelectableText(
                                  output,
                                  style: monoTextStyle(context),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

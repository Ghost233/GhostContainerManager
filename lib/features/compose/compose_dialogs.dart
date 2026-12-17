library;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/compose_project_input.dart';
import '../../services/compose_service.dart';
import '../../services/container_service.dart';
import '../../services/errors.dart';
import '../../ui/colors.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart' hide formatBytes;

String composeErrorText(Object error) =>
    error is GcmException ? [error.message, ?error.hint].join('\n') : '$error';

/// Splits a command line into argv tokens without invoking a shell.
/// Returns `null` when a single or double quote is left unclosed.
List<String>? parseComposeCommandArgs(String input) {
  final args = <String>[];
  final current = StringBuffer();
  var hasToken = false;
  var inSingle = false;
  var inDouble = false;
  var escaping = false;

  for (var i = 0; i < input.length; i++) {
    final char = input[i];
    if (escaping) {
      current.write(char);
      hasToken = true;
      escaping = false;
      continue;
    }
    if (char == r'\' && !inSingle) {
      escaping = true;
      hasToken = true;
      continue;
    }
    if (char == "'" && !inDouble) {
      inSingle = !inSingle;
      hasToken = true;
      continue;
    }
    if (char == '"' && !inSingle) {
      inDouble = !inDouble;
      hasToken = true;
      continue;
    }
    if (!inSingle && !inDouble && RegExp(r'\s').hasMatch(char)) {
      if (hasToken) {
        args.add(current.toString());
        current.clear();
        hasToken = false;
      }
      continue;
    }
    current.write(char);
    hasToken = true;
  }
  if (inSingle || inDouble || escaping) return null;
  if (hasToken) args.add(current.toString());
  return args;
}

List<String> _splitLines(String raw) => raw
    .split('\n')
    .map((line) => line.trim())
    .where((line) => line.isNotEmpty)
    .toList();

List<String> _splitCommaOrLine(String raw) => raw
    .split(RegExp(r'[\n,]'))
    .map((item) => item.trim())
    .where((item) => item.isNotEmpty)
    .toList();

String formatComposeValidationSummary(Map<String, Object?> result) {
  final services = result['services'];
  if (services is! List || services.isEmpty) {
    return '配置校验通过。';
  }
  final lines = <String>['配置校验通过（${services.length} 个服务）：'];
  for (final entry in services) {
    if (entry is! Map) continue;
    final flags = <String>[
      if (entry['readOnlyRoot'] == true) '只读根文件系统',
      if (entry['networkDisabled'] == true) '无网络',
      if (entry['neverPull'] == true) '禁止拉取',
      '绑定挂载 ro:${entry['readOnlyBindCount'] ?? 0} rw:${entry['writableBindCount'] ?? 0}',
    ];
    lines.add('• ${entry['service']}: ${flags.join(' · ')}');
  }
  return lines.join('\n');
}

/// Generic confirmation dialog with `取消` focused by default.
Future<bool> showComposeActionConfirmDialog(
  BuildContext context, {
  required String title,
  required String message,
  required String confirmLabel,
  bool destructive = false,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      scrollable: true,
      constraints: const BoxConstraints(maxWidth: 480),
      title: Text(title),
      content: Text(message),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          style: destructive
              ? FilledButton.styleFrom(
                  backgroundColor: GcmColors.destructive(dialogContext),
                  foregroundColor: Theme.of(dialogContext).colorScheme.onError,
                )
              : null,
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  return confirmed == true;
}

/// Confirmation dialog for `compose down` with `取消` focused by default.
Future<({bool removeOrphans, bool removeVolumes})?>
showComposeDownConfirmDialog(
  BuildContext context, {
  required ComposeBrowseProject project,
}) => showDialog<({bool removeOrphans, bool removeVolumes})>(
  context: context,
  builder: (_) => _ComposeDownConfirmDialog(project: project),
);

/// Confirmation dialog for `compose build` with `取消` focused by default.
Future<({bool noCache, bool pull})?> showComposeBuildConfirmDialog(
  BuildContext context, {
  required String title,
  required String message,
}) => showDialog<({bool noCache, bool pull})>(
  context: context,
  builder: (_) => _ComposeBuildConfirmDialog(title: title, message: message),
);

/// Confirmation dialog for `compose pull` with `取消` focused by default.
Future<({String? policy, bool ignorePullFailures})?>
showComposePullConfirmDialog(
  BuildContext context, {
  required String title,
  required String message,
}) => showDialog<({String? policy, bool ignorePullFailures})>(
  context: context,
  builder: (_) => _ComposePullConfirmDialog(title: title, message: message),
);

class _ComposeDownConfirmDialog extends StatefulWidget {
  const _ComposeDownConfirmDialog({required this.project});

  final ComposeBrowseProject project;

  @override
  State<_ComposeDownConfirmDialog> createState() =>
      _ComposeDownConfirmDialogState();
}

class _ComposeDownConfirmDialogState extends State<_ComposeDownConfirmDialog> {
  bool _removeOrphans = false;
  bool _removeVolumes = false;

  @override
  Widget build(BuildContext context) {
    final project = widget.project;
    final theme = Theme.of(context);
    final canRemoveVolumes = project.source != null;
    final serviceNames = project.services
        .map((s) => s.serviceName.isEmpty ? s.containerId : s.serviceName)
        .toSet()
        .toList();
    return AlertDialog(
      scrollable: true,
      constraints: const BoxConstraints(maxWidth: 480),
      title: Text('停止并移除 ${project.name}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('确认对 Compose 项目「${project.name}」执行 down？'),
          if (serviceNames.length > 1) ...[
            const SizedBox(height: 8),
            Text(
              '该操作将同时停止并移除 ${serviceNames.length} 个服务：'
              '${serviceNames.join('、')}',
            ),
          ] else if (serviceNames.length == 1) ...[
            const SizedBox(height: 8),
            Text('受影响服务：${serviceNames.single}'),
          ],
          if (project.managedDirectory == null) ...[
            const SizedBox(height: 8),
            Text(
              '警告：当前项目未关联已核实的管理目录，无法核实同名项目的全部网络归属，执行 down 可能影响同名项目的共享资源。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.destructive(context),
              ),
            ),
          ],
          const SizedBox(height: 8),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _removeOrphans,
            onChanged: (value) =>
                setState(() => _removeOrphans = value ?? false),
            title: const Text('同时移除孤立容器 (--remove-orphans)'),
          ),
          CheckboxListTile(
            key: const Key('compose-down-remove-volumes'),
            contentPadding: EdgeInsets.zero,
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _removeVolumes,
            onChanged: canRemoveVolumes
                ? (value) => setState(() => _removeVolumes = value ?? false)
                : null,
            title: const Text('同时删除关联命名卷 (-v / --volumes)'),
            subtitle: Text(
              canRemoveVolumes
                  ? '将永久删除关联命名卷数据'
                  : '未核实 compose 配置文件，无法执行 -v（将永久删除关联命名卷数据）',
              style: theme.textTheme.bodySmall?.copyWith(
                color: canRemoveVolumes
                    ? GcmColors.destructive(context)
                    : GcmColors.textSecondary(context),
              ),
            ),
          ),
          if (_removeVolumes) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: theme.colorScheme.errorContainer,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: GcmColors.destructive(context)),
              ),
              child: Text(
                '高危警告：将永久删除关联命名卷数据，操作不可撤销，请确认已备份重要数据。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onErrorContainer,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: GcmColors.destructive(context),
            foregroundColor: theme.colorScheme.onError,
          ),
          onPressed: () => Navigator.of(context).pop((
            removeOrphans: _removeOrphans,
            removeVolumes: canRemoveVolumes && _removeVolumes,
          )),
          child: const Text('确认执行 down'),
        ),
      ],
    );
  }
}

class _ComposeBuildConfirmDialog extends StatefulWidget {
  const _ComposeBuildConfirmDialog({
    required this.title,
    required this.message,
  });

  final String title;
  final String message;

  @override
  State<_ComposeBuildConfirmDialog> createState() =>
      _ComposeBuildConfirmDialogState();
}

class _ComposeBuildConfirmDialogState
    extends State<_ComposeBuildConfirmDialog> {
  bool _noCache = false;
  bool _pull = false;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      constraints: const BoxConstraints(maxWidth: 480),
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.message),
          const SizedBox(height: 8),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _noCache,
            onChanged: (value) => setState(() => _noCache = value ?? false),
            title: const Text('不使用缓存 (--no-cache)'),
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _pull,
            onChanged: (value) => setState(() => _pull = value ?? false),
            title: const Text('构建前尝试拉取最新基础镜像 (--pull)'),
          ),
        ],
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () =>
              Navigator.of(context).pop((noCache: _noCache, pull: _pull)),
          child: const Text('确认构建'),
        ),
      ],
    );
  }
}

class _ComposePullConfirmDialog extends StatefulWidget {
  const _ComposePullConfirmDialog({required this.title, required this.message});

  final String title;
  final String message;

  @override
  State<_ComposePullConfirmDialog> createState() =>
      _ComposePullConfirmDialogState();
}

class _ComposePullConfirmDialogState extends State<_ComposePullConfirmDialog> {
  String? _policy;
  bool _ignorePullFailures = false;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      constraints: const BoxConstraints(maxWidth: 480),
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.message),
          const SizedBox(height: 10),
          DropdownButtonFormField<String?>(
            initialValue: _policy,
            decoration: const InputDecoration(labelText: '拉取策略 (--policy)'),
            items: const [
              DropdownMenuItem(value: null, child: Text('默认')),
              DropdownMenuItem(value: 'missing', child: Text('missing')),
              DropdownMenuItem(value: 'always', child: Text('always')),
            ],
            onChanged: (value) => setState(() => _policy = value),
          ),
          const SizedBox(height: 6),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _ignorePullFailures,
            onChanged: (value) =>
                setState(() => _ignorePullFailures = value ?? false),
            title: const Text('忽略可拉取失败 (--ignore-pull-failures)'),
          ),
        ],
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context)
              .pop((policy: _policy, ignorePullFailures: _ignorePullFailures)),
          child: const Text('确认拉取'),
        ),
      ],
    );
  }
}

/// Captured submission payload from [ComposeUpOptionsDialog].
class ComposeUpRequest {
  const ComposeUpRequest({
    required this.input,
    required this.path,
    required this.services,
    required this.noDeps,
    required this.wait,
    required this.build,
    required this.noBuild,
    required this.dryRun,
    required this.forceRecreate,
    required this.pull,
    required this.protectRollout,
  });

  final ComposeProjectInput input;
  final String? path;
  final List<String> services;
  final bool noDeps;
  final bool wait;
  final bool build;
  final bool noBuild;
  final bool dryRun;
  final bool forceRecreate;
  final String? pull;
  final bool protectRollout;
}

/// Modal dialog configuring multi-file `compose up` options and config checks.
class ComposeUpOptionsDialog extends StatefulWidget {
  const ComposeUpOptionsDialog({
    super.key,
    required this.service,
    required this.onSubmit,
    this.initialProject,
  });

  final ComposeService service;
  final Future<GcmException?> Function(ComposeUpRequest request) onSubmit;
  final ComposeBrowseProject? initialProject;

  @override
  State<ComposeUpOptionsDialog> createState() => _ComposeUpOptionsDialogState();
}

class _ComposeUpOptionsDialogState extends State<ComposeUpOptionsDialog> {
  final _form = GlobalKey<FormState>();
  late final TextEditingController _files;
  late final TextEditingController _envFiles;
  late final TextEditingController _profiles;
  late final TextEditingController _projectName;
  late final TextEditingController _directory;
  final _services = TextEditingController();
  bool _dryRun = false;
  bool _noDeps = false;
  bool _wait = false;
  bool _build = false;
  bool _noBuild = false;
  bool _forceRecreate = false;
  bool _protectRollout = false;
  String? _pull;
  bool _busy = false;
  bool _validating = false;
  String? _validationText;
  String? _error;

  @override
  void initState() {
    super.initState();
    final project = widget.initialProject;
    final source = project?.source;
    final initialFiles = source != null
        ? source.files
        : (project?.configFiles ?? '')
              .split(',')
              .map((s) => s.trim())
              .where((s) => s.startsWith('/'))
              .toList();
    _files = TextEditingController(text: initialFiles.join('\n'));
    _envFiles = TextEditingController(
      text: (source?.envFiles ?? []).join('\n'),
    );
    _profiles = TextEditingController(
      text: (source?.profiles ?? []).join(', '),
    );
    _projectName = TextEditingController(
      text: source?.projectName ?? project?.name ?? '',
    );
    _directory = TextEditingController(text: project?.managedDirectory ?? '');
  }

  @override
  void dispose() {
    _files.dispose();
    _envFiles.dispose();
    _profiles.dispose();
    _projectName.dispose();
    _directory.dispose();
    _services.dispose();
    super.dispose();
  }

  void _appendPaths(TextEditingController controller, List<String> paths) {
    if (paths.isEmpty) return;
    final existing = _splitLines(controller.text);
    for (final path in paths) {
      if (!existing.contains(path)) existing.add(path);
    }
    setState(() => controller.text = existing.join('\n'));
  }

  Future<void> _pickComposeFiles() async {
    try {
      final selected = await openFiles(
        acceptedTypeGroups: const [
          XTypeGroup(label: 'Compose', extensions: ['yaml', 'yml', 'json']),
        ],
      );
      if (mounted) {
        _appendPaths(_files, selected.map((file) => file.path).toList());
      }
    } on Object {
      // File picker is unavailable in headless widget tests.
    }
  }

  Future<void> _pickEnvFiles() async {
    try {
      final selected = await openFiles();
      if (mounted) {
        _appendPaths(_envFiles, selected.map((file) => file.path).toList());
      }
    } on Object {
      // File picker is unavailable in headless widget tests.
    }
  }

  Future<void> _pickDirectory() async {
    try {
      final path = await getDirectoryPath();
      if (mounted && path != null && path.isNotEmpty) {
        setState(() => _directory.text = path);
      }
    } on Object {
      // File picker is unavailable in headless widget tests.
    }
  }

  Future<void> _validate() async {
    final files = _splitLines(_files.text);
    if (files.isEmpty || !files.first.startsWith('/')) {
      setState(() {
        _error = '请先填写至少一个 compose 文件的绝对路径。';
        _validationText = null;
      });
      return;
    }
    setState(() {
      _validating = true;
      _error = null;
      _validationText = null;
    });
    try {
      final result = await widget.service.validateConfig(
        files.first,
        summary: true,
      );
      if (!mounted) return;
      setState(() => _validationText = formatComposeValidationSummary(result));
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = composeErrorText(error));
    } finally {
      if (mounted) setState(() => _validating = false);
    }
  }

  Future<void> _submit() async {
    if (_busy || _validating || !_form.currentState!.validate()) return;
    final files = _splitLines(_files.text);
    final envFiles = _splitLines(_envFiles.text);
    final profiles = _splitCommaOrLine(_profiles.text);
    final projectName = _projectName.text.trim();
    final directory = _directory.text.trim();
    final services = _splitCommaOrLine(_services.text);
    if (_protectRollout && services.length != 1) {
      setState(() => _error = '受保护的单服务换版必须且只能指定一个服务名。');
      return;
    }
    final ComposeProjectInput input;
    try {
      input = ComposeProjectInput(
        files: files,
        envFiles: envFiles,
        profiles: profiles,
        projectName: projectName.isEmpty ? null : projectName,
      );
    } catch (error) {
      setState(() => _error = composeErrorText(error));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final failure = await widget.onSubmit(
      ComposeUpRequest(
        input: input,
        path: _dryRun && directory.isEmpty ? null : directory,
        services: services,
        noDeps: _noDeps,
        wait: _wait,
        build: _build,
        noBuild: _noBuild,
        dryRun: _dryRun,
        forceRecreate: _forceRecreate,
        pull: _protectRollout ? 'never' : _pull,
        protectRollout: _protectRollout,
      ),
    );
    if (!mounted) return;
    if (failure != null) {
      setState(() {
        _busy = false;
        _error = composeErrorText(failure);
      });
      return;
    }
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final disabled = _busy || _validating;
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        constraints: const BoxConstraints(maxWidth: 520),
        insetPadding: const EdgeInsets.all(24),
        scrollable: true,
        title: const Text('启动 Compose'),
        content: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextFormField(
                controller: _files,
                enabled: !disabled,
                style: monoTextStyle(context),
                minLines: 2,
                maxLines: 4,
                decoration: const InputDecoration(
                  labelText: 'compose 文件绝对路径',
                  hintText: '/Users/you/app/compose.yaml',
                  helperText: '支持多文件，每行一个绝对路径',
                  errorMaxLines: 2,
                ),
                validator: (value) {
                  final list = _splitLines(value ?? '');
                  if (list.isEmpty) return '请填写至少一个 compose 文件';
                  if (list.any((path) => !path.startsWith('/'))) {
                    return '所有 compose 文件路径必须为绝对路径';
                  }
                  return null;
                },
              ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: disabled ? null : _pickComposeFiles,
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('添加 compose 文件'),
                ),
              ),
              const SizedBox(height: 8),
              TextFormField(
                controller: _envFiles,
                enabled: !disabled,
                style: monoTextStyle(context),
                minLines: 1,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'env 文件绝对路径（可选）',
                  helperText: '每行一个 --env-file 绝对路径',
                  errorMaxLines: 2,
                ),
                validator: (value) {
                  final list = _splitLines(value ?? '');
                  if (list.any((path) => !path.startsWith('/'))) {
                    return '所有 env 文件路径必须为绝对路径';
                  }
                  return null;
                },
              ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: disabled ? null : _pickEnvFiles,
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('添加 env 文件'),
                ),
              ),
              const SizedBox(height: 8),
              TextFormField(
                controller: _profiles,
                enabled: !disabled,
                decoration: const InputDecoration(
                  labelText: 'Profiles（可选）',
                  hintText: 'dev, debug',
                  helperText: '多个 profile 用逗号或换行分隔',
                ),
              ),
              const SizedBox(height: 8),
              TextFormField(
                controller: _projectName,
                enabled: !disabled,
                decoration: const InputDecoration(
                  labelText: '项目名（可选；缺省取文件 name 或目录名）',
                ),
              ),
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextFormField(
                      controller: _directory,
                      enabled: !disabled,
                      style: monoTextStyle(context),
                      decoration: const InputDecoration(
                        labelText: '管理目录绝对路径（非 dry-run 必填）',
                        errorMaxLines: 2,
                      ),
                      validator: (value) {
                        final path = (value ?? '').trim();
                        if (!_dryRun && path.isEmpty) return '执行 up 须填写管理目录';
                        if (path.isNotEmpty && !path.startsWith('/')) {
                          return '管理目录必须为绝对路径';
                        }
                        return null;
                      },
                    ),
                  ),
                  IconButton(
                    tooltip: '选择管理目录',
                    onPressed: disabled ? null : _pickDirectory,
                    icon: const Icon(Icons.folder_open, size: 18),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextFormField(
                controller: _services,
                enabled: !disabled,
                decoration: const InputDecoration(
                  labelText: '指定服务（可选，留空启动全部）',
                  hintText: 'web, api',
                ),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<String?>(
                initialValue: _protectRollout ? 'never' : _pull,
                decoration: const InputDecoration(labelText: '镜像拉取策略 (--pull)'),
                items: const [
                  DropdownMenuItem(value: null, child: Text('默认')),
                  DropdownMenuItem(value: 'missing', child: Text('missing')),
                  DropdownMenuItem(value: 'always', child: Text('always')),
                  DropdownMenuItem(value: 'never', child: Text('never')),
                ],
                onChanged: disabled || _protectRollout
                    ? null
                    : (value) => setState(() => _pull = value),
              ),
              const SizedBox(height: 8),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                value: _dryRun,
                onChanged: disabled || _protectRollout
                    ? null
                    : (value) => setState(() => _dryRun = value ?? false),
                title: const Text('dry-run（只打印计划，不改动资源）'),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                value: _wait || _protectRollout,
                onChanged: disabled || _protectRollout
                    ? null
                    : (value) => setState(() => _wait = value ?? false),
                title: const Text('等待服务就绪 (--wait)'),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                value: _noDeps || _protectRollout,
                onChanged: disabled || _protectRollout
                    ? null
                    : (value) => setState(() => _noDeps = value ?? false),
                title: const Text('不启动依赖 (--no-deps)'),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                value: _build,
                onChanged: disabled || _protectRollout
                    ? null
                    : (value) => setState(() {
                        _build = value ?? false;
                        if (_build) _noBuild = false;
                      }),
                title: const Text('启动前构建 (--build)'),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                value: _noBuild || _protectRollout,
                onChanged: disabled || _protectRollout
                    ? null
                    : (value) => setState(() {
                        _noBuild = value ?? false;
                        if (_noBuild) _build = false;
                      }),
                title: const Text('跳过构建 (--no-build)'),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                value: _forceRecreate,
                onChanged: disabled || _protectRollout
                    ? null
                    : (value) =>
                          setState(() => _forceRecreate = value ?? false),
                title: const Text('强制重建 (--force-recreate)'),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                value: _protectRollout,
                onChanged: disabled || _dryRun
                    ? null
                    : (value) => setState(() {
                        _protectRollout = value;
                        if (value) {
                          _build = false;
                          _forceRecreate = false;
                        }
                      }),
                title: const Text('受保护的单服务换版'),
              ),
              if (_validating || _busy) ...[
                const SizedBox(height: 8),
                const LinearProgressIndicator(),
              ],
              if (_validationText case final summary?) ...[
                const SizedBox(height: 8),
                SelectableText(
                  summary,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: GcmColors.stateColorOf(context, 'running'),
                  ),
                ),
              ],
              if (_error case final error?) ...[
                const SizedBox(height: 8),
                SelectableText(
                  error,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: disabled ? null : () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          OutlinedButton(
            onPressed: disabled ? null : _validate,
            child: const Text('校验配置'),
          ),
          FilledButton(
            onPressed: disabled ? null : _submit,
            child: _busy
                ? const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      GcmInlineSpinner(),
                      SizedBox(width: 8),
                      Text('执行中…'),
                    ],
                  )
                : Text(
                    _protectRollout
                        ? '换版'
                        : _dryRun
                        ? '执行 dry-run'
                        : 'up',
                  ),
          ),
        ],
      ),
    );
  }
}

/// Dialog executing a non-TTY argv command inside a Compose service.
class ComposeExecDialog extends StatefulWidget {
  const ComposeExecDialog({
    super.key,
    required this.service,
    required this.source,
    required this.directory,
    required this.serviceName,
  });

  final ComposeService service;
  final ComposeProjectInput source;
  final String directory;
  final String serviceName;

  @override
  State<ComposeExecDialog> createState() => _ComposeExecDialogState();
}

class _ComposeExecDialogState extends State<ComposeExecDialog> {
  final _command = TextEditingController();
  final _index = TextEditingController();
  bool _running = false;
  String? _error;
  ContainerExecResult? _result;

  @override
  void dispose() {
    _command.dispose();
    _index.dispose();
    super.dispose();
  }

  Future<void> _execute() async {
    if (_running) return;
    final args = parseComposeCommandArgs(_command.text.trim());
    if (args == null) {
      setState(() => _error = '命令中存在未闭合的引号或转义符。');
      return;
    }
    if (args.isEmpty) {
      setState(() => _error = '请输入要执行的命令。');
      return;
    }
    final rawIndex = _index.text.trim();
    int? index;
    if (rawIndex.isNotEmpty) {
      index = int.tryParse(rawIndex);
      if (index == null || index < 1) {
        setState(() => _error = '副本序号须为正整数。');
        return;
      }
    }
    setState(() {
      _running = true;
      _error = null;
    });
    try {
      final result = await widget.service.execService(
        widget.source,
        path: widget.directory,
        service: widget.serviceName,
        command: args,
        index: index,
      );
      if (!mounted) return;
      setState(() {
        _result = result;
        _running = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = composeErrorText(error);
        _running = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final result = _result;
    final combined = result == null
        ? ''
        : [
            if (result.stdout.isNotEmpty) result.stdout,
            if (result.stderr.isNotEmpty) result.stderr,
          ].join('\n');
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 520),
      insetPadding: const EdgeInsets.all(24),
      scrollable: true,
      title: Text('执行命令 · ${widget.serviceName}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _command,
            enabled: !_running,
            autofocus: true,
            style: monoTextStyle(context),
            decoration: const InputDecoration(
              labelText: '命令参数',
              hintText: 'env 或 sh -c "echo ok"',
              helperText: '非 TTY argv 直接执行，支持单双引号',
            ),
            onSubmitted: (_) => _execute(),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _index,
            enabled: !_running,
            keyboardType: TextInputType.number,
            style: monoTextStyle(context),
            decoration: const InputDecoration(
              labelText: '副本序号 --index（可选）',
              hintText: '1',
            ),
          ),
          if (_running) ...[
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
          ],
          if (_error case final error?) ...[
            const SizedBox(height: 8),
            SelectableText(
              error,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ],
          if (result != null) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Text(
                  'exit ${result.exitCode}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: result.exitCode == 0
                        ? GcmColors.stateColorOf(context, 'running')
                        : GcmColors.stateFailed(context),
                  ),
                ),
                if (result.stdoutTruncated || result.stderrTruncated) ...[
                  const SizedBox(width: 8),
                  Text(
                    '（输出已截断）',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ],
                const Spacer(),
                IconButton(
                  tooltip: '复制输出',
                  onPressed: combined.isEmpty
                      ? null
                      : () => Clipboard.setData(ClipboardData(text: combined)),
                  icon: const Icon(Icons.copy, size: 16),
                ),
              ],
            ),
            Container(
              constraints: const BoxConstraints(maxHeight: 240),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(6),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  combined.isEmpty ? '（无输出）' : combined,
                  style: monoTextStyle(context),
                ),
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _running ? null : () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
        FilledButton(
          onPressed: _running ? null : _execute,
          child: const Text('执行'),
        ),
      ],
    );
  }
}

/// Submission payload for a one-off background `compose run` task.
class ComposeTaskSubmission {
  const ComposeTaskSubmission({
    required this.service,
    required this.command,
    required this.entrypoint,
    required this.noDeps,
    required this.rm,
  });

  final String service;
  final List<String> command;
  final String? entrypoint;
  final bool noDeps;
  final bool rm;
}

/// Dialog submitting a background `compose run` task via `submitTask`.
class ComposeSubmitTaskDialog extends StatefulWidget {
  const ComposeSubmitTaskDialog({super.key, required this.services});

  final List<String> services;

  @override
  State<ComposeSubmitTaskDialog> createState() =>
      _ComposeSubmitTaskDialogState();
}

class _ComposeSubmitTaskDialogState extends State<ComposeSubmitTaskDialog> {
  late final _service = TextEditingController(
    text: widget.services.firstOrNull ?? '',
  );
  final _command = TextEditingController();
  final _entrypoint = TextEditingController();
  bool _noDeps = false;
  bool _rm = true;
  String? _error;

  @override
  void dispose() {
    _service.dispose();
    _command.dispose();
    _entrypoint.dispose();
    super.dispose();
  }

  void _submit() {
    final service = _service.text.trim();
    if (service.isEmpty) {
      setState(() => _error = '请输入服务名。');
      return;
    }
    final args = parseComposeCommandArgs(_command.text.trim());
    if (args == null) {
      setState(() => _error = '命令中存在未闭合的引号或转义符。');
      return;
    }
    final entrypoint = _entrypoint.text.trim();
    Navigator.of(context).pop(
      ComposeTaskSubmission(
        service: service,
        command: args,
        entrypoint: entrypoint.isEmpty ? null : entrypoint,
        noDeps: _noDeps,
        rm: _rm,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 480),
      insetPadding: const EdgeInsets.all(24),
      scrollable: true,
      title: const Text('新建后台任务'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.services.isNotEmpty)
            DropdownButtonFormField<String>(
              initialValue: widget.services.contains(_service.text)
                  ? _service.text
                  : widget.services.first,
              decoration: const InputDecoration(labelText: '服务'),
              items: [
                for (final name in widget.services)
                  DropdownMenuItem(value: name, child: Text(name)),
              ],
              onChanged: (value) {
                if (value != null) _service.text = value;
              },
            )
          else
            TextField(
              controller: _service,
              decoration: const InputDecoration(labelText: '服务名'),
            ),
          const SizedBox(height: 8),
          TextField(
            controller: _command,
            style: monoTextStyle(context),
            decoration: const InputDecoration(
              labelText: '命令参数（可选）',
              hintText: 'pytest -q',
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _entrypoint,
            style: monoTextStyle(context),
            decoration: const InputDecoration(labelText: 'Entrypoint（可选）'),
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _noDeps,
            onChanged: (value) => setState(() => _noDeps = value ?? false),
            title: const Text('不启动依赖 (--no-deps)'),
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _rm,
            onChanged: (value) => setState(() => _rm = value ?? true),
            title: const Text('结束后清理临时容器'),
          ),
          if (_error case final error?) ...[
            const SizedBox(height: 8),
            Text(error, style: TextStyle(color: theme.colorScheme.error)),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('提交任务')),
      ],
    );
  }
}

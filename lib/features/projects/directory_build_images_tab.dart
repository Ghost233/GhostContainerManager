/// 管理目录「构建/镜像」标签页：内嵌项目初始化、构建、推送本地 registry、
/// 镜像列表与跨会话失败构建日志查看（收口旧 ProjectsPage 能力）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/errors.dart';
import '../../services/image_deletion_audit.dart';
import '../../services/image_service.dart';
import '../../services/project_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart';
import 'project_detail.dart' show BuildLogState;
import 'project_dialogs.dart';

/// 面向单个已核实管理目录的「构建/镜像」工作区。
class DirectoryBuildImagesTab extends StatefulWidget {
  const DirectoryBuildImagesTab({
    super.key,
    required this.path,
    required this.service,
    required this.hasProjectConfig,
    required this.hasDockerfile,
    required this.onProjectInitialized,
    this.imageService,
    this.onChanged,
  });

  final String path;
  final ProjectService service;
  final ImageService? imageService;
  final bool hasProjectConfig;
  final bool hasDockerfile;
  final VoidCallback onProjectInitialized;
  final VoidCallback? onChanged;

  @override
  State<DirectoryBuildImagesTab> createState() =>
      _DirectoryBuildImagesTabState();
}

class _DirectoryBuildImagesTabState extends State<DirectoryBuildImagesTab> {
  final TextEditingController _prefixController = TextEditingController();
  final ScrollController _logScrollController = ScrollController();

  ProjectDetails? _details;
  Object? _error;
  bool _loading = false;
  bool _initializing = false;
  final Set<String> _busyImages = {};

  static const int _maxLogLines = 5000;

  BuildLogState _logState = BuildLogState.closed;
  bool _logVisible = false;
  bool _buildRunning = false;
  String _logTitle = '';
  final List<String> _logLines = [];
  String? _lastFailureLogPath;
  bool _followLog = true;
  int _buildSequence = 0;

  void _appendLogLine(String line) {
    _logLines.add(line);
    if (_logLines.length > _maxLogLines) {
      _logLines.removeRange(0, _logLines.length - _maxLogLines);
    }
  }

  @override
  void initState() {
    super.initState();
    _prefixController.text = _defaultPrefix(widget.path);
    if (widget.hasProjectConfig) {
      _loading = true;
      unawaited(_refresh(initial: true));
    }
  }

  @override
  void didUpdateWidget(covariant DirectoryBuildImagesTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) {
      _buildSequence++;
      _prefixController.text = _defaultPrefix(widget.path);
      _details = null;
      _error = null;
      _lastFailureLogPath = null;
      _buildRunning = false;
      _logVisible = false;
      _logState = BuildLogState.closed;
      _logLines.clear();
      if (widget.hasProjectConfig) {
        unawaited(_refresh());
      }
    } else if (!oldWidget.hasProjectConfig && widget.hasProjectConfig) {
      unawaited(_refresh());
    }
  }

  @override
  void dispose() {
    _prefixController.dispose();
    _logScrollController.dispose();
    super.dispose();
  }

  static String _defaultPrefix(String path) {
    final trimmed = path.replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return 'project';
    final name = trimmed.split('/').last.toLowerCase();
    final sanitized = name.replaceAll(RegExp(r'[^a-z0-9_-]'), '-');
    return sanitized.isEmpty ? 'project' : sanitized;
  }

  Future<void> _refresh({bool initial = false}) async {
    if (!initial) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final details = await widget.service.getProject(path: widget.path);
      if (!mounted) return;
      setState(() {
        _details = details;
        _loading = false;
        _error = null;
      });
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = error;
        });
      }
    }
  }

  Future<void> _initProject() async {
    if (_initializing) return;
    final prefix = _prefixController.text.trim();
    setState(() => _initializing = true);
    try {
      final result = await widget.service.initProject(
        path: widget.path,
        prefix: prefix.isEmpty ? null : prefix,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('已初始化 ghostcontainer.toml（${result.prefix}）')),
        );
      widget.onProjectInitialized();
      widget.onChanged?.call();
      await _refresh();
    } on Object catch (error) {
      if (mounted) _showError('初始化项目失败：$error');
    } finally {
      if (mounted) setState(() => _initializing = false);
    }
  }

  String _nextBuildName(ProjectDetails details) {
    var max = 0;
    final pattern = RegExp(
      '^${RegExp.escape(details.project)}-go(\\d+):latest\$',
    );
    for (final image in details.images) {
      final match = pattern.firstMatch(image.reference);
      if (match != null) {
        final n = int.tryParse(match.group(1)!) ?? 0;
        if (n > max) max = n;
      }
    }
    return 'go${max + 1}';
  }

  String _imageName(ProjectDetails details, String reference) {
    final prefix = '${details.project}-';
    const suffix = ':latest';
    var name = reference;
    if (name.startsWith(prefix)) name = name.substring(prefix.length);
    if (name.endsWith(suffix)) {
      name = name.substring(0, name.length - suffix.length);
    }
    return name;
  }

  void _scrollLogToBottom() {
    if (!mounted || !_followLog) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_logScrollController.hasClients || !_followLog) return;
      final target = _logScrollController.position.maxScrollExtent;
      if (MediaQuery.disableAnimationsOf(context)) {
        _logScrollController.jumpTo(target);
      } else {
        unawaited(
          _logScrollController.animateTo(
            target,
            duration: GcmMotion.scrollFollowDuration,
            curve: GcmMotion.scrollFollowCurve,
          ),
        );
      }
    });
  }

  Future<void> _promptAndBuild(ProjectDetails details) async {
    if (_buildRunning) return;
    final chosen = await showDialog<String>(
      context: context,
      builder: (_) => _BuildImageNameDialog(
        project: details.project,
        initialName: _nextBuildName(details),
      ),
    );
    if (!mounted || chosen == null || chosen.isEmpty || _buildRunning) return;

    final sequence = ++_buildSequence;
    setState(() {
      _buildRunning = true;
      _logVisible = true;
      _followLog = true;
      _logState = BuildLogState.running;
      _logTitle = '构建 ${details.project}-$chosen:latest';
      _logLines.clear();
    });
    try {
      final result = await widget.service.buildProject(
        path: widget.path,
        name: chosen,
        onProgress: (line) {
          if (!mounted || sequence != _buildSequence) return;
          setState(() => _appendLogLine(line));
          _scrollLogToBottom();
        },
      );
      if (!mounted || sequence != _buildSequence) return;
      setState(() {
        _buildRunning = false;
        _logState = result.exitCode == 0
            ? BuildLogState.success
            : BuildLogState.failed;
        if (result.failureLogPath != null) {
          _lastFailureLogPath = result.failureLogPath;
        }
      });
      widget.onChanged?.call();
      unawaited(_refresh());
    } on Object catch (error) {
      if (!mounted || sequence != _buildSequence) return;
      setState(() {
        _buildRunning = false;
        _logState = BuildLogState.failed;
        _appendLogLine('$error');
      });
      _scrollLogToBottom();
    }
  }

  Future<void> _confirmAndPush(ProjectDetails details, String name) async {
    if (_buildRunning) return;
    final target = '$localRegistryPrefix/${details.project}-$name:latest';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('推送到本地 registry'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('目标：$target', style: monoTextStyle(context)),
              const SizedBox(height: 8),
              Text(
                '推送后本地副本仍会保留。若后续删除本地副本，恢复镜像将依赖本地 registry 容器与数据卷存活（循环依赖风险）。',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: GcmColors.textSecondary(context)),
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
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('推送'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || _buildRunning) return;

    final sequence = ++_buildSequence;
    setState(() {
      _buildRunning = true;
      _logVisible = true;
      _followLog = true;
      _logState = BuildLogState.running;
      _logTitle = '推送 ${details.project}-$name:latest → $localRegistryPrefix';
      _logLines.clear();
    });
    try {
      await widget.service.publishProject(
        path: widget.path,
        name: name,
        onProgress: (line) {
          if (!mounted || sequence != _buildSequence) return;
          setState(() => _appendLogLine(line));
          _scrollLogToBottom();
        },
      );
      if (!mounted || sequence != _buildSequence) return;
      setState(() {
        _buildRunning = false;
        _logState = BuildLogState.success;
      });
      widget.onChanged?.call();
      unawaited(_refresh());
    } on Object catch (error) {
      if (!mounted || sequence != _buildSequence) return;
      setState(() {
        _buildRunning = false;
        _logState = BuildLogState.failed;
        _appendLogLine('$error');
      });
      _scrollLogToBottom();
    }
  }

  Future<void> _showLastFailureLog(ProjectDetails details) async {
    if (_buildRunning) return;
    String content;
    final path = _lastFailureLogPath;
    if (path != null) {
      try {
        content = await File(path).readAsString();
      } on Object catch (error) {
        content = '读取失败日志失败：$error';
      }
    } else {
      content = '暂无失败构建日志';
      final candidates = <String>{
        for (final image in details.images)
          _imageName(details, image.reference),
        _nextBuildName(details),
        'go1',
      };
      for (final name in candidates) {
        try {
          final log = await widget.service.buildLogStore.readLatest(
            project: details.project,
            imageName: name,
          );
          if (log != null) {
            content = log;
            break;
          }
        } on Object {
          // 忽略单个日志读取失败并尝试下一个。
        }
      }
    }
    if (!mounted || _buildRunning) return;
    final lines = content.split('\n').where((line) => line.isNotEmpty).toList();
    final tail = lines.length > _maxLogLines
        ? lines.sublist(lines.length - _maxLogLines)
        : lines;
    setState(() {
      _logVisible = true;
      _followLog = true;
      _logState = BuildLogState.failed;
      _logTitle = '上次失败日志';
      _logLines
        ..clear()
        ..addAll(tail);
    });
    _scrollLogToBottom();
  }

  Future<void> _deleteLocalCopy(
    ProjectDetails details,
    ProjectImageStatus image,
  ) async {
    if (_busyImages.contains(image.reference)) return;
    final imageService = widget.imageService;
    DeleteLocalChoice? choice;
    if (imageService != null) {
      choice = await showDeleteLocalCopyDialog(
        context,
        reference: image.reference,
      );
    } else {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('归档并删除本地副本'),
          content: Text('先将 ${image.reference} 推送到本地 registry，再删除本地镜像标签。确认继续？'),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('归档并删除'),
            ),
          ],
        ),
      );
      if (confirmed == true) choice = DeleteLocalChoice.archiveAndDelete;
    }
    if (!mounted || choice == null) return;
    setState(() => _busyImages.add(image.reference));
    try {
      if (choice == DeleteLocalChoice.archiveAndDelete) {
        await widget.service.publishProject(
          path: widget.path,
          name: _imageName(details, image.reference),
          deleteLocal: true,
          expectedImageId: image.digest,
        );
      } else if (imageService != null) {
        await imageService.delete(
          image.reference,
          expectedImageId: image.digest,
          project: details.project,
          source: ImageDeletionSource.ui,
        );
      }
      widget.onChanged?.call();
      unawaited(_refresh());
    } on Object catch (error) {
      if (mounted) _showError('删除本地副本失败：$error');
    } finally {
      if (mounted) setState(() => _busyImages.remove(image.reference));
    }
  }

  void _showError(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = GcmColors.textSecondary(context);

    if (!widget.hasProjectConfig) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          SectionCard(
            title: '初始化项目配置',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  widget.hasDockerfile
                      ? '检测到 Dockerfile，但尚未创建 ghostcontainer.toml。初始化后即可在此构建、推送并查看失败构建日志。'
                      : '当前目录尚未创建 ghostcontainer.toml。初始化后可按项目前缀构建与推送镜像。',
                  style: theme.textTheme.bodySmall?.copyWith(color: secondary),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _prefixController,
                  decoration: const InputDecoration(
                    labelText: '项目前缀（prefix）',
                    hintText: '例如 myapp',
                  ),
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: FilledButton.icon(
                    onPressed: _initializing ? null : _initProject,
                    icon: const Icon(Icons.add, size: 16),
                    label: Text(_initializing ? '正在初始化…' : '初始化项目配置'),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }

    if (_loading && _details == null) {
      return const Center(child: Text('正在读取项目镜像…'));
    }

    if (_error != null && _details == null) {
      final message = _error is GcmException
          ? (_error! as GcmException).message
          : '${_error!}';
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('无法读取项目构建信息'),
              const SizedBox(height: 6),
              SelectableText(
                message,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 10),
              OutlinedButton(onPressed: _refresh, child: const Text('重试')),
            ],
          ),
        ),
      );
    }

    final details = _details!;
    final images = details.images.toList()
      ..sort(
        (a, b) => (b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0))
            .compareTo(a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0)),
      );
    final running = _buildRunning;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('项目：${details.project}', style: theme.textTheme.titleSmall),
              FilledButton.icon(
                key: const Key('directory-build-button'),
                onPressed: running ? null : () => _promptAndBuild(details),
                icon: const Icon(Icons.build, size: 16),
                label: const Text('构建新版本'),
              ),
              if (images.isNotEmpty)
                OutlinedButton.icon(
                  key: const Key('directory-push-button'),
                  onPressed: running
                      ? null
                      : () => _confirmAndPush(
                          details,
                          _imageName(details, images.first.reference),
                        ),
                  icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                  label: const Text('推送最新镜像…'),
                ),
              TextButton.icon(
                key: const Key('directory-failure-log-button'),
                onPressed: running ? null : () => _showLastFailureLog(details),
                icon: const Icon(Icons.article_outlined, size: 16),
                label: const Text('查看上次失败日志'),
              ),
              if (running && !_logVisible)
                TextButton.icon(
                  onPressed: () => setState(() => _logVisible = true),
                  icon: const Icon(Icons.terminal, size: 16),
                  label: const Text('查看构建日志'),
                ),
              IconButton(
                tooltip: '刷新项目镜像',
                onPressed: _loading ? null : _refresh,
                icon: const Icon(Icons.refresh, size: 18),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            children: [
              SectionCard(
                title: '项目镜像（${images.length}）',
                child: images.isEmpty
                    ? Text(
                        '暂无该项目镜像，点击「构建新版本」开始构建。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: secondary,
                        ),
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var i = 0; i < images.length; i++) ...[
                            if (i > 0) const Divider(height: 12),
                            _buildImageRow(
                              context,
                              details,
                              images[i],
                              running,
                            ),
                          ],
                        ],
                      ),
              ),
            ],
          ),
        ),
        if (_logVisible && _logState != BuildLogState.closed)
          _buildLogPanel(context),
      ],
    );
  }

  Widget _buildImageRow(
    BuildContext context,
    ProjectDetails details,
    ProjectImageStatus image,
    bool running,
  ) {
    final theme = Theme.of(context);
    final secondary = GcmColors.textSecondary(context);
    final busy = _busyImages.contains(image.reference);
    final name = _imageName(details, image.reference);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CopyValue(value: image.reference),
        const SizedBox(height: 4),
        Wrap(
          spacing: 12,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                StateDot(
                  state: image.inUse ? 'running' : 'stopped',
                  size: 8,
                  label: image.inUse ? '使用中' : '未使用',
                ),
                const SizedBox(width: 4),
                Text(
                  image.inUse ? '使用中' : '未使用',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: image.inUse
                        ? GcmColors.stateColorOf(context, 'running')
                        : secondary,
                  ),
                ),
              ],
            ),
            Text(
              image.pushedToRegistry ? '已推送 registry' : '仅本地',
              style: theme.textTheme.bodySmall?.copyWith(
                color: image.pushedToRegistry
                    ? theme.colorScheme.primary
                    : secondary,
              ),
            ),
            if (image.sizeBytes case final int bytes)
              Text(
                formatBytes(bytes),
                style: theme.textTheme.bodySmall?.copyWith(color: secondary),
              ),
            if (image.createdAt case final DateTime created)
              Text(
                formatDateTime(created),
                style: theme.textTheme.bodySmall?.copyWith(color: secondary),
              ),
            TextButton(
              onPressed: running || busy
                  ? null
                  : () => _confirmAndPush(details, name),
              child: const Text('推送…'),
            ),
            if (!image.inUse && image.pushedToRegistry)
              TextButton(
                onPressed: running || busy
                    ? null
                    : () => _deleteLocalCopy(details, image),
                child: const Text('删除本地副本…'),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildLogPanel(BuildContext context) {
    final theme = Theme.of(context);
    final statusText = switch (_logState) {
      BuildLogState.running => '进行中',
      BuildLogState.success => '成功',
      BuildLogState.failed => '失败',
      BuildLogState.cancelled => '已取消',
      BuildLogState.closed => '',
    };
    final statusColor = switch (_logState) {
      BuildLogState.running => theme.colorScheme.primary,
      BuildLogState.success => GcmColors.stateColorOf(context, 'ready'),
      BuildLogState.failed => GcmColors.stateColorOf(context, 'failed'),
      BuildLogState.cancelled => GcmColors.textSecondary(context),
      BuildLogState.closed => null,
    };
    return Container(
      height: 200,
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: theme.dividerColor)),
        color: theme.colorScheme.surfaceContainerLow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 8, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '$_logTitle · $statusText',
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: statusColor,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (_logLines.isNotEmpty)
                  IconButton(
                    tooltip: '复制日志',
                    icon: const Icon(Icons.copy, size: 16),
                    onPressed: () {
                      unawaited(
                        Clipboard.setData(
                          ClipboardData(text: _logLines.join('\n')),
                        ),
                      );
                    },
                  ),
                IconButton(
                  tooltip: '关闭日志',
                  icon: const Icon(Icons.close, size: 16),
                  onPressed: () => setState(() => _logVisible = false),
                ),
              ],
            ),
          ),
          Expanded(
            child: _logLines.isEmpty
                ? Center(
                    child: Text(
                      '等待构建输出…',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: GcmColors.textSecondary(context),
                      ),
                    ),
                  )
                : NotificationListener<ScrollNotification>(
                    onNotification: (notification) {
                      if (notification is ScrollUpdateNotification &&
                          notification.dragDetails != null) {
                        final metrics = notification.metrics;
                        _followLog =
                            metrics.pixels >= metrics.maxScrollExtent - 24;
                      }
                      return false;
                    },
                    child: SelectionArea(
                      child: ListView.builder(
                        controller: _logScrollController,
                        padding: const EdgeInsets.fromLTRB(16, 2, 16, 12),
                        itemCount: _logLines.length,
                        itemBuilder: (context, index) => Text(
                          _logLines[index],
                          style: monoTextStyle(context),
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _BuildImageNameDialog extends StatefulWidget {
  const _BuildImageNameDialog({
    required this.project,
    required this.initialName,
  });

  final String project;
  final String initialName;

  @override
  State<_BuildImageNameDialog> createState() => _BuildImageNameDialogState();
}

class _BuildImageNameDialogState extends State<_BuildImageNameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialName,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('构建新版本'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '将生成镜像 ${widget.project}-<名称>:latest',
              style: monoTextStyle(context),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _controller,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '镜像名称后缀',
                hintText: '例如 go1',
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
          child: const Text('开始构建'),
        ),
      ],
    );
  }
}

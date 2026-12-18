/// 挂载与数据卷页：跨容器聚合表（绑定挂载 / tmpfs）与 Docker 命名卷管理。
library;

// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../app/placeholders.dart';
import '../../app/refresh_scope.dart';
import '../../app/section_widgets.dart';
import '../../services/errors.dart';
import '../../services/mount_service.dart';
import '../../services/resource_events.dart';
import '../../services/resource_protection.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/desktop_layout.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart' hide formatBytes;
import '../resource_browser.dart';
import '../system/readiness_controller.dart';

/// 挂载页数据状态（页面级 ChangeNotifier，随页面 State 生命周期）。
class MountsController extends ChangeNotifier {
  MountsController({required MountService service, this.readProtection})
    : _service = service;

  final MountService _service;

  List<MountInfo> mounts = const [];
  List<MountInfo> volumes = const [];
  final ReadResourceProtection? readProtection;
  Map<ResourceKey, ResourceProtection> protections = const {};
  bool _disposed = false;
  bool loading = false;
  GcmException? lastError;
  GcmException? protectionError;

  Future<void> refresh() async {
    if (loading) return;
    loading = true;
    lastError = null;
    protectionError = null;
    notifyListeners();
    try {
      mounts = await _service.listMounts();
      volumes = await _service.listVolumes(mounts);
      try {
        protections = await readProtection?.call('volume') ?? const {};
      } on GcmException catch (error) {
        protectionError = error;
      } catch (error) {
        protectionError = GcmException(
          GcmErrorCode.internal,
          '无法读取卷保护状态',
          cause: error,
        );
      }
    } on GcmException catch (error) {
      lastError = error;
      volumes = const [];
    } catch (error) {
      lastError = GcmException(GcmErrorCode.internal, '未预期的错误', cause: error);
      volumes = const [];
    } finally {
      loading = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class MountsPage extends StatefulWidget {
  const MountsPage({
    super.key,
    required this.service,
    required this.controller,
    required this.onOpenRuntime,
    this.layout,
    this.readProtection,
    this.onOpenContainer,
  });

  final MountService service;
  final ReadinessController controller;
  final VoidCallback onOpenRuntime;
  final DesktopLayout? layout;
  final ReadResourceProtection? readProtection;

  /// Optional callback invoked when user taps a referencing container.
  final ValueChanged<String>? onOpenContainer;

  @override
  State<MountsPage> createState() => _MountsPageState();
}

class _MountsPageState extends State<MountsPage>
    with AppRefreshSubscriber<MountsPage> {
  late final MountsController _mounts;
  bool _ready = false;
  bool _mutating = false;

  @override
  Set<ResourceDomain> get refreshDomains => const {
    ResourceDomain.mounts,
    ResourceDomain.containers,
    ResourceDomain.compose,
    ResourceDomain.projects,
    ResourceDomain.system,
  };

  @override
  void onAppRefresh(Set<ResourceDomain> domains) {
    if (!_ready || _mounts.loading) return;
    unawaited(_mounts.refresh());
  }

  @override
  void initState() {
    super.initState();
    _mounts = MountsController(
      service: widget.service,
      readProtection: widget.readProtection,
    );
    widget.controller.addListener(_readinessChanged);
    _readinessChanged();
  }

  void _readinessChanged() {
    final ready = widget.controller.readiness?.ready ?? false;
    if (ready == _ready) return;
    setState(() => _ready = ready);
    if (ready) {
      unawaited(_mounts.refresh());
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_readinessChanged);
    _mounts.dispose();
    super.dispose();
  }

  bool _isVolume(MountInfo mount) => mount.type == 'volume';
  bool _isBindMount(MountInfo mount) =>
      mount.type != 'volume' && mount.type != 'tmpfs';

  String _kindLabel(MountInfo mount) => switch (mount.type) {
    'volume' => '命名卷',
    'tmpfs' => '临时文件系统 (tmpfs)',
    _ => '绑定挂载 (${mount.type})',
  };

  IconData _kindIcon(MountInfo mount) => switch (mount.type) {
    'volume' => Icons.storage_outlined,
    'tmpfs' => Icons.memory_outlined,
    _ => Icons.folder_outlined,
  };

  Future<void> _revealInFinder(String hostPath) async {
    if (!Platform.isMacOS || !hostPath.startsWith('/')) return;
    try {
      final result = await Process.run('open', [
        '-R',
        '--',
        hostPath,
      ], runInShell: false);
      if (result.exitCode != 0 && mounted) {
        final detail = '${result.stderr}'.trim();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '无法在访达中显示 $hostPath：'
              '${detail.isEmpty ? '退出码 ${result.exitCode}' : detail}',
            ),
          ),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('无法在访达中显示 $hostPath：$error')));
      }
    }
  }

  Future<void> _createVolume() async {
    if (_mutating) return;
    final request = await showDialog<_CreateVolumeRequest>(
      context: context,
      builder: (_) => const _CreateVolumeDialog(),
    );
    if (!mounted || request == null) return;
    setState(() => _mutating = true);
    try {
      await widget.service.createVolume(
        name: request.name,
        driver: request.driver,
        labels: request.labels,
        opts: request.options,
      );
      if (!mounted) return;
      setState(() => _mutating = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已创建数据卷：${request.name}')));
      await _mounts.refresh();
    } catch (error) {
      if (!mounted) return;
      setState(() => _mutating = false);
      await _showMountError(context, '创建数据卷失败', error);
    }
  }

  Future<void> _deleteVolume(MountInfo mount) async {
    if (_mutating || !_isVolume(mount)) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除数据卷'),
        content: SizedBox(
          width: 480,
          child: Text('确定永久删除命名卷「${mount.name}」吗？卷内数据将被彻底清除且无法恢复。'),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: GcmColors.destructive(dialogContext),
              foregroundColor: Theme.of(dialogContext).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() => _mutating = true);
    try {
      await widget.service.deleteVolume(
        mount.name,
        readProtection: widget.readProtection,
      );
      if (!mounted) return;
      setState(() => _mutating = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已删除数据卷：${mount.name}')));
      await _mounts.refresh();
    } catch (error) {
      if (!mounted) return;
      setState(() => _mutating = false);
      await _showMountError(context, '删除数据卷失败', error);
    }
  }

  Future<void> _pruneVolumes() async {
    if (_mutating) return;
    final choice = await showDialog<({bool all})>(
      context: context,
      builder: (_) => const _PruneVolumesDialog(),
    );
    if (!mounted || choice == null) return;
    setState(() => _mutating = true);
    try {
      final result = await widget.service.pruneVolumes(
        all: choice.all,
        readProtection: widget.readProtection,
      );
      if (!mounted) return;
      setState(() => _mutating = false);
      final reclaimed = result.reclaimedBytes == null
          ? ''
          : '，释放 ${formatBytes(result.reclaimedBytes)}';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已清理 ${result.deletedVolumes.length} 个未使用数据卷$reclaimed',
          ),
        ),
      );
      await _mounts.refresh();
    } catch (error) {
      if (!mounted) return;
      setState(() => _mutating = false);
      await _showMountError(context, '清理数据卷失败', error);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!(widget.controller.readiness?.ready ?? false)) {
      return PlaceholderSectionPage(
        title: '挂载',
        controller: widget.controller,
        onOpenRuntime: widget.onOpenRuntime,
      );
    }
    return ListenableBuilder(
      listenable: _mounts,
      builder: (context, _) => _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          title: '挂载',
          subtitle: 'Docker 命名卷与容器挂载',
          loading: _mounts.loading,
          onRefresh: _mounts.refresh,
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.tonalIcon(
                onPressed: _mutating ? null : _createVolume,
                icon: _mutating
                    ? const GcmInlineSpinner()
                    : const Icon(Icons.add, size: 17),
                label: const Text('新建卷'),
              ),
              OutlinedButton.icon(
                onPressed: _mutating ? null : _pruneVolumes,
                icon: const Icon(Icons.cleaning_services_outlined, size: 17),
                label: const Text('清理未使用卷'),
              ),
            ],
          ),
        ),
        if (_mounts.lastError case final error?)
          SectionErrorBanner(error: error, onRetry: _mounts.refresh)
        else if (_mounts.protectionError case final error?)
          SectionErrorBanner(error: error, onRetry: _mounts.refresh),
        Expanded(
          child: switch ((
            _mounts.loading,
            _mounts.mounts.isEmpty && _mounts.volumes.isEmpty,
            _mounts.lastError,
          )) {
            (true, true, _) => const Center(child: CircularProgressIndicator()),
            (_, true, final _?) => const SizedBox.shrink(),
            _ => _browser(theme),
          },
        ),
      ],
    );
  }

  Widget _browser(ThemeData theme) {
    final raw = {for (final mount in _mounts.mounts) _identity(mount): mount};
    final grouped = {
      for (final mount in _mounts.mounts)
        if (mount.type != 'volume' || _mounts.lastError != null)
          _identity(mount): mount,
      for (final volume in _mounts.volumes) _identity(volume): volume,
    };
    return ResourceBrowser(
      page: '挂载',
      layout: widget.layout,
      rows: [for (final entry in grouped.entries) _row(entry.key, entry.value)],
      raw: [for (final entry in raw.entries) _row(entry.key, entry.value)],
      empty: Center(
        child: Text('当前没有容器配置任何挂载', style: theme.textTheme.bodyMedium),
      ),
      detail: (row, back) {
        final mount = grouped[row.id] ?? raw[row.id]!;
        final hostPath = mount.source?.trim();
        final canReveal =
            _isBindMount(mount) && hostPath != null && hostPath.startsWith('/');
        final isVolume = _isVolume(mount);
        final protected =
            mount.usedBy.isNotEmpty ||
            row.protection.builtin ||
            row.protection.inUse ||
            row.protection.retained;
        return DetailTabScaffold(
          title: mount.name,
          subtitle: [
            _kindLabel(mount),
            ?mount.driver,
            '${mount.usedBy.length} 个挂载关系',
          ].join(' · '),
          leading: Icon(
            _kindIcon(mount),
            size: 18,
            color: GcmColors.textSecondary(context),
          ),
          onBack: back,
          backLabel: '返回挂载列表',
          actions: [
            if (canReveal)
              OutlinedButton.icon(
                onPressed: () => _revealInFinder(hostPath),
                icon: const Icon(Icons.folder_open_outlined, size: 17),
                label: const Text('在访达中显示'),
              ),
            if (isVolume)
              Tooltip(
                message: protected ? '数据卷正在使用或受保护，无法删除' : '删除此命名卷',
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: GcmColors.destructive(context),
                  ),
                  onPressed: _mutating || protected
                      ? null
                      : () => _deleteVolume(mount),
                  icon: const Icon(Icons.delete_outline, size: 17),
                  label: const Text('删除卷'),
                ),
              ),
          ],
          tabs: [
            DetailTab(
              label: '信息',
              child: _MountDetailPane(
                key: ValueKey(row.id),
                mount: mount,
                service: widget.service,
                kindLabel: _kindLabel(mount),
                kindIcon: _kindIcon(mount),
                onOpenContainer: widget.onOpenContainer,
              ),
            ),
            DetailTab(
              label: '引用与保护',
              badge: row.protection.references.isNotEmpty
                  ? row.protection.references.length
                  : null,
              child: ResourceProtectionDetail(row: row),
            ),
          ],
        );
      },
    );
  }

  String _identity(MountInfo mount) =>
      mount.nativeId ?? '${mount.type}:${mount.name}';

  ResourceRow _row(String id, MountInfo mount) {
    final evidence = _mounts.protections[(kind: 'volume', identity: id)];
    final typeCategory = switch (mount.type) {
      'volume' => '命名卷',
      'tmpfs' => 'tmpfs',
      _ => '绑定挂载',
    };
    return ResourceRow(
      id: id,
      name: mount.name,
      type: typeCategory,
      searchTerms: [mount.type, ?mount.driver, ?mount.source],
      protection:
          evidence ??
          ResourceProtection(
            inUse: mount.usedBy.isNotEmpty,
            incomplete: mount.type == 'volume',
            directoryKnown: false,
            reasons: {
              if (mount.type == 'volume') 'identityUnverified',
              if (mount.usedBy.isNotEmpty) 'containerReference',
            },
            references: {
              for (final usage in mount.usedBy)
                '${usage.containerId} · ${usage.destination}',
            },
          ),
      subtitle: Text(
        [
          typeCategory,
          ?mount.driver,
          '${mount.usedBy.length} 个挂载关系',
          if (evidence?.incomplete ?? mount.type == 'volume') '待核实',
        ].join(' · '),
      ),
    );
  }
}

class _MountDetailPane extends StatefulWidget {
  const _MountDetailPane({
    super.key,
    required this.mount,
    required this.service,
    required this.kindLabel,
    required this.kindIcon,
    this.onOpenContainer,
  });

  final MountInfo mount;
  final MountService service;
  final String kindLabel;
  final IconData kindIcon;
  final ValueChanged<String>? onOpenContainer;

  @override
  State<_MountDetailPane> createState() => _MountDetailPaneState();
}

class _MountDetailPaneState extends State<_MountDetailPane> {
  VolumeInfo? _volumeInfo;
  Object? _inspectError;
  bool _inspecting = false;

  @override
  void initState() {
    super.initState();
    if (widget.mount.type == 'volume') {
      unawaited(_inspectVolume());
    }
  }

  @override
  void didUpdateWidget(covariant _MountDetailPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mount.name != widget.mount.name ||
        oldWidget.mount.type != widget.mount.type) {
      _volumeInfo = null;
      _inspectError = null;
      if (widget.mount.type == 'volume') {
        unawaited(_inspectVolume());
      }
    }
  }

  Future<void> _inspectVolume() async {
    setState(() {
      _inspecting = true;
      _inspectError = null;
    });
    try {
      final info = await widget.service.inspectVolume(widget.mount.name);
      if (!mounted) return;
      setState(() {
        _volumeInfo = info;
        _inspecting = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _inspectError = error;
        _inspecting = false;
      });
    }
  }

  int? _usageSizeBytes(VolumeInfo? info) {
    final usage = info?.raw['UsageData'];
    if (usage is Map) {
      final size = usage['Size'];
      if (size is num && size >= 0) return size.toInt();
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mount = widget.mount;
    final volume = _volumeInfo;
    final isVolume = mount.type == 'volume';
    final sizeBytes = _usageSizeBytes(volume);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        SectionCard(
          title: mount.name,
          actions: [
            if (isVolume)
              IconButton(
                tooltip: '刷新卷详情',
                onPressed: _inspecting ? null : _inspectVolume,
                icon: _inspecting
                    ? const GcmInlineSpinner()
                    : const Icon(Icons.refresh, size: 17),
              ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              KeyValueRow(
                label: '类型',
                value: widget.kindLabel,
                valueWidget: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      widget.kindIcon,
                      size: 16,
                      color: GcmColors.textSecondary(context),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        widget.kindLabel,
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                  ],
                ),
              ),
              if (volume?.mountpoint ?? mount.source case final path?)
                KeyValueRow(
                  label: isVolume ? '挂载点' : '主机路径',
                  value: path,
                  valueWidget: CopyValue(value: path),
                ),
              if (volume?.driver ?? mount.driver case final driver?
                  when driver.isNotEmpty)
                KeyValueRow(label: '驱动', value: driver),
              if (volume?.scope case final scope? when scope.isNotEmpty)
                KeyValueRow(label: '作用域', value: scope),
              if (volume?.createdAt case final created?)
                KeyValueRow(
                  label: '创建时间',
                  value: formatDateTime(created.toLocal()),
                ),
              if (sizeBytes != null)
                KeyValueRow(label: '占用大小', value: formatBytes(sizeBytes)),
              if (mount.nativeId ?? volume?.nativeId case final id?)
                KeyValueRow(
                  label: '原生身份',
                  value: id,
                  valueWidget: CopyValue(value: id),
                ),
              if (mount.usedBy.isNotEmpty)
                KeyValueRow(
                  label: '读写',
                  value: mount.fullyReadOnly ? '只读' : '可写',
                ),
              KeyValueRow(label: '使用方', value: '${mount.usedBy.length} 个容器'),
              if (_inspectError != null) ...[
                const SizedBox(height: 6),
                Text(
                  '扩展卷属性暂不可用：$_inspectError',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: GcmColors.textSecondary(context),
                  ),
                ),
              ],
              if (mount.usedBy.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  '使用方明细',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: GcmColors.textSecondary(context),
                  ),
                ),
                const SizedBox(height: 4),
                for (final usage in mount.usedBy)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: Row(
                            children: [
                              Expanded(
                                child: CopyValue(value: usage.containerId),
                              ),
                              if (widget.onOpenContainer != null)
                                IconButton(
                                  tooltip: '打开容器 ${usage.containerId}',
                                  icon: const Icon(Icons.open_in_new, size: 15),
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints.tightFor(
                                    width: 24,
                                    height: 24,
                                  ),
                                  onPressed: () => widget.onOpenContainer!(
                                    usage.containerId,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          flex: 3,
                          child: CopyValue(value: usage.destination),
                        ),
                        SizedBox(
                          width: 36,
                          child: Text(
                            usage.readOnly ? 'ro' : 'rw',
                            textAlign: TextAlign.end,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: GcmColors.textSecondary(context),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
        if (isVolume && volume != null) ...[
          const SizedBox(height: 12),
          SectionCard(
            title: '标签',
            child: volume.labels.isEmpty
                ? Text(
                    '—',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: GcmColors.textSecondary(context),
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final entry in volume.labels.entries)
                        KeyValueRow(
                          label: entry.key,
                          value: entry.value,
                          copyable: true,
                          mono: true,
                        ),
                    ],
                  ),
          ),
          const SizedBox(height: 12),
          SectionCard(
            title: '驱动选项',
            child: volume.options.isEmpty
                ? Text(
                    '—',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: GcmColors.textSecondary(context),
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final entry in volume.options.entries)
                        KeyValueRow(
                          label: entry.key,
                          value: entry.value,
                          copyable: true,
                          mono: true,
                        ),
                    ],
                  ),
          ),
        ],
      ],
    );
  }
}

class _CreateVolumeRequest {
  const _CreateVolumeRequest({
    required this.name,
    this.driver,
    this.labels = const <String, String>{},
    this.options = const <String, String>{},
  });

  final String name;
  final String? driver;
  final Map<String, String> labels;
  final Map<String, String> options;
}

class _CreateVolumeDialog extends StatefulWidget {
  const _CreateVolumeDialog();

  @override
  State<_CreateVolumeDialog> createState() => _CreateVolumeDialogState();
}

class _CreateVolumeDialogState extends State<_CreateVolumeDialog> {
  static final _namePattern = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]*$');
  final _formKey = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _driver = TextEditingController();
  final _labels = TextEditingController();
  final _options = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _driver.dispose();
    _labels.dispose();
    _options.dispose();
    super.dispose();
  }

  Map<String, String> _parseKv(String raw, String kind) {
    final result = <String, String>{};
    final lines = raw.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (line.isEmpty) continue;
      final sep = line.indexOf('=');
      if (sep <= 0) {
        throw FormatException('第 ${i + 1} 行$kind无效：须为 KEY=VALUE');
      }
      final key = line.substring(0, sep).trim();
      if (key.isEmpty) {
        throw FormatException('第 ${i + 1} 行$kind键名不能为空');
      }
      result[key] = line.substring(sep + 1);
    }
    return result;
  }

  void _submit() {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final Map<String, String> labels;
    final Map<String, String> options;
    try {
      labels = _parseKv(_labels.text, '标签');
      options = _parseKv(_options.text, '选项');
    } on FormatException catch (error) {
      setState(() => _error = error.message);
      return;
    }
    final driver = _driver.text.trim();
    Navigator.of(context).pop(
      _CreateVolumeRequest(
        name: _name.text.trim(),
        driver: driver.isEmpty ? null : driver,
        labels: labels,
        options: options,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      scrollable: true,
      title: const Text('新建数据卷'),
      content: SizedBox(
        width: 480,
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextFormField(
                key: const Key('create-volume-name'),
                controller: _name,
                decoration: const InputDecoration(
                  labelText: '卷名称',
                  hintText: 'app-data',
                ),
                validator: (value) {
                  final name = (value ?? '').trim();
                  if (name.isEmpty) return '请输入卷名称';
                  if (!_namePattern.hasMatch(name)) {
                    return '须以字母或数字开头，仅含字母、数字、.、_ 或 -';
                  }
                  return null;
                },
              ),
              const SizedBox(height: 10),
              TextFormField(
                key: const Key('create-volume-driver'),
                controller: _driver,
                decoration: const InputDecoration(
                  labelText: '驱动（可选）',
                  hintText: 'local',
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                key: const Key('create-volume-labels'),
                controller: _labels,
                minLines: 2,
                maxLines: 3,
                style: monoTextStyle(context),
                decoration: const InputDecoration(
                  labelText: '标签（每行 KEY=VALUE，可选）',
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                key: const Key('create-volume-options'),
                controller: _options,
                minLines: 2,
                maxLines: 3,
                style: monoTextStyle(context),
                decoration: const InputDecoration(
                  labelText: '驱动选项（每行 KEY=VALUE，可选）',
                ),
              ),
              if (_error case final error?) ...[
                const SizedBox(height: 8),
                Text(
                  error,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('创建')),
      ],
    );
  }
}

class _PruneVolumesDialog extends StatefulWidget {
  const _PruneVolumesDialog();

  @override
  State<_PruneVolumesDialog> createState() => _PruneVolumesDialogState();
}

class _PruneVolumesDialogState extends State<_PruneVolumesDialog> {
  bool _all = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      scrollable: true,
      title: const Text('清理未使用数据卷'),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('默认仅清理未被容器使用的匿名卷。若存在受保护或已保留的数据卷，系统将拒绝盲目清理。'),
            const SizedBox(height: 8),
            CheckboxListTile(
              value: _all,
              onChanged: (value) => setState(() => _all = value ?? false),
              title: const Text('同时清理未使用的命名卷 (--all)'),
              subtitle: const Text('将永久删除未被挂载的命名卷数据且无法恢复'),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              dense: true,
            ),
            if (_all) ...[
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: theme.colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '警告：将永久删除所有未被引用的命名卷数据，操作不可撤销。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onErrorContainer,
                  ),
                ),
              ),
            ],
          ],
        ),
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
          onPressed: () => Navigator.of(context).pop((all: _all)),
          child: const Text('确认清理'),
        ),
      ],
    );
  }
}

Future<void> _showMountError(
  BuildContext context,
  String title,
  Object error,
) => showDialog<void>(
  context: context,
  builder: (dialogContext) => AlertDialog(
    title: Text(title),
    content: SizedBox(
      width: 480,
      child: Text(
        error is GcmException
            ? '${error.message}\n错误码：${error.code.wireName}'
                  '${error.hint == null ? '' : '\n${error.hint}'}'
            : '$error',
      ),
    ),
    actions: [
      TextButton(
        autofocus: true,
        onPressed: () => Navigator.of(dialogContext).pop(),
        child: const Text('好'),
      ),
    ],
  ),
);

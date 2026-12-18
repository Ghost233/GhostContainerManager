import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/refresh_scope.dart';
import '../../services/errors.dart';
import '../../services/registry_service.dart';
import '../../services/resource_events.dart';
import '../../services/system_parser.dart';
import '../../services/system_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart';
import '../resource_browser.dart' show KeyValueRow;
import 'readiness_controller.dart';

enum _RegistryAction { none, starting, stopping }

class RuntimePage extends StatefulWidget {
  const RuntimePage({
    super.key,
    required this.controller,
    this.system,
    this.registry,
  });

  final ReadinessController controller;
  final SystemService? system;
  final RegistryService? registry;

  @override
  State<RuntimePage> createState() => _RuntimePageState();
}

class _RuntimePageState extends State<RuntimePage>
    with AppRefreshSubscriber<RuntimePage> {
  bool _wasBusy = false;
  bool _wasReady = false;

  int _infoGeneration = 0;
  bool _infoLoading = false;
  SystemInfo? _info;
  String? _infoError;

  int _diskGeneration = 0;
  bool _diskLoading = false;
  SystemDiskUsage? _diskUsage;
  String? _diskError;

  int _registryGeneration = 0;
  bool _registryLoading = false;
  _RegistryAction _registryAction = _RegistryAction.none;
  RegistryStatus? _registryStatus;
  RegistryProgress? _registryProgress;
  String? _registryError;

  bool get _isReady => widget.controller.readiness?.ready == true;
  bool get _registryBusy => _registryAction != _RegistryAction.none;

  @override
  Set<ResourceDomain> get refreshDomains => const {
    ResourceDomain.system,
    ResourceDomain.registry,
  };

  @override
  void onAppRefresh(Set<ResourceDomain> domains) {
    if (!_isReady || widget.controller.busy) return;
    final all = domains.isEmpty;
    if ((all || domains.contains(ResourceDomain.system)) &&
        widget.system != null) {
      if (!_infoLoading) unawaited(_loadInfo());
      if (!_diskLoading) unawaited(_loadDiskUsage());
    }
    if ((all || domains.contains(ResourceDomain.registry)) &&
        widget.registry != null &&
        !_registryLoading &&
        !_registryBusy) {
      unawaited(_loadRegistryStatus());
    }
  }

  @override
  void initState() {
    super.initState();
    _wasBusy = widget.controller.busy;
    _wasReady = _isReady;
    widget.controller.addListener(_onControllerChanged);
    if (_wasReady) _loadAllExtras(notify: false);
  }

  @override
  void didUpdateWidget(covariant RuntimePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    var controllerReloaded = false;
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      _wasBusy = widget.controller.busy;
      _wasReady = _isReady;
      widget.controller.addListener(_onControllerChanged);
      if (_wasReady) {
        _loadAllExtras(notify: false);
        controllerReloaded = true;
      } else {
        _clearExtras();
      }
    }
    if (oldWidget.system != widget.system) {
      _infoGeneration++;
      _diskGeneration++;
      _info = null;
      _infoError = null;
      _infoLoading = false;
      _diskUsage = null;
      _diskError = null;
      _diskLoading = false;
      if (widget.system != null && _isReady && !controllerReloaded) {
        unawaited(_loadInfo(notify: false));
        unawaited(_loadDiskUsage(notify: false));
      }
    }
    if (oldWidget.registry != widget.registry) {
      _registryGeneration++;
      _registryStatus = null;
      _registryError = null;
      _registryProgress = null;
      _registryLoading = false;
      _registryAction = _RegistryAction.none;
      if (widget.registry != null && _isReady && !controllerReloaded) {
        unawaited(_loadRegistryStatus(notify: false));
      }
    }
  }

  @override
  void dispose() {
    _infoGeneration++;
    _diskGeneration++;
    _registryGeneration++;
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final busy = widget.controller.busy;
    final ready = _isReady;
    final becameReady = ready && !_wasReady;
    final becameUnavailable = !ready && _wasReady;
    final finishedRefresh = _wasBusy && !busy && ready;
    _wasBusy = busy;
    _wasReady = ready;
    if (becameUnavailable) {
      setState(_clearExtras);
      return;
    }
    if (becameReady || finishedRefresh) {
      _loadAllExtras();
    }
  }

  void _clearExtras() {
    _infoGeneration++;
    _diskGeneration++;
    _registryGeneration++;
    _infoLoading = false;
    _info = null;
    _infoError = null;
    _diskLoading = false;
    _diskUsage = null;
    _diskError = null;
    _registryLoading = false;
    _registryStatus = null;
    _registryProgress = null;
    _registryError = null;
  }

  void _loadAllExtras({bool notify = true}) {
    if (widget.system != null) {
      unawaited(_loadInfo(notify: notify));
      unawaited(_loadDiskUsage(notify: notify));
    }
    if (widget.registry != null) {
      unawaited(_loadRegistryStatus(notify: notify));
    }
  }

  static String _formatError(Object error) {
    if (error is GcmException) {
      final hint = error.hint?.trim();
      if (hint != null && hint.isNotEmpty) return '${error.message}\n$hint';
      return error.message;
    }
    return '$error';
  }

  Future<void> _loadInfo({bool notify = true}) async {
    final system = widget.system;
    if (system == null) return;
    final generation = ++_infoGeneration;
    _infoLoading = true;
    _infoError = null;
    if (notify && mounted) setState(() {});
    try {
      final info = await system.info();
      if (!mounted || generation != _infoGeneration) return;
      setState(() {
        _info = info;
        _infoLoading = false;
      });
    } on Object catch (error) {
      if (!mounted || generation != _infoGeneration) return;
      setState(() {
        _infoError = _formatError(error);
        _infoLoading = false;
      });
    }
  }

  Future<void> _loadDiskUsage({bool notify = true}) async {
    final system = widget.system;
    if (system == null) return;
    final generation = ++_diskGeneration;
    _diskLoading = true;
    _diskError = null;
    if (notify && mounted) setState(() {});
    try {
      final usage = await system.diskUsage();
      if (!mounted || generation != _diskGeneration) return;
      setState(() {
        _diskUsage = usage;
        _diskLoading = false;
      });
    } on Object catch (error) {
      if (!mounted || generation != _diskGeneration) return;
      setState(() {
        _diskError = _formatError(error);
        _diskLoading = false;
      });
    }
  }

  Future<void> _loadRegistryStatus({bool notify = true}) async {
    final registry = widget.registry;
    if (registry == null || _registryBusy) return;
    final generation = ++_registryGeneration;
    _registryLoading = true;
    _registryError = null;
    if (notify && mounted) setState(() {});
    try {
      final status = await registry.status();
      if (!mounted || generation != _registryGeneration) return;
      setState(() {
        _registryStatus = status;
        _registryLoading = false;
      });
    } on Object catch (error) {
      if (!mounted || generation != _registryGeneration) return;
      setState(() {
        _registryError = _formatError(error);
        _registryLoading = false;
      });
    }
  }

  Future<void> _startRegistry() async {
    final registry = widget.registry;
    if (registry == null || _registryBusy) return;
    final generation = ++_registryGeneration;
    final port = _registryStatus?.port ?? 5056;
    setState(() {
      _registryAction = _RegistryAction.starting;
      _registryLoading = false;
      _registryProgress = null;
      _registryError = null;
    });
    try {
      final status = await registry.start(
        port: port,
        onProgress: (progress) {
          if (!mounted || generation != _registryGeneration) return;
          setState(() => _registryProgress = progress);
        },
      );
      if (!mounted || generation != _registryGeneration) return;
      setState(() {
        _registryStatus = status;
        _registryProgress = null;
      });
    } on Object catch (error) {
      if (!mounted || generation != _registryGeneration) return;
      setState(() {
        _registryError = _formatError(error);
        _registryProgress = null;
      });
    } finally {
      if (mounted && generation == _registryGeneration) {
        setState(() => _registryAction = _RegistryAction.none);
      }
    }
  }

  Future<void> _confirmAndStopRegistry() async {
    final registry = widget.registry;
    if (registry == null || _registryBusy) return;
    final port = _registryStatus?.port ?? 5056;
    final theme = Theme.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('停止本地镜像仓库？'),
        content: Text('停止后，127.0.0.1:$port 将暂时无法推送或拉取镜像。已保存的仓库容器与镜像数据不会被删除。'),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: GcmColors.destructive(context),
              foregroundColor: theme.colorScheme.onError,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('停止'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final generation = ++_registryGeneration;
    setState(() {
      _registryAction = _RegistryAction.stopping;
      _registryLoading = false;
      _registryProgress = null;
      _registryError = null;
    });
    try {
      final status = await registry.stop();
      if (!mounted || generation != _registryGeneration) return;
      setState(() => _registryStatus = status);
    } on Object catch (error) {
      if (!mounted || generation != _registryGeneration) return;
      setState(() => _registryError = _formatError(error));
    } finally {
      if (mounted && generation == _registryGeneration) {
        setState(() => _registryAction = _RegistryAction.none);
      }
    }
  }

  Widget _errorText(BuildContext context, String message) {
    return Semantics(
      liveRegion: true,
      child: Text(
        message,
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: GcmColors.stateFailed(context)),
      ),
    );
  }

  Widget _mutedText(BuildContext context, String message) {
    return Text(
      message,
      style: Theme.of(context).textTheme.bodySmall
          ?.copyWith(color: GcmColors.textSecondary(context)),
    );
  }

  Widget _buildEngineCard(BuildContext context, bool connected) {
    final info = _info;
    final Widget body;
    if (!connected && info == null && _infoError == null) {
      body = _mutedText(context, 'Docker 端点未就绪，连接后可查看环境与引擎信息。');
    } else if (_infoLoading && info == null) {
      body = _mutedText(context, '正在读取环境与引擎信息…');
    } else if (_infoError != null && info == null) {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _errorText(context, _infoError!),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: _infoLoading ? null : () => unawaited(_loadInfo()),
            child: const Text('重试'),
          ),
        ],
      );
    } else if (info != null) {
      final engine = info.engine;
      final osLabel = engine.operatingSystem ?? engine.osType;
      final osArch = [
        if (osLabel != null && osLabel.isNotEmpty) osLabel,
        if (engine.architecture case final arch? when arch.isNotEmpty) arch,
      ].join(' · ');
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          KeyValueRow(
            label: 'Docker Context',
            value: info.context ?? '—',
            mono: true,
            labelWidth: 120,
          ),
          KeyValueRow(
            label: 'Compose 版本',
            value: info.composeVersion ?? '未检测到',
            mono: true,
            labelWidth: 120,
          ),
          if (engine.name case final name?)
            KeyValueRow(label: '引擎名称', value: name, labelWidth: 120),
          if (osArch.isNotEmpty)
            KeyValueRow(label: '操作系统 / 架构', value: osArch, labelWidth: 120),
          if (engine.kernelVersion case final kernel?)
            KeyValueRow(
              label: '内核版本',
              value: kernel,
              mono: true,
              labelWidth: 120,
            ),
          if (engine.cpus case final cpus?)
            KeyValueRow(label: 'CPU', value: '$cpus 核', labelWidth: 120),
          if (engine.memoryTotalBytes case final mem?)
            KeyValueRow(label: '内存', value: formatBytes(mem), labelWidth: 120),
          if (engine.storageDriver case final driver?)
            KeyValueRow(
              label: '存储驱动',
              value: driver,
              mono: true,
              labelWidth: 120,
            ),
          if (engine.dockerRootDir case final rootDir?)
            KeyValueRow(
              label: '数据目录',
              value: rootDir,
              mono: true,
              copyable: true,
              labelWidth: 120,
            ),
          if (_infoError case final error?) ...[
            const SizedBox(height: 8),
            _errorText(context, error),
          ],
        ],
      );
    } else {
      body = _mutedText(context, '暂无环境与引擎信息。');
    }

    return SectionCard(
      key: const Key('runtime-engine-card'),
      title: '环境与引擎',
      actions: [
        IconButton(
          key: const Key('runtime-info-refresh'),
          tooltip: '刷新引擎信息',
          onPressed: _infoLoading || !connected
              ? null
              : () => unawaited(_loadInfo()),
          icon: const Icon(Icons.refresh, size: 16),
        ),
      ],
      child: body,
    );
  }

  Widget _diskUsageRow(
    BuildContext context,
    String label,
    SystemDiskUsageEntry? entry,
  ) {
    final theme = Theme.of(context);
    final sizeText = entry == null
        ? '0 B'
        : (entry.sizeBytes != null
              ? formatBytes(entry.sizeBytes!)
              : entry.sizeLabel);
    final reclaimableText = entry == null
        ? '0 B'
        : (entry.reclaimableBytes != null
              ? formatBytes(entry.reclaimableBytes!)
              : entry.reclaimableLabel);
    final counts = [
      if (entry?.totalCount case final total?) '共 $total',
      if (entry?.active case final active?) '活跃 $active',
    ].join(' · ');
    return KeyValueRow(
      label: label,
      value: sizeText,
      labelWidth: 120,
      valueWidget: Wrap(
        spacing: 8,
        runSpacing: 2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            sizeText,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          if (counts.isNotEmpty)
            Text(
              counts,
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
          Text(
            '可回收 $reclaimableText',
            style: theme.textTheme.bodySmall?.copyWith(
              color: GcmColors.textSecondary(context),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDiskUsageCard(BuildContext context, bool connected) {
    final theme = Theme.of(context);
    final usage = _diskUsage;
    final Widget body;
    if (!connected && usage == null && _diskError == null) {
      body = _mutedText(context, 'Docker 端点未就绪，连接后可查看磁盘占用。');
    } else if (_diskLoading && usage == null) {
      body = _mutedText(context, '正在读取磁盘占用…');
    } else if (_diskError != null && usage == null) {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _errorText(context, _diskError!),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: _diskLoading ? null : () => unawaited(_loadDiskUsage()),
            child: const Text('重试'),
          ),
        ],
      );
    } else if (usage != null) {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (usage.entries.isEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _mutedText(context, '暂无分类磁盘占用记录。'),
            )
          else ...[
            _diskUsageRow(context, '镜像', usage.images),
            _diskUsageRow(context, '容器', usage.containers),
            _diskUsageRow(context, '数据卷', usage.volumes),
            _diskUsageRow(context, '构建缓存', usage.buildCache),
          ],
          const Divider(height: 16),
          KeyValueRow(
            label: '总计',
            value: formatBytes(usage.totalSizeBytes),
            labelWidth: 120,
            valueWidget: Text(
              formatBytes(usage.totalSizeBytes),
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          KeyValueRow(
            label: '可回收',
            value: formatBytes(usage.totalReclaimableBytes),
            labelWidth: 120,
            valueWidget: Text(
              formatBytes(usage.totalReclaimableBytes),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: GcmColors.textSecondary(context),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          if (_diskError case final error?) ...[
            const SizedBox(height: 8),
            _errorText(context, error),
          ],
        ],
      );
    } else {
      body = _mutedText(context, '暂无磁盘占用信息。');
    }

    return SectionCard(
      key: const Key('runtime-disk-usage-card'),
      title: '磁盘占用',
      actions: [
        IconButton(
          key: const Key('runtime-disk-usage-refresh'),
          tooltip: '刷新磁盘占用',
          onPressed: _diskLoading || !connected
              ? null
              : () => unawaited(_loadDiskUsage()),
          icon: const Icon(Icons.refresh, size: 16),
        ),
      ],
      child: body,
    );
  }

  Widget _buildRegistryCard(BuildContext context, bool connected) {
    final theme = Theme.of(context);
    final status = _registryStatus;
    final running = status?.running == true;
    final Widget body;
    if (!connected && status == null && _registryError == null) {
      body = _mutedText(context, 'Docker 端点未就绪，连接后可管理本地镜像仓库。');
    } else {
      final dotState = switch (_registryAction) {
        _RegistryAction.starting => 'starting',
        _RegistryAction.stopping => 'stopping',
        _RegistryAction.none => running ? 'running' : 'stopped',
      };
      final statusLabel = switch (_registryAction) {
        _RegistryAction.starting => '正在启动本地镜像仓库…',
        _RegistryAction.stopping => '正在停止本地镜像仓库…',
        _RegistryAction.none =>
          _registryLoading && status == null
              ? '正在检查本地镜像仓库状态…'
              : (running ? '运行中' : '已停止'),
      };
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              StateDot(state: dotState),
              const SizedBox(width: 8),
              Flexible(
                child: Semantics(liveRegion: true, child: Text(statusLabel)),
              ),
            ],
          ),
          if (status != null) ...[
            const SizedBox(height: 10),
            KeyValueRow(
              label: '监听地址',
              value: '127.0.0.1:${status.port}',
              mono: true,
              copyable: true,
              labelWidth: 120,
            ),
            if (status.containerId case final containerId?)
              KeyValueRow(
                label: '容器',
                value: containerId,
                mono: true,
                copyable: true,
                labelWidth: 120,
              ),
            KeyValueRow(
              label: '数据占用',
              value: status.diskBytes != null
                  ? formatBytes(status.diskBytes!)
                  : '—',
              labelWidth: 120,
            ),
          ],
          if (_registryBusy && _registryProgress != null) ...[
            const SizedBox(height: 8),
            _mutedText(context, _registryProgress!.message),
          ],
          if (_registryError case final error?) ...[
            const SizedBox(height: 8),
            _errorText(context, error),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (running)
                OutlinedButton.icon(
                  key: const Key('runtime-registry-stop'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: GcmColors.destructive(context),
                    side: BorderSide(
                      color: theme.colorScheme.error.withValues(alpha: 0.45),
                    ),
                  ),
                  onPressed: _registryBusy || !connected
                      ? null
                      : () => unawaited(_confirmAndStopRegistry()),
                  icon: _registryAction == _RegistryAction.stopping
                      ? const GcmInlineSpinner()
                      : const Icon(Icons.stop_circle_outlined, size: 16),
                  label: Text(
                    _registryAction == _RegistryAction.stopping
                        ? '正在停止…'
                        : '停止仓库',
                  ),
                )
              else
                FilledButton.icon(
                  key: const Key('runtime-registry-start'),
                  onPressed: _registryBusy || _registryLoading || !connected
                      ? null
                      : () => unawaited(_startRegistry()),
                  icon: _registryAction == _RegistryAction.starting
                      ? const GcmInlineSpinner()
                      : const Icon(Icons.play_arrow, size: 16),
                  label: Text(
                    _registryAction == _RegistryAction.starting
                        ? '正在启动…'
                        : '启动仓库',
                  ),
                ),
            ],
          ),
        ],
      );
    }

    return SectionCard(
      key: const Key('runtime-registry-card'),
      title: '本地镜像仓库',
      actions: [
        IconButton(
          key: const Key('runtime-registry-refresh'),
          tooltip: '刷新本地镜像仓库状态',
          onPressed: _registryLoading || _registryBusy || !connected
              ? null
              : () => unawaited(_loadRegistryStatus()),
          icon: const Icon(Icons.refresh, size: 16),
        ),
      ],
      child: body,
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final status = widget.controller.statusData;
      final readiness = widget.controller.readiness;
      final connected = readiness?.ready == true;
      final checking = widget.controller.busy;
      final theme = Theme.of(context);
      final diagnostics = {
        ?readiness?.detail,
        ?widget.controller.lastError?.message,
      };
      return LayoutBuilder(
        builder: (context, constraints) => SizedBox.expand(
          child: SingleChildScrollView(
            padding: EdgeInsets.all(constraints.maxWidth < 600 ? 16 : 24),
            child: Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 640),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('Docker 运行时', style: theme.textTheme.titleLarge),
                    const SizedBox(height: 24),
                    SectionCard(
                      title: 'Docker 连接',
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              StateDot(
                                state: checking
                                    ? 'starting'
                                    : (connected ? 'running' : 'stopped'),
                              ),
                              const SizedBox(width: 8),
                              Flexible(
                                child: Semantics(
                                  liveRegion: true,
                                  child: Text(
                                    checking
                                        ? '正在检查 Docker 端点…'
                                        : (connected
                                              ? 'Docker 端点已连接'
                                              : 'Docker 端点未就绪'),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Text(
                            'CLI ${readiness?.cliVersion ?? '—'} / Engine ${readiness?.apiServerVersion ?? '—'}',
                          ),
                          if (readiness?.installPath case final path?)
                            Tooltip(
                              message: path,
                              child: CopyValue(value: path),
                            )
                          else
                            const Text('未找到 Docker CLI'),
                          if (status?.resources case final resources?) ...[
                            const SizedBox(height: 8),
                            Text(
                              '容器 ${resources.containersRunning} 运行中 / ${resources.containersTotal} 共，镜像 ${resources.images} 个',
                            ),
                          ],
                          for (final message in diagnostics) ...[
                            const SizedBox(height: 8),
                            _errorText(context, message),
                          ],
                          const SizedBox(height: 16),
                          OutlinedButton.icon(
                            onPressed: checking
                                ? null
                                : () => unawaited(widget.controller.refresh()),
                            icon: const Icon(Icons.refresh, size: 16),
                            label: const Text('重新检查连接'),
                          ),
                          const SizedBox(height: 12),
                          _mutedText(
                            context,
                            '沿用当前 Docker context、DOCKER_HOST 和 TLS 配置。引擎启停与数据目录由引擎自身管理。',
                          ),
                        ],
                      ),
                    ),
                    if (widget.system != null) ...[
                      const SizedBox(height: 24),
                      _buildEngineCard(context, connected),
                      const SizedBox(height: 24),
                      _buildDiskUsageCard(context, connected),
                    ],
                    if (widget.registry != null) ...[
                      const SizedBox(height: 24),
                      _buildRegistryCard(context, connected),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

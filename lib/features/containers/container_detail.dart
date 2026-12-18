library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/compose_service.dart';
import '../../services/container_logs_parser.dart';
import '../../services/container_models.dart';
import '../../services/container_service.dart';
import '../../services/errors.dart';
import '../../ui/colors.dart';
import '../../ui/command_argv.dart';
import '../../ui/components.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart' hide formatBytes;
import '../resource_browser.dart';
import 'container_dialogs.dart' show showContainerConfirmation;
import 'containers_page.dart'
    show ContainerActivityLabel, ContainerStateDot, ContainerStateLabel;
import 'stats_chart.dart';

/// 容器详情：标题栏（返回 + 名称 + 状态 + 操作组）+ 统一 DetailTabScaffold。
class ContainerDetailView extends StatefulWidget {
  const ContainerDetailView({
    super.key,
    required this.service,
    required this.containerId,
    required this.onBack,
    this.dockerId,
    this.snapshot,
    this.initialTab = 0,
    this.tabRequest = 0,
    this.showBack = true,
    this.registeredDirectory,
    this.ownershipUnknown = false,
    this.onOpenKubernetes,
    this.onOpenProtection,
    this.onAction,
  });

  final ContainerService service;
  final String containerId;
  final VoidCallback onBack;
  final String? dockerId;
  final ContainerSnapshotInfo? snapshot;
  final int initialTab;
  final int tabRequest;
  final bool showBack;
  final String? registeredDirectory;
  final bool ownershipUnknown;
  final VoidCallback? onOpenKubernetes;
  final ValueChanged<String>? onOpenProtection;
  final ValueChanged<String>? onAction;

  @override
  State<ContainerDetailView> createState() => _ContainerDetailViewState();
}

class _ContainerDetailViewState extends State<ContainerDetailView> {
  static Object? _activeStatsToken;
  final Object _statsToken = Object();

  String get _reference => widget.dockerId ?? widget.containerId;
  int _detailRevision = 0;
  late Future<ContainerSnapshotInfo> _detail;
  late StreamSubscription<Map<String, ContainerActivity>> _activitySubscription;
  ContainerActivity? _activity;
  late int _currentTab;
  bool _managedTabs = false;
  bool _tickerEnabled = false;
  String? _statsTargetRef;

  int _tabCount(bool managed) => managed ? 5 : 6;

  void _syncStatsTarget() {
    final wantStats = _currentTab == 1 && _tickerEnabled;
    final ref = _reference;
    if (wantStats) {
      if (_statsTargetRef != ref ||
          !identical(_activeStatsToken, _statsToken)) {
        if (_statsTargetRef != null &&
            _statsTargetRef != ref &&
            identical(_activeStatsToken, _statsToken)) {
          widget.service.clearStatsTarget(_statsTargetRef!);
        }
        _activeStatsToken = _statsToken;
        _statsTargetRef = ref;
        widget.service.setStatsTarget(ref);
      }
    } else {
      _clearStatsTarget(widget.service);
    }
  }

  void _clearStatsTarget(ContainerService service) {
    final ref = _statsTargetRef ?? _reference;
    _statsTargetRef = null;
    if (identical(_activeStatsToken, _statsToken)) {
      _activeStatsToken = null;
      service.clearStatsTarget(ref);
    }
  }

  Future<ContainerSnapshotInfo> _fetchDetail() {
    final revision = ++_detailRevision;
    final ref = _reference;
    return widget.service.inspect(ref).then((info) {
      if (mounted &&
          revision == _detailRevision &&
          info.kubernetesManaged != _managedTabs) {
        setState(() {
          _managedTabs = info.kubernetesManaged;
          _currentTab = _currentTab.clamp(0, _tabCount(_managedTabs) - 1);
        });
        _syncStatsTarget();
      }
      return info;
    });
  }

  void _reloadDetail() {
    setState(() {
      _detail = _fetchDetail();
    });
  }

  @override
  void initState() {
    super.initState();
    _managedTabs = widget.snapshot?.kubernetesManaged ?? false;
    _currentTab = widget.initialTab.clamp(0, _tabCount(_managedTabs) - 1);
    _detail = _fetchDetail();
    _activity = widget.service.currentActivities[widget.containerId];
    _activitySubscription = widget.service.activityChanges.listen((activities) {
      final next = activities[widget.containerId];
      if (!mounted || next == _activity) return;
      setState(() => _activity = next);
    });
    // stats 采样目标依赖 TickerMode，在 didChangeDependencies 中首次同步。
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextTicker = TickerMode.valuesOf(context).enabled;
    if (_tickerEnabled != nextTicker) {
      _tickerEnabled = nextTicker;
      _syncStatsTarget();
    }
  }

  @override
  void didUpdateWidget(covariant ContainerDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldRef = oldWidget.dockerId ?? oldWidget.containerId;
    if (oldWidget.service != widget.service) {
      _clearStatsTarget(oldWidget.service);
      unawaited(_activitySubscription.cancel());
      _activity = widget.service.currentActivities[widget.containerId];
      _activitySubscription = widget.service.activityChanges.listen((
        activities,
      ) {
        final next = activities[widget.containerId];
        if (!mounted || next == _activity) return;
        setState(() => _activity = next);
      });
    } else if (oldRef != _reference) {
      _clearStatsTarget(widget.service);
    }
    final managed = widget.snapshot?.kubernetesManaged ?? _managedTabs;
    if (managed != _managedTabs) {
      _managedTabs = managed;
      _currentTab =
          (widget.tabRequest != oldWidget.tabRequest
                  ? widget.initialTab
                  : _currentTab)
              .clamp(0, _tabCount(_managedTabs) - 1);
    } else if (widget.tabRequest != oldWidget.tabRequest ||
        widget.initialTab != oldWidget.initialTab) {
      _currentTab = widget.initialTab.clamp(0, _tabCount(_managedTabs) - 1);
    }
    _syncStatsTarget();
    final stateChanged =
        widget.snapshot?.state != oldWidget.snapshot?.state ||
        widget.snapshot?.paused != oldWidget.snapshot?.paused ||
        widget.snapshot?.startedAt != oldWidget.snapshot?.startedAt ||
        widget.snapshot?.failure != oldWidget.snapshot?.failure ||
        oldRef != _reference ||
        oldWidget.service != widget.service;
    if (stateChanged) {
      _detail = _fetchDetail();
    }
  }

  @override
  void dispose() {
    unawaited(_activitySubscription.cancel());
    _clearStatsTarget(widget.service);
    super.dispose();
  }

  Future<void> _toggle(ContainerSnapshotInfo info) async {
    try {
      if (info.state == ContainerState.running) {
        final confirmed = await showContainerConfirmation(
          context,
          title: '停止容器',
          message:
              '将先优雅停止「${widget.containerId}」，5 秒后仍未退出会由 runtime 发送 SIGKILL。',
          confirmText: '停止',
          destructive: true,
        );
        if (!mounted || !confirmed) return;
        await widget.service
            .stop(widget.containerId, dockerId: widget.dockerId)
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
        await widget.service.start(
          widget.containerId,
          dockerId: widget.dockerId,
        );
      }
      if (mounted) _reloadDetail();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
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
    }
  }

  int _mountCount(ContainerSnapshotInfo? info) {
    final raw = info?.rawConfiguration['mounts'];
    return raw is List ? raw.whereType<Map>().length : 0;
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<ContainerSnapshotInfo>(
      future: _detail,
      builder: (context, snapshot) {
        final info = widget.snapshot ?? snapshot.data;
        final running = info?.state == ContainerState.running;
        final paused = info?.paused ?? false;
        final activity = _activity;
        final busy = activity != null || info?.state == ContainerState.stopping;
        final managed = _managedTabs;
        final mountCount = _mountCount(snapshot.data ?? info);
        final subtitle = info == null
            ? null
            : [
                if (activity != null)
                  activity.label
                else if (paused)
                  '已暂停'
                else
                  info.state.label,
                if (info.health case final health?) '健康：$health',
                if (info.image.isNotEmpty) info.image,
              ].join(' · ');
        return DetailTabScaffold(
          title: widget.containerId,
          subtitle: subtitle,
          leading: (widget.showBack || info != null)
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.showBack)
                      IconButton(
                        onPressed: widget.onBack,
                        tooltip: '返回容器列表',
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints.tightFor(
                          width: 32,
                          height: 32,
                        ),
                        style: IconButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        icon: const Icon(Icons.chevron_left, size: 20),
                      ),
                    if (widget.showBack && info != null)
                      const SizedBox(width: 4),
                    if (info != null)
                      ContainerStateDot(state: info.state, paused: paused),
                  ],
                )
              : null,
          showBack: false,
          onBack: widget.onBack,
          backLabel: '返回容器列表',
          selectedIndex: _currentTab,
          onTabChanged: (index) {
            setState(() => _currentTab = index);
            _syncStatsTarget();
          },
          actions: [
            IconButton(
              tooltip: '刷新详情',
              onPressed: _reloadDetail,
              icon: const Icon(Icons.refresh, size: 18),
            ),
            if (info != null && !managed) ...[
              IconButton.filledTonal(
                key: const Key('container-detail-toggle'),
                tooltip: activity?.label ?? (running ? '停止容器' : '启动容器'),
                onPressed: busy ? null : () => _toggle(info),
                icon: busy
                    ? const GcmInlineSpinner()
                    : Icon(
                        running
                            ? Icons.stop_outlined
                            : Icons.play_arrow_outlined,
                        size: 18,
                      ),
              ),
              if (widget.onAction case final onAction?) ...[
                IconButton(
                  tooltip: '重启容器',
                  onPressed: busy ? null : () => onAction('restart'),
                  icon: const Icon(Icons.restart_alt, size: 18),
                ),
                PopupMenuButton<String>(
                  key: const Key('container-detail-more'),
                  tooltip: '更多操作',
                  enabled: !busy,
                  onSelected: onAction,
                  itemBuilder: (_) => [
                    if (running && !paused)
                      const PopupMenuItem(value: 'pause', child: Text('暂停')),
                    if (paused)
                      const PopupMenuItem(value: 'unpause', child: Text('恢复')),
                    const PopupMenuItem(value: 'rename', child: Text('重命名')),
                    if (running || info.state == ContainerState.unknown)
                      const PopupMenuItem(
                        value: 'kill',
                        child: Text('发送信号 (kill)'),
                      ),
                    const PopupMenuItem(value: 'copy-id', child: Text('复制 ID')),
                    const PopupMenuDivider(),
                    const PopupMenuItem(value: 'delete', child: Text('删除容器')),
                  ],
                ),
              ],
            ],
          ],
          tabs: [
            DetailTab(
              label: '概览',
              child: _OverviewTab(
                detail: _detail,
                registeredDirectory: widget.registeredDirectory,
                ownershipUnknown: widget.ownershipUnknown,
                onOpenKubernetes: widget.onOpenKubernetes,
                onOpenProtection: widget.onOpenProtection,
              ),
            ),
            DetailTab(
              label: '统计',
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  _StatsChartsCard(
                    service: widget.service,
                    containerId: _reference,
                    active: _currentTab == 1,
                    running: running,
                  ),
                ],
              ),
            ),
            DetailTab(
              label: '日志',
              child: ContainerLogTab(
                service: widget.service,
                containerId: _reference,
                active: _currentTab == 2,
              ),
            ),
            if (!managed)
              DetailTab(
                label: '终端',
                child: _ContainerTerminalTab(
                  service: widget.service,
                  containerId: _reference,
                ),
              ),
            DetailTab(
              label: '挂载',
              badge: mountCount > 0 ? mountCount : null,
              child: _MountsTab(detail: _detail),
            ),
            DetailTab(
              label: 'Inspect',
              child: _InspectTab(
                detail: _detail,
                service: widget.service,
                containerId: _reference,
                running: running,
                refreshToken: _detailRevision,
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 概览：配置、归属和保护依据。
class _OverviewTab extends StatelessWidget {
  const _OverviewTab({
    required this.detail,
    required this.registeredDirectory,
    required this.ownershipUnknown,
    required this.onOpenKubernetes,
    required this.onOpenProtection,
  });

  final Future<ContainerSnapshotInfo> detail;
  final String? registeredDirectory;
  final bool ownershipUnknown;
  final VoidCallback? onOpenKubernetes;
  final ValueChanged<String>? onOpenProtection;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<ContainerSnapshotInfo>(
      future: detail,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: Text(
              '详情加载失败：${snapshot.error}',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          );
        }
        final info = snapshot.data;
        if (info == null) {
          return const Center(child: CircularProgressIndicator());
        }
        return ListView(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
          children: [
            _OverviewCard(
              info: info,
              registeredDirectory: registeredDirectory,
              ownershipUnknown: ownershipUnknown,
            ),
            if (info.kubernetesManaged ||
                (registeredDirectory != null && onOpenProtection != null)) ...[
              _DetailSection(
                title: '保护依据',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (info.kubernetesManaged)
                      const Text('Kubernetes 管理的容器须通过 Kubernetes 资源入口操作。'),
                    for (final label in [
                      'io.kubernetes.pod.namespace',
                      'io.kubernetes.pod.name',
                      'io.kubernetes.pod.uid',
                    ])
                      if (info.labels[label] case final String value)
                        _KvRow(label.split('.').last, value, mono: true),
                    if (info.kubernetesManaged && onOpenKubernetes != null)
                      TextButton(
                        onPressed: onOpenKubernetes,
                        child: const Text('打开 Kubernetes 管理'),
                      ),
                    if (registeredDirectory case final String directory
                        when onOpenProtection != null)
                      TextButton(
                        onPressed: () => onOpenProtection!(directory),
                        child: const Text('查看目录回收预览'),
                      ),
                  ],
                ),
              ),
            ],
            _ImageCard(info: info),
            _ProcessCard(info: info),
            _NetworkCard(info: info),
            _LabelsCard(info: info),
            _EnvironmentCard(info: info),
          ],
        );
      },
    );
  }
}

class _DetailSection extends StatelessWidget {
  const _DetailSection({
    required this.title,
    required this.child,
    this.actions,
  });

  final String title;
  final Widget child;
  final List<Widget>? actions;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              ...?actions,
            ],
          ),
        ),
        child,
        const SizedBox(height: 6),
        const Divider(height: 1),
      ],
    );
  }
}

/// label 灰 + value 两列行。
class _KvRow extends StatelessWidget {
  const _KvRow(this.label, this.value, {this.mono = false, this.valueWidget});

  final String label;
  final String value;
  final bool mono;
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
            width: 118,
            child: Tooltip(
              message: label,
              child: Text(
                label,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: GcmColors.textSecondary(context),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child:
                valueWidget ??
                SelectableText(
                  value.isEmpty ? '—' : value,
                  style: mono
                      ? monoTextStyle(context)
                      : theme.textTheme.bodyMedium,
                ),
          ),
        ],
      ),
    );
  }
}

/// Overview 卡：名称/ID + 状态 + 创建/启动时间。
class _OverviewCard extends StatelessWidget {
  const _OverviewCard({
    required this.info,
    required this.registeredDirectory,
    required this.ownershipUnknown,
  });

  final ContainerSnapshotInfo info;
  final String? registeredDirectory;
  final bool ownershipUnknown;

  @override
  Widget build(BuildContext context) {
    return _DetailSection(
      title: '概览',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _KvRow('名称', info.id, valueWidget: CopyValue(value: info.id)),
          if (info.dockerId case final String id)
            _KvRow('原生 ID', id, valueWidget: CopyValue(value: id)),
          _KvRow(
            '管理目录',
            registeredDirectory ?? (ownershipUnknown ? '登记暂无法核实' : '未登记'),
            valueWidget: registeredDirectory == null
                ? null
                : CopyValue(value: registeredDirectory!),
          ),
          if (info.labels[ComposeService.workingDirectoryLabel]
              case final String workdir)
            _KvRow(
              'Compose 工作目录',
              workdir,
              valueWidget: CopyValue(value: workdir),
            ),
          if (info.failure case final String failure) _KvRow('异常', failure),
          _KvRow(
            '状态',
            info.paused ? '已暂停' : info.state.label,
            valueWidget: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ContainerStateDot(state: info.state, paused: info.paused),
                const SizedBox(width: 6),
                Text(
                  info.paused ? '已暂停' : info.state.label,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ],
            ),
          ),
          if (info.health case final String health) _KvRow('健康状态', health),
          if (info.dockerStatus case final String rawStatus
              when rawStatus != info.state.wireName && !info.paused)
            _KvRow('引擎状态', rawStatus, mono: true),
          _KvRow(
            '创建时间',
            info.createdAt == null ? '—' : formatDateTime(info.createdAt!),
          ),
          _KvRow(
            '启动时间',
            info.startedAt == null ? '—' : formatDateTime(info.startedAt!),
          ),
        ],
      ),
    );
  }
}

/// Image 卡：镜像引用（CopyValue）。
class _ImageCard extends StatelessWidget {
  const _ImageCard({required this.info});

  final ContainerSnapshotInfo info;

  @override
  Widget build(BuildContext context) {
    return _DetailSection(
      title: '镜像',
      child: _KvRow(
        '引用',
        info.image,
        valueWidget: CopyValue(value: info.image),
      ),
    );
  }
}

/// Process 卡：入口命令 + 停止信号。
class _ProcessCard extends StatelessWidget {
  const _ProcessCard({required this.info});

  final ContainerSnapshotInfo info;

  @override
  Widget build(BuildContext context) {
    final command = [
      info.initCommand,
      ...info.initArguments,
    ].where((s) => s.isNotEmpty).join(' ');
    return _DetailSection(
      title: '进程',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _KvRow('入口命令', command, mono: true),
          _KvRow('停止信号', info.stopSignal, mono: true),
        ],
      ),
    );
  }
}

/// 挂载标签页：展示 rawConfiguration['mounts']，支持绝对主机路径在访达中显示。
class _MountsTab extends StatelessWidget {
  const _MountsTab({required this.detail});

  final Future<ContainerSnapshotInfo> detail;

  Future<void> _revealInFinder(BuildContext context, String hostPath) async {
    if (!Platform.isMacOS || !hostPath.startsWith('/')) return;
    try {
      final result = await Process.run('open', [
        '-R',
        '--',
        hostPath,
      ], runInShell: false);
      if (result.exitCode != 0 && context.mounted) {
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
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('无法在访达中显示 $hostPath：$error')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return FutureBuilder<ContainerSnapshotInfo>(
      future: detail,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(child: Text('挂载信息加载失败：${snapshot.error}'));
        }
        final info = snapshot.data;
        if (info == null) {
          return const Center(child: CircularProgressIndicator());
        }
        final raw = info.rawConfiguration['mounts'];
        final mounts = raw is List
            ? raw.whereType<Map>().toList()
            : const <Map>[];
        if (mounts.isEmpty) {
          return Center(
            child: Text(
              '该容器未配置挂载',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
          );
        }
        return ListView.separated(
          padding: const EdgeInsets.all(16),
          itemCount: mounts.length,
          separatorBuilder: (_, _) => const SizedBox(height: 10),
          itemBuilder: (context, index) => _mountCard(context, mounts[index]),
        );
      },
    );
  }

  Widget _mountCard(BuildContext context, Map<dynamic, dynamic> mount) {
    final rawType = mount['type'] ?? mount['Type'];
    final type = rawType is Map && rawType.isNotEmpty
        ? '${rawType.keys.first}'
        : '${rawType ?? 'bind'}';
    final source =
        '${mount['source'] ?? mount['Source'] ?? mount['Name'] ?? ''}'.trim();
    final target =
        '${mount['destination'] ?? mount['Destination'] ?? mount['target'] ?? ''}'
            .trim();
    final options = mount['options'];
    final readOnly =
        mount['readOnly'] == true ||
        mount['RW'] == false ||
        (options is List && options.contains('ro'));
    final isBind = type != 'volume' && type != 'tmpfs';
    final canReveal = isBind && source.startsWith('/');
    final typeLabel = switch (type) {
      'volume' => '命名卷',
      'tmpfs' => 'tmpfs',
      _ => '绑定挂载 ($type)',
    };
    return SectionCard(
      title: target.isEmpty ? (source.isEmpty ? typeLabel : source) : target,
      actions: [
        if (canReveal)
          IconButton(
            tooltip: '在访达中显示',
            icon: const Icon(Icons.folder_open_outlined, size: 16),
            onPressed: () => _revealInFinder(context, source),
          ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          KeyValueRow(label: '类型', value: typeLabel),
          if (source.isNotEmpty)
            KeyValueRow(
              label: type == 'volume' ? '卷名称' : '主机路径',
              value: source,
              copyable: true,
              mono: true,
            ),
          if (target.isNotEmpty)
            KeyValueRow(
              label: '容器路径',
              value: target,
              copyable: true,
              mono: true,
            ),
          KeyValueRow(label: '读写权限', value: readOnly ? '只读 (ro)' : '可写 (rw)'),
        ],
      ),
    );
  }
}

/// Network 卡：网络附件 + 端口映射。
class _NetworkCard extends StatelessWidget {
  const _NetworkCard({required this.info});

  final ContainerSnapshotInfo info;

  static String _portUrl(PublishedPort port) {
    final raw = port.hostAddress.trim();
    final host = switch (raw) {
      '' || '0.0.0.0' || '::' || '[::]' => '127.0.0.1',
      _ when raw.startsWith('[') && raw.endsWith(']') => raw,
      _ when raw.contains(':') => '[$raw]',
      _ => raw,
    };
    return 'http://$host:${port.hostPort}';
  }

  Future<void> _openPort(BuildContext context, PublishedPort port) async {
    final url = _portUrl(port);
    final uri = Uri.tryParse(url);
    if (!Platform.isMacOS ||
        uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return;
    }
    try {
      final result = await Process.run('open', ['--', url], runInShell: false);
      if (result.exitCode != 0 && context.mounted) {
        final detail = '${result.stderr}'.trim();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '无法打开 $url：'
              '${detail.isEmpty ? '退出码 ${result.exitCode}' : detail}',
            ),
          ),
        );
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('无法打开 $url：$error')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return _DetailSection(
      title: '网络',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (info.networks.isEmpty)
            _KvRow('网络', '—')
          else
            for (final network in info.networks) ...[
              _KvRow(network.network, network.address, mono: true),
              if (network.gateway.isNotEmpty)
                _KvRow('网关', network.gateway, mono: true),
            ],
          if (info.publishedPorts.isEmpty)
            _KvRow('端口映射', '—', mono: true)
          else
            for (final port in info.publishedPorts)
              _KvRow(
                '端口',
                '${port.hostAddress}:${port.hostPort}→${port.containerPort}/${port.proto}',
                valueWidget: Row(
                  children: [
                    Expanded(
                      child: CopyValue(
                        value:
                            '${port.hostAddress}:${port.hostPort}→${port.containerPort}/${port.proto}',
                      ),
                    ),
                    if (port.hostPort > 0 && port.proto.toLowerCase() == 'tcp')
                      IconButton(
                        tooltip: '打开 ${_portUrl(port)}',
                        icon: const Icon(Icons.open_in_new, size: 16),
                        onPressed: () => _openPort(context, port),
                      ),
                  ],
                ),
              ),
        ],
      ),
    );
  }
}

/// Labels 卡：键值对（CopyValue 可复制）。
class _LabelsCard extends StatelessWidget {
  const _LabelsCard({required this.info});

  final ContainerSnapshotInfo info;

  @override
  Widget build(BuildContext context) {
    return _DetailSection(
      title: '标签',
      child: info.labels.isEmpty
          ? Text(
              '—',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: GcmColors.textSecondary(context)),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final entry in info.labels.entries)
                  _KvRow(
                    entry.key,
                    entry.value,
                    valueWidget: CopyValue(value: entry.value),
                  ),
              ],
            ),
    );
  }
}

/// Environment 卡：敏感值默认打码（MaskedValue）。
class _EnvironmentCard extends StatelessWidget {
  const _EnvironmentCard({required this.info});

  final ContainerSnapshotInfo info;

  @override
  Widget build(BuildContext context) {
    return _DetailSection(
      title: '环境变量',
      child: info.environment.isEmpty
          ? Text(
              '—',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: GcmColors.textSecondary(context)),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final entry in info.environment) _EnvRow(entry: entry),
              ],
            ),
    );
  }
}

/// 单条环境变量：KEY=VALUE 拆分，仅对敏感键名用 MaskedValue 打码。
class _EnvRow extends StatelessWidget {
  const _EnvRow({required this.entry});

  static final RegExp _secretKeyPattern = RegExp(
    r'(SECRET|TOKEN|PASSWORD|PASS|KEY|AUTH|CREDENTIAL|PRIVATE|DSN|COOKIE)',
    caseSensitive: false,
  );

  final String entry;

  @override
  Widget build(BuildContext context) {
    final separator = entry.indexOf('=');
    final key = separator < 0 ? entry : entry.substring(0, separator);
    final value = separator < 0 ? '' : entry.substring(separator + 1);
    final isSecret = _secretKeyPattern.hasMatch(key);
    return _KvRow(
      key,
      value,
      valueWidget: isSecret
          ? MaskedValue(value: value)
          : CopyValue(value: value),
    );
  }
}

/// Stats 实时图表卡：四张折线（CPU%/内存/网络速率/磁盘速率）+ 5m/15m 切换。
class _StatsChartsCard extends StatefulWidget {
  const _StatsChartsCard({
    required this.service,
    required this.containerId,
    this.active = true,
    this.running = true,
  });

  final ContainerService service;
  final String containerId;
  final bool active;
  final bool running;

  @override
  State<_StatsChartsCard> createState() => _StatsChartsCardState();
}

class _StatsChartsCardState extends State<_StatsChartsCard> {
  /// 时间窗：5 分钟或 15 分钟。
  Duration _window = const Duration(minutes: 5);
  StreamSubscription<List<ContainerStatsSample>>? _sub;
  List<ContainerStatsSample> _history = const [];
  bool _tickerEnabled = false;
  bool _effectiveActive = false;

  @override
  void initState() {
    super.initState();
    _history = widget.running
        ? widget.service.statsHistoryFor(widget.containerId)
        : const [];
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextTicker = TickerMode.valuesOf(context).enabled;
    if (_tickerEnabled != nextTicker) {
      _tickerEnabled = nextTicker;
      _syncSubscription();
    }
  }

  @override
  void didUpdateWidget(covariant _StatsChartsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.service != widget.service ||
        oldWidget.containerId != widget.containerId) {
      _cancelSubscription();
      _effectiveActive = false;
      _history = widget.running
          ? widget.service.statsHistoryFor(widget.containerId)
          : const [];
    } else if (oldWidget.running && !widget.running) {
      _history = const [];
    }
    _syncSubscription();
  }

  void _syncSubscription() {
    final nextActive = widget.active && _tickerEnabled;
    if (nextActive == _effectiveActive) return;
    _effectiveActive = nextActive;
    if (nextActive) {
      if (!widget.running) {
        _history = const [];
      } else {
        final latest = widget.service.statsHistoryFor(widget.containerId);
        if (latest.isNotEmpty) {
          _history = latest;
        }
      }
      _sub = widget.service.statsHistoryChanges.listen((samples) {
        if (!mounted || !widget.running || samples.isEmpty) return;
        setState(() => _history = samples);
      });
    } else {
      _cancelSubscription();
    }
  }

  void _cancelSubscription() {
    unawaited(_sub?.cancel());
    _sub = null;
  }

  @override
  void dispose() {
    _cancelSubscription();
    super.dispose();
  }

  void _setWindow(Duration window) {
    setState(() => _window = window);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final now = DateTime.now();
    final cutoff = now.subtract(_window);
    final visible = statsSamplesInWindow(_history, now: now, window: _window);
    final latest = visible.isEmpty ? null : visible.last;

    final palette = StatsChartPalette.of(context);
    final panels = <Widget>[
      StatsChartPanel(
        title: 'CPU',
        current: latest?.cpuPercent == null
            ? '—'
            : '${latest!.cpuPercent!.toStringAsFixed(1)}%',
        cutoff: cutoff,
        end: now,
        formatY: (v) => '${v.toStringAsFixed(v >= 10 ? 0 : 1)}%',
        series: [
          StatsChartSeries(
            label: 'CPU',
            current: latest?.cpuPercent == null
                ? '—'
                : '${latest!.cpuPercent!.toStringAsFixed(1)}%',
            spots: statsChartSpots(visible, (s) => s.cpuPercent),
            color: palette.cpu,
            fillArea: true,
          ),
        ],
      ),
      StatsChartPanel(
        title: '内存',
        current: latest?.memoryBytes == null
            ? '—'
            : formatBytes(latest!.memoryBytes),
        cutoff: cutoff,
        end: now,
        formatY: (v) => formatBytes(v.round()),
        series: [
          StatsChartSeries(
            label: '内存',
            current: latest?.memoryBytes == null
                ? '—'
                : formatBytes(latest!.memoryBytes),
            spots: statsChartSpots(visible, (s) => s.memoryBytes?.toDouble()),
            color: palette.memory,
            fillArea: true,
          ),
        ],
      ),
      StatsChartPanel(
        title: '网络',
        current: latest?.networkRxBytes == null
            ? '—'
            : formatBytes(latest!.networkRxBytes),
        cutoff: cutoff,
        end: now,
        formatY: (v) => formatBytes(v.round()),
        series: [
          StatsChartSeries(
            label: '接收',
            current: latest?.networkRxBytes == null
                ? '—'
                : formatBytes(latest!.networkRxBytes),
            spots: statsChartSpots(
              visible,
              (s) => s.networkRxBytes?.toDouble(),
            ),
            color: palette.networkRx,
            fillArea: true,
          ),
          StatsChartSeries(
            label: '发送',
            current: latest?.networkTxBytes == null
                ? '—'
                : formatBytes(latest!.networkTxBytes),
            spots: statsChartSpots(
              visible,
              (s) => s.networkTxBytes?.toDouble(),
            ),
            color: palette.networkTx,
          ),
        ],
      ),
      StatsChartPanel(
        title: '磁盘',
        current: latest?.diskReadBytes == null
            ? '—'
            : formatBytes(latest!.diskReadBytes),
        cutoff: cutoff,
        end: now,
        formatY: (v) => formatBytes(v.round()),
        series: [
          StatsChartSeries(
            label: '读取',
            current: latest?.diskReadBytes == null
                ? '—'
                : formatBytes(latest!.diskReadBytes),
            spots: statsChartSpots(visible, (s) => s.diskReadBytes?.toDouble()),
            color: palette.diskRead,
            fillArea: true,
          ),
          StatsChartSeries(
            label: '写入',
            current: latest?.diskWriteBytes == null
                ? '—'
                : formatBytes(latest!.diskWriteBytes),
            spots: statsChartSpots(
              visible,
              (s) => s.diskWriteBytes?.toDouble(),
            ),
            color: palette.diskWrite,
          ),
        ],
      ),
    ];

    return _DetailSection(
      title: '资源占用',
      actions: [_WindowToggle(window: _window, onChanged: _setWindow)],
      child: visible.isEmpty
          ? Padding(
              padding: const EdgeInsets.symmetric(vertical: 24),
              child: Center(
                child: Text(
                  '暂无统计数据（容器需运行中）',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: GcmColors.textSecondary(context),
                  ),
                ),
              ),
            )
          : LayoutBuilder(
              builder: (context, constraints) {
                if (constraints.maxWidth < 460) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < panels.length; i++) ...[
                        if (i > 0) const SizedBox(height: 16),
                        panels[i],
                      ],
                    ],
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(child: panels[0]),
                        const SizedBox(width: 16),
                        Expanded(child: panels[1]),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(child: panels[2]),
                        const SizedBox(width: 16),
                        Expanded(child: panels[3]),
                      ],
                    ),
                  ],
                );
              },
            ),
    );
  }
}

/// 5m/15m 时间窗切换（SegmentedControl 风格）。
class _WindowToggle extends StatelessWidget {
  const _WindowToggle({required this.window, required this.onChanged});

  final Duration window;
  final ValueChanged<Duration> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget segment(String label, Duration value) {
      final selected = window == value;
      return InkWell(
        key: Key('stats-window-${value.inMinutes}m'),
        onTap: () => onChanged(value),
        borderRadius: BorderRadius.circular(6),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: selected ? theme.colorScheme.secondaryContainer : null,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: selected
                  ? theme.colorScheme.onSecondaryContainer
                  : GcmColors.textSecondary(context),
              fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
            ),
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: theme.dividerColor),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          segment('5m', const Duration(minutes: 5)),
          segment('15m', const Duration(minutes: 15)),
        ],
      ),
    );
  }
}

/// 一次性终端：只提交 argv，不在主机或容器内隐式启动 shell。
class _ContainerTerminalTab extends StatefulWidget {
  const _ContainerTerminalTab({
    required this.service,
    required this.containerId,
  });

  final ContainerService service;
  final String containerId;

  @override
  State<_ContainerTerminalTab> createState() => _ContainerTerminalTabState();
}

class _ContainerTerminalTabState extends State<_ContainerTerminalTab>
    with AutomaticKeepAliveClientMixin {
  final TextEditingController _command = TextEditingController();
  final TextEditingController _workdir = TextEditingController();
  final TextEditingController _user = TextEditingController();
  final TextEditingController _env = TextEditingController();
  final TextEditingController _timeout = TextEditingController(text: '60');
  late final FocusNode _commandFocus = FocusNode(
    debugLabel: '容器终端命令',
    onKeyEvent: _handleCommandKey,
  );
  final List<String> _history = [];
  int _historyIndex = -1;
  String _draftCommand = '';
  ContainerExecResult? _result;
  Object? _error;
  bool _running = false;

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _commandFocus.dispose();
    _command.dispose();
    _workdir.dispose();
    _user.dispose();
    _env.dispose();
    _timeout.dispose();
    super.dispose();
  }

  KeyEventResult _handleCommandKey(FocusNode _, KeyEvent event) {
    if (_running || (event is! KeyDownEvent && event is! KeyRepeatEvent)) {
      return KeyEventResult.ignored;
    }
    final composing = _command.value.composing;
    if (composing.isValid && !composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isAltPressed ||
        keyboard.isControlPressed ||
        keyboard.isMetaPressed ||
        keyboard.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      if (_history.isEmpty) return KeyEventResult.ignored;
      if (_historyIndex == -1) {
        _draftCommand = _command.text;
        _historyIndex = _history.length - 1;
      } else if (_historyIndex > 0) {
        _historyIndex--;
      }
      _setCommandText(_history[_historyIndex]);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      if (_historyIndex == -1) return KeyEventResult.ignored;
      if (_historyIndex < _history.length - 1) {
        _historyIndex++;
        _setCommandText(_history[_historyIndex]);
      } else {
        _historyIndex = -1;
        _setCommandText(_draftCommand);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _setCommandText(String value) {
    _command.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
  }

  Map<String, String> _parseEnvLines(String raw) {
    final result = <String, String>{};
    final lines = raw.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (line.isEmpty) continue;
      final sep = line.indexOf('=');
      if (sep <= 0) {
        throw FormatException('第 ${i + 1} 行环境变量无效：须为 KEY=VALUE');
      }
      final key = line.substring(0, sep).trim();
      if (key.isEmpty) {
        throw FormatException('第 ${i + 1} 行环境变量键名不能为空');
      }
      result[key] = line.substring(sep + 1);
    }
    return result;
  }

  Future<void> _execute() async {
    if (_running) return;
    final rawCommand = _command.text.trim();
    final List<String> command;
    final Map<String, String> env;
    final int timeoutSeconds;
    try {
      command = parseCommandArgv(rawCommand);
      if (command.isEmpty || command.first.isEmpty) {
        throw const FormatException('请输入要执行的命令');
      }
      env = _parseEnvLines(_env.text);
      final rawTimeout = _timeout.text.trim();
      if (rawTimeout.isEmpty) {
        timeoutSeconds = 60;
      } else {
        final parsed = int.tryParse(rawTimeout);
        if (parsed == null || parsed < 1 || parsed > 600) {
          throw const FormatException('超时时间须为 1–600 之间的整数秒');
        }
        timeoutSeconds = parsed;
      }
    } on FormatException catch (error) {
      setState(() {
        _error = error.message;
        _result = null;
      });
      return;
    }
    final workdir = _workdir.text.trim();
    final user = _user.text.trim();
    if (_history.isEmpty || _history.last != rawCommand) {
      _history.add(rawCommand);
    }
    _historyIndex = -1;
    _draftCommand = '';
    setState(() {
      _running = true;
      _error = null;
      _result = null;
    });
    try {
      final result = await widget.service.exec(
        widget.containerId,
        command: command,
        env: env,
        workdir: workdir.isEmpty ? null : workdir,
        user: user.isEmpty ? null : user,
        timeoutSeconds: timeoutSeconds,
      );
      if (!mounted) return;
      setState(() => _result = result);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = Theme.of(context);
    final result = _result;
    final error = _error;
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Text('一次性终端', style: theme.textTheme.titleSmall),
        const SizedBox(height: 8),
        Text(
          '非 TTY；按 argv 执行并支持引号，不经过 shell。需要管道或重定向时请显式运行 /bin/sh -c。按 ↑/↓ 浏览本次历史命令。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: GcmColors.textSecondary(context),
          ),
        ),
        const SizedBox(height: 16),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: SizedBox(
                height: 32,
                child: TextField(
                  key: const Key('container-terminal-command'),
                  controller: _command,
                  focusNode: _commandFocus,
                  enabled: !_running,
                  style: monoTextStyle(context),
                  decoration: const InputDecoration(
                    hintText: '命令与参数，例如：printf "hello world"',
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                  ),
                  onSubmitted: (_) => _execute(),
                ),
              ),
            ),
            const SizedBox(width: 12),
            FilledButton(
              key: const Key('container-terminal-run'),
              style: FilledButton.styleFrom(minimumSize: const Size(88, 32)),
              onPressed: _running ? null : _execute,
              child: Text(_running ? '执行中…' : '执行'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ExpansionTile(
          key: const Key('container-terminal-options'),
          tilePadding: EdgeInsets.zero,
          childrenPadding: const EdgeInsets.only(top: 6, bottom: 8),
          title: Text(
            '执行选项（workdir / user / env / timeout）',
            style: theme.textTheme.bodySmall?.copyWith(
              color: GcmColors.textSecondary(context),
            ),
          ),
          children: [
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                SizedBox(
                  width: 220,
                  child: TextField(
                    key: const Key('container-terminal-workdir'),
                    controller: _workdir,
                    enabled: !_running,
                    style: monoTextStyle(context),
                    decoration: const InputDecoration(
                      labelText: '工作目录 (workdir)',
                      hintText: '/app',
                    ),
                  ),
                ),
                SizedBox(
                  width: 160,
                  child: TextField(
                    key: const Key('container-terminal-user'),
                    controller: _user,
                    enabled: !_running,
                    style: monoTextStyle(context),
                    decoration: const InputDecoration(
                      labelText: '用户 (user)',
                      hintText: 'root 或 1000:1000',
                    ),
                  ),
                ),
                SizedBox(
                  width: 140,
                  child: TextField(
                    key: const Key('container-terminal-timeout'),
                    controller: _timeout,
                    enabled: !_running,
                    keyboardType: TextInputType.number,
                    style: monoTextStyle(context),
                    decoration: const InputDecoration(
                      labelText: '超时秒数 (1–600)',
                      hintText: '60',
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              key: const Key('container-terminal-env'),
              controller: _env,
              enabled: !_running,
              minLines: 2,
              maxLines: 4,
              style: monoTextStyle(context),
              decoration: const InputDecoration(
                labelText: '环境变量（每行 KEY=VALUE）',
                hintText: 'DEBUG=1',
              ),
            ),
          ],
        ),
        if (_running) ...[
          const SizedBox(height: 12),
          const LinearProgressIndicator(minHeight: 2),
        ],
        if (error != null) ...[
          const SizedBox(height: 16),
          Text(
            '执行失败：$error',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ],
        if (result != null) ...[
          const SizedBox(height: 16),
          Text(
            '退出码 ${result.exitCode}',
            key: const Key('container-terminal-exit-code'),
            style: theme.textTheme.titleSmall?.copyWith(
              color: result.exitCode == 0 ? null : theme.colorScheme.error,
            ),
          ),
          const SizedBox(height: 12),
          _TerminalOutput(
            label: 'stdout',
            output: result.stdout,
            truncated: result.stdoutTruncated,
          ),
          const SizedBox(height: 12),
          _TerminalOutput(
            label: 'stderr',
            output: result.stderr,
            truncated: result.stderrTruncated,
          ),
        ],
      ],
    );
  }
}

class _TerminalOutput extends StatelessWidget {
  const _TerminalOutput({
    required this.label,
    required this.output,
    required this.truncated,
  });

  final String label;
  final String output;
  final bool truncated;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return _DetailSection(
      title: label,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (truncated)
            Text(
              '$label 已截断至 64 KiB，仅显示保留的前缀',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          if (truncated) const SizedBox(height: 8),
          SelectableText(
            output.isEmpty ? '（无输出）' : output,
            style: monoTextStyle(context),
          ),
        ],
      ),
    );
  }
}

enum _LogEntryKind { data, error, eof }

class _LogEntry {
  const _LogEntry({
    required this.source,
    required this.text,
    required this.kind,
    this.timestamp,
  });

  final String source;
  final String text;
  final _LogEntryKind kind;
  final String? timestamp;
}

enum _InspectMode { json, top, diff }

class _InspectTab extends StatefulWidget {
  const _InspectTab({
    required this.detail,
    required this.service,
    required this.containerId,
    required this.running,
    this.refreshToken = 0,
  });

  final Future<ContainerSnapshotInfo> detail;
  final ContainerService service;
  final String containerId;
  final bool running;
  final int refreshToken;

  @override
  State<_InspectTab> createState() => _InspectTabState();
}

class _InspectTabState extends State<_InspectTab> {
  _InspectMode _mode = _InspectMode.json;
  Future<ContainerTopResult>? _topFuture;
  Future<List<ContainerDiffEntry>>? _diffFuture;

  @override
  void didUpdateWidget(covariant _InspectTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    final startedRunning = !oldWidget.running && widget.running;
    final targetChanged =
        oldWidget.containerId != widget.containerId ||
        oldWidget.service != widget.service;
    final refreshed = oldWidget.refreshToken != widget.refreshToken;
    if (targetChanged) {
      _topFuture = null;
      _diffFuture = null;
    }
    if (!widget.running) {
      _topFuture = null;
    } else if (_mode == _InspectMode.top &&
        (startedRunning || targetChanged || refreshed || _topFuture == null)) {
      _topFuture = widget.service.top(widget.containerId);
    }
    if (_mode == _InspectMode.diff && (targetChanged || refreshed)) {
      _diffFuture = widget.service.diff(widget.containerId);
    }
  }

  void _selectMode(_InspectMode mode) {
    setState(() {
      _mode = mode;
      if (mode == _InspectMode.top && widget.running && _topFuture == null) {
        _topFuture = widget.service.top(widget.containerId);
      } else if (mode == _InspectMode.diff && _diffFuture == null) {
        _diffFuture = widget.service.diff(widget.containerId);
      }
    });
  }

  void _refreshActive() {
    setState(() {
      if (_mode == _InspectMode.top && widget.running) {
        _topFuture = widget.service.top(widget.containerId);
      } else if (_mode == _InspectMode.diff) {
        _diffFuture = widget.service.diff(widget.containerId);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SegmentedButton<_InspectMode>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: _InspectMode.json, label: Text('JSON')),
                  ButtonSegment(
                    value: _InspectMode.top,
                    label: Text('进程 (top)'),
                  ),
                  ButtonSegment(
                    value: _InspectMode.diff,
                    label: Text('文件变更 (diff)'),
                  ),
                ],
                selected: {_mode},
                onSelectionChanged: (selection) => _selectMode(selection.first),
              ),
              if (_mode != _InspectMode.json)
                IconButton(
                  tooltip: '刷新',
                  onPressed: _refreshActive,
                  icon: const Icon(Icons.refresh, size: 18),
                ),
            ],
          ),
        ),
        Expanded(
          child: switch (_mode) {
            _InspectMode.json => _InspectJsonTab(detail: widget.detail),
            _InspectMode.top => _buildTop(context),
            _InspectMode.diff => _buildDiff(context),
          },
        ),
      ],
    );
  }

  Widget _buildTop(BuildContext context) {
    if (!widget.running) {
      return Center(
        child: Text(
          '容器未运行，无法读取进程列表',
          style: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(color: GcmColors.textSecondary(context)),
        ),
      );
    }
    return FutureBuilder<ContainerTopResult>(
      future: _topFuture,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('进程列表加载失败：${snapshot.error}'),
                const SizedBox(height: 8),
                OutlinedButton(
                  onPressed: _refreshActive,
                  child: const Text('重试'),
                ),
              ],
            ),
          );
        }
        final data = snapshot.data;
        if (data == null) {
          return const Center(child: CircularProgressIndicator());
        }
        if (data.titles.isEmpty || data.processes.isEmpty) {
          return const Center(child: Text('无运行中进程'));
        }
        return SelectionArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: DataTable(
                columnSpacing: 16,
                headingRowHeight: 36,
                dataRowMinHeight: 30,
                dataRowMaxHeight: 40,
                columns: [
                  for (final title in data.titles)
                    DataColumn(
                      label: Text(
                        title,
                        style: monoTextStyle(context)
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                ],
                rows: [
                  for (final proc in data.processes)
                    DataRow(
                      cells: [
                        for (var i = 0; i < data.titles.length; i++)
                          DataCell(
                            Text(
                              i < proc.length ? proc[i] : '',
                              style: monoTextStyle(context),
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildDiff(BuildContext context) {
    return FutureBuilder<List<ContainerDiffEntry>>(
      future: _diffFuture,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('文件变更加载失败：${snapshot.error}'),
                const SizedBox(height: 8),
                OutlinedButton(
                  onPressed: _refreshActive,
                  child: const Text('重试'),
                ),
              ],
            ),
          );
        }
        final entries = snapshot.data;
        if (entries == null) {
          return const Center(child: CircularProgressIndicator());
        }
        if (entries.isEmpty) {
          return const Center(child: Text('容器文件系统暂无变更'));
        }
        return ListView.separated(
          padding: const EdgeInsets.all(16),
          itemCount: entries.length,
          separatorBuilder: (_, _) => const Divider(height: 1),
          itemBuilder: (context, index) {
            final entry = entries[index];
            final tone = switch (entry.kind) {
              ContainerDiffKind.added => GcmColors.stateColorOf(
                context,
                'running',
              ),
              ContainerDiffKind.modified => GcmColors.stateColorOf(
                context,
                'starting',
              ),
              ContainerDiffKind.deleted => GcmColors.stateFailed(context),
            };
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  Container(
                    width: 24,
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    decoration: BoxDecoration(
                      color: tone.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      entry.kind.code,
                      style: monoTextStyle(context)
                          ?.copyWith(color: tone, fontWeight: FontWeight.w700),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(child: CopyValue(value: entry.path)),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

class _InspectJsonTab extends StatelessWidget {
  const _InspectJsonTab({required this.detail});

  final Future<ContainerSnapshotInfo> detail;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<ContainerSnapshotInfo>(
      future: detail,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(child: Text('Inspect 加载失败：${snapshot.error}'));
        }
        final info = snapshot.data;
        if (info == null) {
          return const Center(child: CircularProgressIndicator());
        }
        const encoder = JsonEncoder.withIndent('  ');
        final formatted = encoder.convert(info.rawConfiguration);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 4),
              child: Row(
                children: [
                  Text(
                    'Inspect JSON',
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: GcmColors.textSecondary(context)),
                  ),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: formatted));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('已复制 Inspect JSON')),
                      );
                    },
                    icon: const Icon(Icons.copy_all, size: 16),
                    label: const Text('复制'),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SelectionArea(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
                  child: Text(formatted, style: monoTextStyle(context)),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 日志标签页：stdio/boot 双源实时滚动；上滚暂停跟随，回到底部恢复。
class ContainerLogTab extends StatefulWidget {
  const ContainerLogTab({
    super.key,
    required this.service,
    required this.containerId,
    this.active = true,
  });

  final ContainerService service;
  final String containerId;
  final bool active;

  @override
  State<ContainerLogTab> createState() => _ContainerLogTabState();
}

class _ContainerLogTabState extends State<ContainerLogTab>
    with AutomaticKeepAliveClientMixin {
  static const int _maxLogLines = 5000;
  static const Duration _batchInterval = Duration(milliseconds: 100);
  static final RegExp _isoTimestampPrefix = RegExp(
    r'^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z?)\s+(.*)$',
  );

  final ListQueue<_LogEntry> _entries = ListQueue<_LogEntry>();
  final ListQueue<_LogEntry> _pending = ListQueue<_LogEntry>();
  final ScrollController _scroll = ScrollController();
  final TextEditingController _searchController = TextEditingController();
  StreamSubscription<ContainerLogEvent>? _sub;
  Timer? _batchTimer;
  bool _tickerEnabled = false;
  bool _effectiveActive = false;
  bool _follow = true;
  bool _ended = false;
  int _programmaticScrolls = 0;
  String _streamFilter = 'all';
  bool _showTimestamps = false;
  bool _wrapLines = true;
  String _searchQuery = '';

  @override
  bool get wantKeepAlive => true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextTicker = TickerMode.valuesOf(context).enabled;
    if (_tickerEnabled != nextTicker) {
      _tickerEnabled = nextTicker;
      _syncStream();
    }
  }

  @override
  void didUpdateWidget(covariant ContainerLogTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    final targetChanged =
        oldWidget.containerId != widget.containerId ||
        oldWidget.service != widget.service;
    if (targetChanged) {
      _stopStream(clear: true);
      _effectiveActive = false;
    }
    _syncStream();
  }

  void _syncStream() {
    final nextActive = widget.active && _tickerEnabled;
    if (nextActive == _effectiveActive) return;
    _effectiveActive = nextActive;
    if (nextActive) {
      _stopStream(clear: true);
      _startStream();
    } else {
      _stopStream(clear: false);
    }
  }

  void _startStream() {
    if (_sub != null) return;
    _ended = false;
    _sub = widget.service
        .logs(widget.containerId)
        .listen(_onEvent, onError: _onStreamError);
  }

  void _stopStream({required bool clear}) {
    _batchTimer?.cancel();
    _batchTimer = null;
    unawaited(_sub?.cancel());
    _sub = null;
    _pending.clear();
    if (clear) {
      _entries.clear();
      _ended = false;
    }
  }

  @override
  void dispose() {
    _stopStream(clear: false);
    _scroll.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _enqueuePending(_LogEntry entry) {
    _pending.addLast(entry);
    while (_pending.length > _maxLogLines) {
      _pending.removeFirst();
    }
  }

  void _scheduleFlush() {
    if (_pending.isNotEmpty &&
        (_batchTimer == null || !_batchTimer!.isActive)) {
      _batchTimer = Timer(_batchInterval, _flushPending);
    }
  }

  void _onStreamError(Object error) {
    if (!mounted) return;
    _enqueuePending(
      _LogEntry(
        source: 'system',
        text: '日志流错误：$error',
        kind: _LogEntryKind.error,
      ),
    );
    _scheduleFlush();
  }

  void _onEvent(ContainerLogEvent event) {
    if (!mounted) return;
    switch (event.kind) {
      case 'data':
        for (final rawLine in event.text.split('\n')) {
          if (rawLine.isEmpty) continue;
          final match = _isoTimestampPrefix.firstMatch(rawLine);
          final timestamp = match?.group(1);
          final body = match?.group(2) ?? rawLine;
          final prefix = event.source == 'boot' ? '[boot] ' : '';
          _enqueuePending(
            _LogEntry(
              source: event.source,
              text: '$prefix$body',
              kind: _LogEntryKind.data,
              timestamp: timestamp,
            ),
          );
        }
      case 'error':
        _enqueuePending(
          _LogEntry(
            source: event.source,
            text: '日志流错误：${event.message}',
            kind: _LogEntryKind.error,
          ),
        );
      case 'eof':
        _ended = true;
        _enqueuePending(
          const _LogEntry(
            source: 'system',
            text: '— 日志流已结束 —',
            kind: _LogEntryKind.eof,
          ),
        );
    }
    _scheduleFlush();
  }

  void _flushPending() {
    if (!mounted || _pending.isEmpty) return;
    setState(() {
      for (final entry in _pending) {
        _entries.addLast(entry);
        while (_entries.length > _maxLogLines) {
          _entries.removeFirst();
        }
      }
      _pending.clear();
    });
    if (_follow) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToLatest());
    }
  }

  void _scrollToLatest() {
    if (!mounted || !_scroll.hasClients) return;
    _programmaticScrolls++;
    unawaited(
      _scroll
          .animateTo(
            _scroll.position.maxScrollExtent,
            duration: GcmMotion.scrollFollowDuration,
            curve: GcmMotion.scrollFollowCurve,
          )
          .whenComplete(() {
            if (_programmaticScrolls > 0) _programmaticScrolls--;
          }),
    );
  }

  bool _onScroll(ScrollNotification notification) {
    if (_programmaticScrolls == 0 &&
        notification is ScrollUpdateNotification &&
        notification.metrics.axis == Axis.vertical) {
      final atBottom =
          notification.metrics.pixels >=
          notification.metrics.maxScrollExtent - 24;
      if (_follow != atBottom) {
        setState(() => _follow = atBottom);
      }
    }
    return false;
  }

  List<_LogEntry> _filteredEntries() {
    final query = _searchQuery.toLowerCase();
    return _entries
        .where((entry) {
          if (_streamFilter == 'stdout' && entry.source == 'stderr') {
            return false;
          }
          if (_streamFilter == 'stderr' && entry.source != 'stderr') {
            return false;
          }
          if (query.isNotEmpty) {
            final line = _displayLine(entry).toLowerCase();
            if (!line.contains(query)) return false;
          }
          return true;
        })
        .toList(growable: false);
  }

  String _displayLine(_LogEntry entry) {
    if (_showTimestamps && entry.timestamp != null) {
      return '${entry.timestamp} ${entry.text}';
    }
    return entry.text;
  }

  int _countMatches(List<_LogEntry> entries) {
    final query = _searchQuery.toLowerCase();
    if (query.isEmpty) return 0;
    var count = 0;
    for (final entry in entries) {
      final text = _displayLine(entry).toLowerCase();
      var start = 0;
      while (true) {
        final idx = text.indexOf(query, start);
        if (idx < 0) break;
        count++;
        start = idx + query.length;
      }
    }
    return count;
  }

  Widget _buildLogLine(
    BuildContext context,
    _LogEntry entry,
    TextStyle? baseStyle,
    Color highlightBg,
  ) {
    final theme = Theme.of(context);
    final line = _displayLine(entry);
    final style = switch (entry.kind) {
      _LogEntryKind.error => baseStyle?.copyWith(
        color: theme.colorScheme.error,
      ),
      _LogEntryKind.eof => theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.outline,
      ),
      _LogEntryKind.data when entry.source == 'stderr' => baseStyle?.copyWith(
        color: theme.colorScheme.error,
      ),
      _LogEntryKind.data => baseStyle,
    };
    final Widget content;
    if (_searchQuery.isEmpty || entry.kind == _LogEntryKind.eof) {
      content = Text(
        line,
        style: style,
        softWrap: _wrapLines,
        overflow: _wrapLines ? TextOverflow.clip : TextOverflow.visible,
      );
    } else {
      final query = _searchQuery.toLowerCase();
      final lower = line.toLowerCase();
      final lineLength = line.length;
      final spans = <InlineSpan>[];
      var cursor = 0;
      while (query.isNotEmpty && cursor <= lower.length) {
        final idx = lower.indexOf(query, cursor);
        if (idx < 0) {
          final safeCursor = cursor.clamp(0, lineLength);
          if (safeCursor < lineLength) {
            spans.add(TextSpan(text: line.substring(safeCursor)));
          }
          break;
        }
        final safeStart = cursor.clamp(0, lineLength);
        final safeIdx = idx.clamp(safeStart, lineLength);
        final safeEnd = (idx + query.length).clamp(safeIdx, lineLength);
        if (safeIdx > safeStart) {
          spans.add(TextSpan(text: line.substring(safeStart, safeIdx)));
        }
        if (safeEnd > safeIdx) {
          spans.add(
            TextSpan(
              text: line.substring(safeIdx, safeEnd),
              style: TextStyle(backgroundColor: highlightBg),
            ),
          );
        }
        cursor = idx + query.length;
      }
      content = Text.rich(
        TextSpan(style: style, children: spans),
        softWrap: _wrapLines,
        overflow: _wrapLines ? TextOverflow.clip : TextOverflow.visible,
      );
    }
    if (_wrapLines) return content;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: content,
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = Theme.of(context);
    final visible = _filteredEntries();
    final matchCount = _countMatches(visible);
    final baseStyle = monoTextStyle(context);
    final highlightBg = theme.colorScheme.tertiaryContainer;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 4),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                'Docker 日志 · 实时滚动${_ended ? ' · 已结束' : ''}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: GcmColors.textSecondary(context),
                ),
              ),
              SizedBox(
                width: 180,
                child: TextField(
                  controller: _searchController,
                  decoration: InputDecoration(
                    hintText: '搜索日志',
                    isDense: true,
                    prefixIcon: const Icon(Icons.search, size: 16),
                    suffixIcon: _searchQuery.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '清空搜索',
                            icon: const Icon(Icons.close, size: 14),
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _searchQuery = '');
                            },
                          ),
                    border: const OutlineInputBorder(),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                  ),
                  style: theme.textTheme.bodySmall,
                  onChanged: (value) =>
                      setState(() => _searchQuery = value.trim()),
                ),
              ),
              if (_searchQuery.isNotEmpty)
                Text(
                  '$matchCount 处匹配',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: GcmColors.textSecondary(context),
                  ),
                ),
              for (final option in const [
                ('all', '全部'),
                ('stdout', 'stdout'),
                ('stderr', 'stderr'),
              ])
                ChoiceChip(
                  label: Text(option.$2),
                  selected: _streamFilter == option.$1,
                  onSelected: (_) => setState(() => _streamFilter = option.$1),
                  visualDensity: VisualDensity.compact,
                ),
              FilterChip(
                label: const Text('时间戳'),
                selected: _showTimestamps,
                onSelected: (v) => setState(() => _showTimestamps = v),
                visualDensity: VisualDensity.compact,
              ),
              FilterChip(
                label: const Text('自动换行'),
                selected: _wrapLines,
                onSelected: (v) => setState(() => _wrapLines = v),
                visualDensity: VisualDensity.compact,
              ),
              IconButton(
                tooltip: '复制全部',
                icon: const Icon(Icons.copy_all, size: 16),
                onPressed: visible.isEmpty
                    ? null
                    : () {
                        final text = visible.map(_displayLine).join('\n');
                        Clipboard.setData(ClipboardData(text: text));
                        ScaffoldMessenger.of(
                          context,
                        ).showSnackBar(const SnackBar(content: Text('已复制日志')));
                      },
              ),
              IconButton(
                tooltip: '清空',
                icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                onPressed: _entries.isEmpty
                    ? null
                    : () => setState(() {
                        _entries.clear();
                        _pending.clear();
                      }),
              ),
            ],
          ),
        ),
        Expanded(
          child: Stack(
            children: [
              NotificationListener<ScrollNotification>(
                onNotification: _onScroll,
                child: visible.isEmpty
                    ? Center(
                        child: Text(
                          _entries.isEmpty ? '等待日志输出…' : '没有匹配的日志',
                          style: theme.textTheme.bodySmall,
                        ),
                      )
                    : SelectionArea(
                        child: ListView.builder(
                          controller: _scroll,
                          padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
                          itemCount: visible.length,
                          itemBuilder: (context, index) => _buildLogLine(
                            context,
                            visible[index],
                            baseStyle,
                            highlightBg,
                          ),
                        ),
                      ),
              ),
              if (!_follow)
                Positioned(
                  right: 24,
                  bottom: 16,
                  child: FilledButton.tonalIcon(
                    onPressed: () {
                      setState(() => _follow = true);
                      _scrollToLatest();
                    },
                    icon: const Icon(Icons.arrow_downward, size: 16),
                    label: const Text('回到底部'),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

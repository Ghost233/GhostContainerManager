/// 挂载页（ui-ia.md D7）：跨容器聚合表，主机路径 → 使用方（容器:容器内路径）
/// + 读写。只读页，无任何写入口（v1 范围红线）。
library;

// ignore_for_file: prefer_initializing_formals

import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/errors.dart';
import '../../services/mount_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/desktop_layout.dart';
import '../../services/resource_protection.dart';
import '../resource_browser.dart';
import '../system/readiness_controller.dart';
import '../../app/placeholders.dart';
import '../../app/section_widgets.dart';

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
  });

  final MountService service;
  final ReadinessController controller;
  final VoidCallback onOpenRuntime;
  final DesktopLayout? layout;
  final ReadResourceProtection? readProtection;

  @override
  State<MountsPage> createState() => _MountsPageState();
}

class _MountsPageState extends State<MountsPage> {
  late final MountsController _mounts;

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

  bool _ready = false;

  void _readinessChanged() {
    final ready = widget.controller.readiness?.ready ?? false;
    if (ready == _ready) return;
    setState(() => _ready = ready);
    if (widget.controller.readiness?.ready ?? false) {
      unawaited(_mounts.refresh());
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_readinessChanged);
    _mounts.dispose();
    super.dispose();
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
          subtitle: '数据卷与容器挂载 · 只读',
          loading: _mounts.loading,
          onRefresh: _mounts.refresh,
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
        return ResourceDetailTabs(
          onBack: back,
          backLabel: '返回挂载列表',
          tabs: {
            '信息': ListView(
              padding: const EdgeInsets.all(16),
              children: [_MountRow(mount: mount)],
            ),
            '引用与保护': ResourceProtectionDetail(row: row),
          },
        );
      },
    );
  }

  String _identity(MountInfo mount) =>
      mount.nativeId ?? '${mount.type}:${mount.name}';

  ResourceRow _row(String id, MountInfo mount) {
    final evidence = _mounts.protections[(kind: 'volume', identity: id)];
    return ResourceRow(
      id: id,
      name: mount.name,
      type: mount.driver ?? mount.type,
      searchTerms: [mount.type, ?mount.source],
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
          mount.driver ?? mount.type,
          '${mount.usedBy.length} 个挂载关系',
          if (evidence?.incomplete ?? mount.type == 'volume') '待核实',
        ].join(' · '),
      ),
    );
  }
}

class _MountRow extends StatelessWidget {
  const _MountRow({required this.mount});

  final MountInfo mount;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: SectionCard(
        title: mount.name,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _KvRow(
              '类型',
              mount.type,
              valueWidget: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    mount.type == 'tmpfs'
                        ? Icons.memory_outlined
                        : Icons.folder_outlined,
                    size: 16,
                    color: GcmColors.textSecondary(context),
                  ),
                  const SizedBox(width: 6),
                  Text(mount.type, style: theme.textTheme.bodyMedium),
                ],
              ),
            ),
            if (mount.source != null)
              _KvRow(
                '主机路径',
                mount.source!,
                valueWidget: CopyValue(value: mount.source!),
              ),
            if (mount.driver case final driver?) _KvRow('驱动', driver),
            if (mount.nativeId case final id?)
              _KvRow('原生身份', id, valueWidget: CopyValue(value: id)),
            if (mount.usedBy.isNotEmpty)
              _KvRow('读写', mount.fullyReadOnly ? '只读' : '可写'),
            _KvRow('使用方', '${mount.usedBy.length} 个容器'),
            if (mount.usedBy.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '使用方',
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
                        child: CopyValue(value: usage.containerId),
                      ),
                      Expanded(
                        flex: 3,
                        child: CopyValue(value: usage.destination),
                      ),
                      SizedBox(
                        width: 48,
                        child: Text(
                          usage.readOnly ? 'ro' : 'rw',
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
    );
  }
}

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

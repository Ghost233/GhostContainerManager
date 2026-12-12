import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../../services/directory_registry.dart';
import '../../services/errors.dart';
import '../../services/kubernetes_service.dart';
import '../../services/project_cleanup.dart';
import '../../services/project_service.dart';
import '../../ui/colors.dart';
import '../../ui/text.dart';
import 'directory_cleanup_policy_dialog.dart';

class DirectoryCleanupPreviewDialog extends StatefulWidget {
  const DirectoryCleanupPreviewDialog({
    super.key,
    required this.service,
    this.kubernetes,
    this.selectDirectory,
    this.initialDirectory,
    this.initialMode = CleanupPreviewMode.history,
  });

  final ProjectService service;
  final KubernetesService? kubernetes;
  final Future<String?> Function()? selectDirectory;
  final String? initialDirectory;
  final CleanupPreviewMode initialMode;

  @override
  State<DirectoryCleanupPreviewDialog> createState() =>
      _DirectoryCleanupPreviewDialogState();
}

class _DirectoryCleanupPreviewDialogState
    extends State<DirectoryCleanupPreviewDialog> {
  static const _modeLabels = {
    CleanupPreviewMode.history: '历史清理',
    CleanupPreviewMode.workspace: '工作区清理',
    CleanupPreviewMode.deep: '深度清理',
  };

  String? _path;
  List<String>? _registeredPaths;
  String? _registeredPathsError;
  late CleanupPreviewMode _mode;
  Map<String, Object?>? _report;
  Map<String, Object?>? _powerReport;
  Map<String, Object?>? _volumePlan;
  Map<String, Object?>? _execution;
  Map<String, Object?>? _recheckReport;
  List<Map<String, Object?>>? _records;
  List<Map<String, Object?>>? _imageRecords;
  String? _error;
  bool _selecting = false;
  bool _loading = false;
  bool _showingApproval = false;

  bool get _busy => _selecting || _loading;

  @override
  void initState() {
    super.initState();
    _path = widget.initialDirectory;
    _mode = widget.initialMode;
    unawaited(_loadRegisteredDirectories());
  }

  Future<void> _loadRegisteredDirectories() async {
    try {
      final paths = await widget.service.registeredCleanupDirectories();
      if (mounted) setState(() => _registeredPaths = paths);
    } catch (error) {
      if (mounted) setState(() => _registeredPathsError = '读取已登记目录失败：$error');
    }
  }

  void _setPath(String path) {
    setState(() {
      _path = path;
      _report = null;
      _powerReport = null;
      _volumePlan = null;
      _execution = null;
      _recheckReport = null;
      _records = null;
      _imageRecords = null;
      _error = null;
    });
  }

  Future<void> _selectDirectory() async {
    if (_busy) return;
    setState(() => _selecting = true);
    try {
      final path =
          await (widget.selectDirectory?.call() ??
              getDirectoryPath(confirmButtonText: '选择管理目录'));
      if (!mounted || path == null) return;
      _setPath(path);
    } catch (error) {
      if (mounted) setState(() => _error = '选择目录失败：$error');
    } finally {
      if (mounted) setState(() => _selecting = false);
    }
  }

  Future<void> _preview() async {
    final path = _path;
    if (_busy || path == null) return;
    setState(() {
      _loading = true;
      _report = null;
      _error = null;
    });
    try {
      final report = await widget.service.previewDirectoryCleanup(
        path: path,
        mode: _mode,
        kubernetes: widget.kubernetes,
      );
      if (mounted) setState(() => _report = report);
    } catch (error) {
      if (mounted) setState(() => _error = '预览失败：$error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _prepareVolumePlan() async {
    final path = _path;
    if (_busy || path == null) return;
    setState(() {
      _loading = true;
      _volumePlan = null;
      _error = null;
    });
    try {
      final plan = await widget.service.planDeepCleanup(
        path: path,
        kubernetes: widget.kubernetes,
      );
      if (mounted) setState(() => _volumePlan = plan);
    } on GcmException catch (error) {
      if (mounted) setState(() => _error = '无法准备卷清理计划：${error.message}');
    } catch (_) {
      if (mounted) setState(() => _error = '无法准备卷清理计划，请重新检查。');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _confirmVolume(Map<String, Object?> volume) async {
    final path = _path;
    final planId = _volumePlan?['planId'];
    final id = volume['id'];
    if (_busy || path == null || planId is! String || id is! String) return;
    setState(() {
      _loading = true;
      _showingApproval = true;
      _error = null;
    });
    try {
      final approved = await showDialog<bool>(
        context: context,
        builder: (_) => _VolumeConfirmationDialog(volume: volume),
      );
      if (!mounted || approved != true) return;
      setState(() {
        _showingApproval = false;
        _volumePlan = null;
        _report = null;
        _execution = null;
        _recheckReport = null;
        _records = null;
        _imageRecords = null;
      });
      final result = await widget.service.executeProjectCleanup(
        path: path,
        planId: planId,
        approved: [id],
        confirmedVolume: id,
        source: RetainedCleanupSource.desktop,
      );
      if (mounted) setState(() => _execution = result);
    } on GcmException catch (error) {
      if (mounted) setState(() => _error = '卷清理未完成：${error.message}');
    } catch (_) {
      if (mounted) {
        setState(() => _error = '无法核实卷清理结果，请读取回收记录并重新准备计划。');
      }
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _showingApproval = false;
        });
      }
    }
  }

  List<Map<String, Object?>> get _retainedCandidates =>
      (_report?['confirmationRequired'] as List? ?? const [])
          .whereType<Map<String, Object?>>()
          .where((item) => item['action'] == 'removeStoppedContainer')
          .toList();

  List<Map<String, Object?>> get _workspaceCandidates =>
      (_report?['confirmationRequired'] as List? ?? const [])
          .whereType<Map<String, Object?>>()
          .where(
            (item) => const {
              'stopAndRemoveContainer',
              'removeStoppedContainer',
              'removeNetwork',
              'deleteImage',
            }.contains(item['action']),
          )
          .toList();

  Future<void> _approve({
    Map<String, Object?>? recheck,
    WorkspacePowerAction? power,
  }) async {
    final path = _path;
    if (_busy || path == null) return;
    final workspace = recheck == null && _mode == CleanupPreviewMode.workspace;
    final shown = (workspace ? _workspaceCandidates : _retainedCandidates)
        .map((item) => item['id'])
        .toSet();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final plan = power != null
          ? await widget.service.planWorkspacePower(
              path: path,
              action: power,
              kubernetes: widget.kubernetes,
            )
          : recheck ??
                (workspace
                    ? await widget.service.planWorkspaceRelease(
                        path: path,
                        kubernetes: widget.kubernetes,
                      )
                    : await widget.service.planRetainedContainerCleanup(path));
      if (!mounted) return;
      if (power != null) {
        setState(
          () => _powerReport = {
            'retained': plan['retained'],
            'unavailable': plan['unavailable'],
          },
        );
      }
      final candidates = (plan['candidates'] as List)
          .cast<Map<String, Object?>>()
          .where(
            (item) =>
                power != null || recheck != null || shown.contains(item['id']),
          )
          .toList();
      if (candidates.isEmpty) {
        setState(
          () => _error = switch (power) {
            WorkspacePowerAction.pause => '没有可以安全暂停的工作负载。',
            WorkspacePowerAction.resume => '本次运行没有可恢复的工作负载。可按当前配置启动所需服务。',
            null => '可批准的资源已变化，请重新预览。',
          },
        );
        return;
      }
      setState(() => _showingApproval = true);
      final approved = await showDialog<List<String>>(
        context: context,
        builder: (context) => _RetainedApprovalDialog(
          candidates: candidates,
          workspace: workspace,
          power: power,
          powerReport: power == null ? null : _powerReport,
        ),
      );
      if (!mounted || approved == null) return;
      setState(() => _showingApproval = false);
      final execution = await widget.service.executeProjectCleanup(
        path: path,
        planId: plan['planId'] as String,
        approved: approved,
        source: RetainedCleanupSource.desktop,
      );
      if (mounted) {
        setState(() {
          _report = null;
          _execution = execution;
          _recheckReport = null;
          _records = null;
          _imageRecords = null;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = power == null
              ? '无法执行清理。请核对回收记录并重新预览。'
              : '无法核实工作区${_powerLabel(power)}。请刷新并检查当前状态。',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _showingApproval = false;
        });
      }
    }
  }

  Future<void> _readRecords() async {
    final path = _path;
    if (_busy || path == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final records = await widget.service.retainedCleanupRecords(path);
      final observed = [
        for (final record in records.take(50))
          await widget.service.observeRetainedCleanupRecord(
            record,
            kubernetes: widget.kubernetes,
          ),
      ];
      final imageRecords = await widget.service.imageHistoryRecords(path);
      if (mounted) {
        setState(() {
          _records = observed;
          _imageRecords = imageRecords;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = '无法读取回收记录。');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _recheck(String planId) async {
    final path = _path;
    if (_busy || path == null) return;
    setState(() {
      _loading = true;
      _recheckReport = null;
      _error = null;
    });
    try {
      final report = await widget.service.recheckRetainedCleanup(
        path: path,
        planId: planId,
        kubernetes: widget.kubernetes,
      );
      if (mounted) setState(() => _recheckReport = report);
    } catch (_) {
      if (mounted) setState(() => _error = '无法重查此计划的回收结果。');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final path = _report?['path'] as String? ?? _path;
    final report = _report;
    final error = _error;
    final registeredPaths = _registeredPaths;
    final registeredPathsError = _registeredPathsError;
    final recheck = _recheckReport;
    final volumePlan = _volumePlan;
    final recheckPlans = <String>{
      if (_execution case {'planId': final String id}
          when _execution?['workspaceAction'] == null &&
              _execution?['volumes'] == null)
        if ([
          'pending',
          'failed',
        ].any((key) => (_execution?[key] as List?)?.isNotEmpty ?? false))
          id,
    };
    final directoryStatus = switch (report?['directoryStatus']) {
      'missing' => '目录已不存在，以下仍显示已登记资源。',
      'identityChanged' => '目录身份已变化，以下仍显示原有登记。',
      'identityUnverified' => '无法核实当前目录与历史登记是否为同一目录。相关资源保留。',
      _ => null,
    };
    return AlertDialog(
      title: const Text('目录清理预览'),
      scrollable: true,
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('只读预览 · 查看候选资源与数据影响', style: theme.textTheme.bodySmall),
            const SizedBox(height: 12),
            Text('管理目录', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            if (registeredPathsError != null)
              SelectableText(
                registeredPathsError,
                style: theme.textTheme.bodySmall,
              )
            else if (registeredPaths == null)
              const Text('正在读取已登记目录…')
            else if (registeredPaths.isNotEmpty) ...[
              DropdownButton<String>(
                hint: const Text('选择已登记目录'),
                isExpanded: true,
                items: [
                  for (final directory in registeredPaths)
                    DropdownMenuItem<String>(
                      value: directory,
                      child: Tooltip(
                        message: directory,
                        child: Text(
                          directory,
                          style: monoTextStyle(context),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                ],
                onChanged: _busy
                    ? null
                    : (directory) {
                        if (directory != null) _setPath(directory);
                      },
              ),
              const SizedBox(height: 8),
            ],
            OutlinedButton.icon(
              onPressed: _busy ? null : _selectDirectory,
              icon: const Icon(Icons.folder_open, size: 16),
              label: const Text('选择目录…'),
            ),
            if (path != null) ...[
              const SizedBox(height: 8),
              SelectableText(path, style: monoTextStyle(context)),
              OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => showDialog<void>(
                        context: context,
                        builder: (context) => DirectoryCleanupPolicyDialog(
                          path: path,
                          service: widget.service,
                        ),
                      ),
                child: const Text('目录策略…'),
              ),
            ],
            if (directoryStatus != null) ...[
              const SizedBox(height: 8),
              Text(directoryStatus, style: theme.textTheme.bodySmall),
            ],
            const SizedBox(height: 16),
            Text('清理模式', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final option in _modeLabels.entries)
                  ChoiceChip(
                    label: Text(option.value),
                    selected: _mode == option.key,
                    onSelected: _busy
                        ? null
                        : (selected) {
                            if (!selected) return;
                            setState(() {
                              _mode = option.key;
                              _report = null;
                              _powerReport = null;
                              _volumePlan = null;
                              _error = null;
                            });
                          },
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  onPressed: _busy || path == null ? null : _preview,
                  child: const Text('生成预览'),
                ),
                if (_mode == CleanupPreviewMode.deep && path != null)
                  OutlinedButton(
                    onPressed: _busy ? null : _prepareVolumePlan,
                    child: const Text('准备卷清理计划'),
                  ),
                if (_mode == CleanupPreviewMode.history &&
                    _retainedCandidates.isNotEmpty)
                  OutlinedButton(
                    onPressed: _busy ? null : _approve,
                    child: const Text('选择要回收的容器…'),
                  ),
                if (_mode == CleanupPreviewMode.workspace &&
                    _workspaceCandidates.isNotEmpty)
                  OutlinedButton(
                    onPressed: _busy ? null : _approve,
                    child: const Text('选择要释放的资源…'),
                  ),
                if (_mode == CleanupPreviewMode.workspace && path != null)
                  for (final action in WorkspacePowerAction.values)
                    OutlinedButton(
                      onPressed: _busy ? null : () => _approve(power: action),
                      child: Text('${_powerLabel(action)}工作区…'),
                    ),
                if (_mode == CleanupPreviewMode.history &&
                    registeredPaths != null &&
                    registeredPaths.isNotEmpty)
                  OutlinedButton(
                    onPressed: _busy
                        ? null
                        : () => showDialog<void>(
                            context: context,
                            builder: (_) => _HistoryBatchDialog(
                              service: widget.service,
                              paths: registeredPaths,
                            ),
                          ),
                    child: const Text('跨目录历史清理…'),
                  ),
                if (path != null)
                  OutlinedButton(
                    onPressed: _busy ? null : _readRecords,
                    child: const Text('读取回收记录'),
                  ),
              ],
            ),
            if (_loading && !_showingApproval) const LinearProgressIndicator(),
            if (error != null) ...[
              const SizedBox(height: 12),
              SelectableText(
                error,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
            if (_mode == CleanupPreviewMode.deep && volumePlan != null) ...[
              const SizedBox(height: 24),
              Text('卷清理计划', style: theme.textTheme.titleSmall),
              if (volumePlan['error'] case final String error)
                Text(_batchError(error)),
              if (volumePlan['candidates'] case final List<Object?> candidates)
                if (candidates.isEmpty)
                  const Text('没有可批准的数据卷。')
                else
                  for (final candidate in candidates)
                    if (candidate case final Map<String, Object?> volume)
                      OutlinedButton(
                        onPressed:
                            _busy ||
                                volumePlan['planId'] is! String ||
                                volume['id'] is! String
                            ? null
                            : () => _confirmVolume(volume),
                        child: Text(
                          '核对并确认 ${volume['reference'] ?? volume['id']}…',
                        ),
                      ),
              CleanupPreviewResults(
                report: {...volumePlan}..remove('candidates'),
              ),
            ],
            if (report != null) ...[
              const SizedBox(height: 24),
              CleanupPreviewResults(report: report),
            ],
            if (_execution case final execution?) ...[
              const SizedBox(height: 24),
              Text(switch (execution['workspaceAction']) {
                'pause' => '暂停结果',
                'resume' => '恢复结果',
                _ when execution['volumes'] is List => '卷清理结果',
                _ => '回收结果',
              }, style: theme.textTheme.titleSmall),
              if (execution['volumes'] case final List<Object?> volumes
                  when volumes.isNotEmpty)
                for (final volume in volumes.whereType<Map<String, Object?>>())
                  _VolumeOutcome(volume: volume)
              else
                _CleanupOutcome(execution: execution),
              for (final plan in recheckPlans)
                OutlinedButton(
                  onPressed: _busy ? null : () => _recheck(plan),
                  child: const Text('重查此计划'),
                ),
            ],
            if (_powerReport case final powerReport?)
              CleanupPreviewResults(report: powerReport),
            if (recheck != null) ...[
              const SizedBox(height: 24),
              Text('重查结果', style: theme.textTheme.titleSmall),
              if (recheck['planId'] != null)
                OutlinedButton(
                  onPressed: _busy ? null : () => _approve(recheck: recheck),
                  child: const Text('选择要重新批准的容器…'),
                )
              else
                const Text('没有可重新批准的失败项。'),
              for (final row
                  in (recheck['records'] as List).cast<Map<String, Object?>>())
                CleanupPreviewItem(
                  item: {
                    ...row,
                    'identity': row['id'],
                    'reasons': [
                      switch (row['progress']) {
                        'alreadyAbsent'
                            when row['reconciliation'] == 'deferred' =>
                          '原生容器已不存在，原登记未结算',
                        'alreadyAbsent' => '原生容器已不存在',
                        'accepted' => '已受理，容器仍存在',
                        'deleting' => '仍在删除',
                        'submissionUnverified' => '提交结果未确认，容器仍存在',
                        'drifted' => '条件已变化，继续保留',
                        _ => '读回不可用',
                      },
                    ],
                  },
                ),
            ],
            if (_records case final records?) ...[
              const SizedBox(height: 24),
              Text('最近回收记录', style: theme.textTheme.titleSmall),
              if (records.isEmpty && (_imageRecords?.isEmpty ?? true))
                const Text('暂无回收记录'),
              for (final image
                  in _imageRecords ?? const <Map<String, Object?>>[])
                CleanupPreviewItem(
                  item: {
                    ...image,
                    'identity': image['imageId'],
                    'reason': switch (image['result']) {
                      'deleted' => '镜像 ID 已不存在',
                      'tagRemoved' => '已移除标签，镜像仍存在',
                      'pending' => '删除后待核对',
                      'retained' => '已保留',
                      _ => '回收失败',
                    },
                    'reasons': [image['reason'], '${image['time']} · A 级自动回收'],
                  },
                ),
              for (final record in records) ...[
                if (record['workspaceKind'] == 'volume') ...[
                  _VolumeOutcome(volume: record),
                  SelectableText('${record['time']} · ${record['source']}'),
                ] else
                  CleanupPreviewItem(
                    item: {
                      ...record,
                      'identity': record['id'],
                      'reason': '${record['status']} · ${record['reason']}',
                      'reasons': [
                        if (record['workspaceKind'] case final String kind)
                          switch (kind) {
                            'network' => 'B 级网络释放',
                            'image' => 'B 级镜像释放',
                            'kubernetes' => 'B 级 Kubernetes 对象释放',
                            _ => 'B 级容器释放',
                          },
                        '${record['time']} · ${record['source']}',
                        if (record['observation'] case final String observation)
                          switch (observation) {
                            'present' => '读回：原生 ID 仍存在',
                            'absent' => '读回：原生 ID 已不存在',
                            _ => '读回不可用',
                          },
                        if (record['finalizers']
                            case final List<Object?> finalizers)
                          if (finalizers.isNotEmpty)
                            'Finalizer：${finalizers.join(', ')}',
                      ],
                    },
                  ),
                if (record['status'] == 'failed' ||
                    record['status'] == 'submitted' ||
                    record['status'] == 'pending')
                  if (record['workspaceKind'] != 'volume')
                    if (recheckPlans.add(record['planId'] as String))
                      OutlinedButton(
                        onPressed: _busy
                            ? null
                            : () => _recheck(record['planId'] as String),
                        child: const Text('重查此计划'),
                      ),
              ],
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

class _VolumeConfirmationDialog extends StatelessWidget {
  const _VolumeConfirmationDialog({required this.volume});

  final Map<String, Object?> volume;

  bool get _isClaim => volume['action'] == 'deletePersistentVolumeClaim';

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(_isClaim ? '确认删除单个 PVC' : '确认删除单个数据卷'),
    scrollable: true,
    content: SizedBox(
      width: 480,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CleanupPreviewItem(
            item: {...volume}
              ..remove('references')
              ..remove('dataEffect'),
          ),
          if (volume['engine'] case final Object engine)
            SelectableText('运行时：$engine'),
          if (volume['engineId'] case final String engineId)
            SelectableText('引擎身份：$engineId', style: monoTextStyle(context)),
          SelectableText('当前挂载及引用：${_volumeDetail(volume['references'])}'),
          if (volume['previousMounts'] case final List<Object?> mounts
              when mounts.isNotEmpty)
            SelectableText('历史挂载方：${_volumeDetail(mounts)}'),
          SelectableText(
            '快照：${_volumeDetail(volume['snapshots'] ?? volume['snapshot'])}',
          ),
          SelectableText('可恢复性：${_volumeDetail(volume['recoverability'])}'),
          if (volume['pvc'] case final Object pvc)
            SelectableText('PVC：${_volumeDetail(pvc)}'),
          if (volume['pv'] case final Object pv)
            SelectableText('PV：${_volumeDetail(pv)}'),
          if (volume['reclaimPolicy'] case final Object policy)
            SelectableText('回收策略：$policy'),
          SelectableText('数据影响：${_volumeDetail(volume['dataEffect'])}'),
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
          foregroundColor: Theme.of(context).colorScheme.onError,
        ),
        onPressed: () => Navigator.of(context).pop(true),
        child: Text(_isClaim ? '删除此 PVC' : '删除此卷'),
      ),
    ],
  );
}

String _volumeDetail(Object? value) => switch (value) {
  null || 'unknown' => '未知',
  'unverified' => '未经核实',
  'persistentVolumeRetainPolicy' => '删除 PVC，保留 PV 及其数据。',
  'identityChanged' || 'changed' => '原生身份已变化',
  'retained' => '已保留',
  'providerDataUnverified' => '无法独立核实存储后端数据',
  'unavailable' => '无法检查',
  'present' => '仍存在',
  'absent' => '已不存在',
  'deleting' => '仍在删除',
  List<Object?> values => values.isEmpty ? '无' : values.join('、'),
  Map<String, Object?> fields => [
    for (final entry in fields.entries)
      '${switch (entry.key) {
        'reference' => '名称',
        'identity' => '身份',
        'observation' || 'status' => '状态',
        'uid' => 'UID',
        'namespace' => '命名空间',
        'phase' => '阶段',
        'reason' => '原因',
        'reclaimPolicy' => '回收策略',
        'finalizers' => 'Finalizer',
        _ => entry.key,
      }} ${_volumeDetail(entry.value)}',
  ].join(' · '),
  _ => value.toString(),
};

class _VolumeOutcome extends StatelessWidget {
  const _VolumeOutcome({required this.volume});

  final Map<String, Object?> volume;

  @override
  Widget build(BuildContext context) {
    final status = switch (volume['status']) {
      'deleted' => '已删除',
      'alreadyAbsent' => '已不存在',
      'submitted' || 'accepted' => '已受理',
      'pending' || 'deleting' => '等待删除完成',
      'denied' || 'protected' || 'skipped' => '已保留',
      'drifted' => '条件已变化',
      'failed' => '失败',
      _ => '状态未知',
    };
    final readback = volume['volumeResult'] ?? volume['observation'];
    const labels = {
      'volume': '卷',
      'pvc': 'PVC',
      'pv': 'PV',
      'data': '数据',
      'snapshot': '快照',
      'finalizers': 'Finalizer',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SelectableText(
          '${volume['reference'] ?? volume['id']}',
          style: monoTextStyle(context),
        ),
        SelectableText('执行结果：$status'),
        if (volume['reason'] case final String reason)
          SelectableText('原因：$reason'),
        if (readback case final Map<String, Object?> observed
            when labels.keys.any(observed.containsKey)) ...[
          for (final entry in labels.entries)
            if (observed.containsKey(entry.key))
              SelectableText(
                '实际读回 · ${entry.value}：${_volumeDetail(observed[entry.key])}',
              ),
        ] else
          const Text('实际读回：无法检查'),
      ],
    );
  }
}

class _HistoryBatchDialog extends StatefulWidget {
  const _HistoryBatchDialog({required this.service, required this.paths});

  final ProjectService service;
  final List<String> paths;

  @override
  State<_HistoryBatchDialog> createState() => _HistoryBatchDialogState();
}

class _HistoryBatchDialogState extends State<_HistoryBatchDialog> {
  final _selected = <String>{};
  List<Map<String, Object?>>? _results;
  bool _busy = false;
  bool _showingApproval = false;
  String? _error;

  Future<void> _preview() async {
    setState(() {
      _busy = true;
      _error = null;
      _results = null;
    });
    try {
      final groups = await widget.service.planCleanupHistoryBatch(
        _selected.toList(),
      );
      if (!mounted) return;
      setState(() => _showingApproval = true);
      final approved = await showDialog<List<String>>(
        context: context,
        builder: (_) => _RetainedApprovalDialog(groups: groups),
      );
      if (!mounted || approved == null) return;
      setState(() => _showingApproval = false);
      final chosen = approved.toSet();
      final selection = <CleanupHistoryApproval>[];
      for (final group in groups) {
        final ids = _batchCandidates(group)
            .map((item) => item['id'] as String)
            .where(chosen.contains)
            .toList();
        if (ids.isNotEmpty) {
          selection.add((
            path: group['path'] as String,
            planId: group['planId'] as String,
            approved: ids,
          ));
        }
      }
      final results = await widget.service.executeCleanupHistoryBatch(
        selection,
        source: RetainedCleanupSource.desktop,
      );
      if (mounted) setState(() => _results = results);
    } catch (_) {
      if (mounted) setState(() => _error = '无法完成历史回收，请核对回收记录并重新预览。');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _showingApproval = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('跨目录历史清理'),
      scrollable: true,
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('选择要检查的管理目录。只回收符合条件的 A 级留存容器。'),
            for (final path in widget.paths)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(path, style: monoTextStyle(context)),
                value: _selected.contains(path),
                onChanged: _busy
                    ? null
                    : (selected) => setState(() {
                        if (selected == true) {
                          _selected.add(path);
                        } else {
                          _selected.remove(path);
                        }
                      }),
              ),
            if (_busy && !_showingApproval) const LinearProgressIndicator(),
            if (_error case final error?)
              Text(error, style: TextStyle(color: theme.colorScheme.error)),
            if (_results case final results?) ...[
              Text('逐目录回收结果', style: theme.textTheme.titleSmall),
              for (final result in results) ...[
                SelectableText(
                  result['path'] as String,
                  style: monoTextStyle(context),
                ),
                _CleanupOutcome(execution: result),
              ],
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
        FilledButton(
          onPressed: _busy || _selected.isEmpty ? null : _preview,
          child: const Text('预览历史候选'),
        ),
      ],
    );
  }
}

List<Map<String, Object?>> _batchCandidates(Map<String, Object?> group) =>
    (group['candidates'] as List? ?? const []).cast<Map<String, Object?>>();

String _batchError(String code) => switch (code) {
  'CONFLICT' => '计划已失效或目录已变化，请重新预览。',
  'PERMISSION_DENIED' => '目录历史回收当前不可用。',
  'INVALID_ARGUMENT' || 'NOT_FOUND' => '无法核实已登记目录。',
  _ => '无法核对此目录，请查看回收记录。',
};

class _CleanupOutcome extends StatelessWidget {
  const _CleanupOutcome({required this.execution});

  final Map<String, Object?> execution;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (execution['error'] case final String error) Text(_batchError(error)),
      for (final (key, label) in [
        ('changed', execution['workspaceAction'] == 'pause' ? '已暂停' : '已恢复'),
        ('deleted', '已删除'),
        ('alreadyAbsent', '已不存在'),
        ('pending', '待核对'),
        ('skipped', '已跳过'),
        ('failed', '失败'),
      ])
        if (execution[key] case final List items when items.isNotEmpty) ...[
          Text('$label（${items.length}）'),
          for (final item in items)
            if (key == 'changed' && item is Map<String, Object?>)
              CleanupPreviewItem(
                item: {...item}
                  ..remove('action')
                  ..remove('reason')
                  ..remove('reasons'),
              )
            else
              SelectableText(
                item is Map
                    ? '${item['id']} · ${item['reason'] ?? item['error']}'
                    : '$item',
                style: monoTextStyle(context),
              ),
        ],
    ],
  );
}

class _RetainedApprovalDialog extends StatefulWidget {
  const _RetainedApprovalDialog({
    this.candidates = const [],
    this.groups,
    this.workspace = false,
    this.power,
    this.powerReport,
  });

  final List<Map<String, Object?>> candidates;
  final List<Map<String, Object?>>? groups;
  final bool workspace;
  final WorkspacePowerAction? power;
  final Map<String, Object?>? powerReport;

  @override
  State<_RetainedApprovalDialog> createState() =>
      _RetainedApprovalDialogState();
}

class _RetainedApprovalDialogState extends State<_RetainedApprovalDialog> {
  final _selected = <String>{};

  Widget _candidate(BuildContext context, Map<String, Object?> item) {
    final id = item['id'] as String;
    return CheckboxListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(item['reference'] as String),
      subtitle: Text(
        [
          id,
          if (_actionLabel(item['action']) case final String action)
            '拟议操作：$action',
          if (item['dependsOn'] case final List dependencies
              when dependencies.isNotEmpty)
            '依赖：${dependencies.join("、")}',
          if (item['references'] case final List references
              when references.isNotEmpty)
            '相关引用：${references.join('、')}',
          if (item['dataEffect'] case final Object effect) '数据影响：$effect',
          if (item['originalReplicas'] case final int count) '原副本数：$count',
        ].join('\n'),
        style: monoTextStyle(context),
      ),
      value: _selected.contains(id),
      onChanged: (selected) => setState(() {
        if (selected == true) {
          _selected.add(id);
        } else {
          _selected.remove(id);
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final groups = widget.groups;
    final power = widget.power;
    final bulkCandidates = groups != null
        ? groups.expand(_batchCandidates)
        : widget.workspace || power != null
        ? widget.candidates
        : const <Map<String, Object?>>[];
    return AlertDialog(
      title: Text(
        groups != null
            ? '批准跨目录历史清理'
            : power != null
            ? '批准${_powerLabel(power)}工作区'
            : widget.workspace
            ? '批准释放工作区资源'
            : '批准回收留存容器',
      ),
      scrollable: true,
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (bulkCandidates.isNotEmpty)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => setState(() {
                    _selected.addAll(
                      bulkCandidates.map((item) => item['id'] as String),
                    );
                  }),
                  child: const Text('全选候选'),
                ),
              ),
            for (final item in widget.candidates) _candidate(context, item),
            if (power == WorkspacePowerAction.pause)
              const Text('只在本次运行中保留可恢复的对象和原副本数。'),
            if (widget.powerReport case final report?)
              CleanupPreviewResults(report: report),
            if (groups != null) ...[
              for (final group in groups) ...[
                SelectableText(
                  group['path'] as String,
                  style: monoTextStyle(context),
                ),
                if (group['error'] case final String error)
                  Text(_batchError(error))
                else ...[
                  if (_batchCandidates(group).isEmpty) const Text('无可批准的历史候选。'),
                  for (final item in _batchCandidates(group))
                    _candidate(context, item),
                  if (group['retained'] case final List retained
                      when retained.isNotEmpty)
                    CleanupPreviewResults(report: {'retained': retained}),
                ],
              ],
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('暂时保留'),
        ),
        FilledButton(
          style: power != null
              ? null
              : FilledButton.styleFrom(
                  backgroundColor: colors.error,
                  foregroundColor: colors.onError,
                ),
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.of(context).pop(_selected.toList()),
          child: Text(
            '${power == null ? '回收' : _powerLabel(power)}已选（${_selected.length}）',
          ),
        ),
      ],
    );
  }
}

class CleanupPreviewResults extends StatelessWidget {
  const CleanupPreviewResults({super.key, required this.report});

  static const _groupLabels = {
    'candidates': '清理候选',
    'retained': '保留',
    'confirmationRequired': '需要明确确认',
    'unavailable': '无法检查',
    'unassociated': '未关联',
  };

  final Map<String, Object?> report;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final group in _groupLabels.entries)
          if (report[group.key] case final List<Object?> rows)
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
              initiallyExpanded: rows.isNotEmpty,
              title: Text(
                '${group.value}（${rows.length}）',
                style: theme.textTheme.titleSmall,
              ),
              children: [
                for (final row in rows)
                  if (row case final Map<String, Object?> item)
                    CleanupPreviewItem(item: item),
                if (rows.isEmpty) const Text('无'),
              ],
            ),
      ],
    );
  }
}

String _powerLabel(WorkspacePowerAction action) => switch (action) {
  WorkspacePowerAction.pause => '暂停',
  WorkspacePowerAction.resume => '恢复',
};

String? _actionLabel(Object? action) => switch (action) {
  'delete' => '删除',
  'stopAndRemoveContainer' => '停止并移除容器',
  'removeStoppedContainer' => '移除已退出容器',
  'removeNetwork' => '移除网络',
  'deleteImage' => '删除镜像',
  'removeVolume' => '删除 Docker 数据卷',
  'deletePersistentVolumeClaim' => '删除 PVC',
  'stopContainer' => '停止此容器',
  'startContainer' => '启动此容器',
  'scaleDeploymentToZero' => '将 Deployment 缩至零副本',
  'restoreDeploymentReplicas' => '将 Deployment 恢复到原副本数',
  _ => null,
};

class CleanupPreviewItem extends StatelessWidget {
  const CleanupPreviewItem({super.key, required this.item});

  final Map<String, Object?> item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final identifiers = <Object?>{
      item['reference'],
      item['identity'],
      item['path'],
    }.nonNulls;
    final reasons = <Object?>{
      item['reason'],
      if (item['reasons'] case final List<Object?> reasons) ...reasons,
    }.nonNulls;
    final details = [
      if (item['kind'] case final Object kind) '类型：$kind',
      if (item['originalReplicas'] case final int count) '原副本数：$count',
      if (item['desiredReplicas'] case final int count) '期望副本数：$count',
      if (item['replicas'] case final int count) '当前副本数：$count',
      if (item['readyReplicas'] case final int count) '就绪副本数：$count',
      if (item['namespace'] case final String namespace) '命名空间：$namespace',
      if (item['namespaceUid'] case final String uid) '命名空间 UID：$uid',
      if (item['targetId'] case final String target) '目标：$target',
      if (_actionLabel(item['action']) case final String action) '拟议操作：$action',
      if (item['dependsOn'] case final List dependencies
          when dependencies.isNotEmpty)
        '依赖：${dependencies.join("、")}',
      if (item['dataEffect'] case final Object effect) '数据影响：$effect',
      ...reasons.map(cleanupReasonLabel),
      if (item['references'] case final List<Object?> references
          when references.isNotEmpty)
        '相关引用：${references.join('、')}',
      if (item['cascade'] case final List<Object?> cascade
          when cascade.isNotEmpty)
        '级联影响：${cascade.join('、')}',
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: SelectionArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final id in identifiers)
              Text(id.toString(), style: monoTextStyle(context)),
            for (final detail in details)
              Text(detail, style: theme.textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}

String cleanupReasonLabel(Object reason) {
  final label = switch (reason) {
    'verifiedReplacement' => '已核对替代版本与引用',
    'dependency' => '仍有依赖引用',
    'persistentData' => '持久数据受保护',
    'identityChanged' => '原生身份已变化',
    'inventoryIncomplete' => '资源盘点不完整',
    'builtin' => 'Docker 内置网络',
    'keep' => '资源已显式保留',
    'containerReference' || 'attachedContainer' => '仍有容器引用',
    'pausedThisRun' => '本次运行已暂停，保留恢复所需资源',
    'longTermRetention' => '管理目录已设置长期保留',
    'deletePending' => '删除操作尚待核实',
    'operationPending' => '仍有操作待处理',
    'attachmentsUnverified' => '网络关联尚未核实',
    'identityUnverified' || 'ownershipUnverified' => '资源身份或归属尚未核实',
    'replacementUnverified' => '尚未核实替代版本',
    'composeImageReference' ||
    'composeNetworkReference' ||
    'composeVolumeReference' => '仍有 Compose 配置引用',
    'kubernetesTemplateImage' => 'Kubernetes 工作负载模板引用',
    'kubernetesNeverImage' => 'Kubernetes 使用禁止拉取策略的镜像',
    'kubernetesPodImageId' => 'Kubernetes 实例正在引用镜像',
    'kubernetesRollbackImage' => 'Kubernetes 回滚版本引用',
    _ => null,
  };
  return label == null ? reason.toString() : '$label（$reason）';
}

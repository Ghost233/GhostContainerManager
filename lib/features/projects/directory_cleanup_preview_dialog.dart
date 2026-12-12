import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../../services/directory_registry.dart';
import '../../services/kubernetes_service.dart';
import '../../services/project_cleanup.dart';
import '../../services/project_service.dart';
import '../../ui/text.dart';
import 'directory_cleanup_policy_dialog.dart';

class DirectoryCleanupPreviewDialog extends StatefulWidget {
  const DirectoryCleanupPreviewDialog({
    super.key,
    required this.service,
    this.kubernetes,
    this.selectDirectory,
    this.initialDirectory,
  });

  final ProjectService service;
  final KubernetesService? kubernetes;
  final Future<String?> Function()? selectDirectory;
  final String? initialDirectory;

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
  CleanupPreviewMode _mode = CleanupPreviewMode.history;
  Map<String, Object?>? _report;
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

  List<Map<String, Object?>> get _retainedCandidates =>
      (_report?['confirmationRequired'] as List? ?? const [])
          .whereType<Map<String, Object?>>()
          .where((item) => item['action'] == 'removeStoppedContainer')
          .toList();

  Future<void> _approve({Map<String, Object?>? recheck}) async {
    final path = _path;
    if (_busy || path == null) return;
    final shown = _retainedCandidates.map((item) => item['id']).toSet();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final plan =
          recheck ?? await widget.service.planRetainedContainerCleanup(path);
      if (!mounted) return;
      final candidates = (plan['candidates'] as List)
          .cast<Map<String, Object?>>()
          .where((item) => recheck != null || shown.contains(item['id']))
          .toList();
      if (candidates.isEmpty) {
        setState(() => _error = '可批准的容器已变化，请重新预览。');
        return;
      }
      setState(() => _showingApproval = true);
      final approved = await showDialog<List<String>>(
        context: context,
        builder: (context) => _RetainedApprovalDialog(candidates: candidates),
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
      if (mounted) setState(() => _error = '无法执行清理。请核对回收记录并重新预览。');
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
          await widget.service.observeRetainedCleanupRecord(record),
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
    final recheckPlans = <String>{
      if (_execution case {'planId': final String id})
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
                if (_mode == CleanupPreviewMode.history &&
                    _retainedCandidates.isNotEmpty)
                  OutlinedButton(
                    onPressed: _busy ? null : _approve,
                    child: const Text('选择要回收的容器…'),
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
            if (report != null) ...[
              const SizedBox(height: 24),
              _PreviewResults(report: report),
            ],
            if (_execution case final execution?) ...[
              const SizedBox(height: 24),
              Text('回收结果', style: theme.textTheme.titleSmall),
              for (final (key, label) in [
                ('deleted', '已删除'),
                ('alreadyAbsent', '已不存在'),
                ('pending', '待核对'),
                ('skipped', '已跳过'),
                ('failed', '失败'),
              ])
                if (execution[key] case final List items
                    when items.isNotEmpty) ...[
                  Text('$label（${items.length}）'),
                  for (final item in items)
                    SelectableText(
                      item is Map
                          ? '${item['id']} · ${item['reason'] ?? item['error']}'
                          : '$item',
                      style: monoTextStyle(context),
                    ),
                ],
              for (final plan in recheckPlans)
                OutlinedButton(
                  onPressed: _busy ? null : () => _recheck(plan),
                  child: const Text('重查此计划'),
                ),
            ],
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
                _PreviewItem(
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
                _PreviewItem(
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
                    'reasons': [
                      if (image['reason'] == 'verifiedReplacement')
                        '已核对替代版本与引用'
                      else
                        image['reason'],
                      '${image['time']} · A 级自动回收',
                    ],
                  },
                ),
              for (final record in records) ...[
                _PreviewItem(
                  item: {
                    ...record,
                    'identity': record['id'],
                    'reason': '${record['status']} · ${record['reason']}',
                    'reasons': [
                      '${record['time']} · ${record['source']}',
                      if (record['observation'] case final String observation)
                        switch (observation) {
                          'present' => '读回：原生 ID 仍存在',
                          'absent' => '读回：原生 ID 已不存在',
                          _ => '读回不可用',
                        },
                    ],
                  },
                ),
                if (record['status'] == 'failed' ||
                    record['status'] == 'submitted' ||
                    record['status'] == 'pending')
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

class _RetainedApprovalDialog extends StatefulWidget {
  const _RetainedApprovalDialog({required this.candidates});

  final List<Map<String, Object?>> candidates;

  @override
  State<_RetainedApprovalDialog> createState() =>
      _RetainedApprovalDialogState();
}

class _RetainedApprovalDialogState extends State<_RetainedApprovalDialog> {
  final _selected = <String>{};

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('批准回收留存容器'),
      scrollable: true,
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final item in widget.candidates)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(item['reference'] as String),
                subtitle: Text(
                  '${item['id']}\n${item['dataEffect']}',
                  style: monoTextStyle(context),
                ),
                value: _selected.contains(item['id']),
                onChanged: (selected) => setState(() {
                  final id = item['id'] as String;
                  if (selected == true) {
                    _selected.add(id);
                  } else {
                    _selected.remove(id);
                  }
                }),
              ),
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
          style: FilledButton.styleFrom(
            backgroundColor: colors.error,
            foregroundColor: colors.onError,
          ),
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.of(context).pop(_selected.toList()),
          child: Text('回收已选（${_selected.length}）'),
        ),
      ],
    );
  }
}

class _PreviewResults extends StatelessWidget {
  const _PreviewResults({required this.report});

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
                    _PreviewItem(item: item),
                if (rows.isEmpty) const Text('无'),
              ],
            ),
      ],
    );
  }
}

class _PreviewItem extends StatelessWidget {
  const _PreviewItem({required this.item});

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
      if (item['namespace'] case final String namespace) '命名空间：$namespace',
      if (item['namespaceUid'] case final String uid) '命名空间 UID：$uid',
      if (item['targetId'] case final String target) '目标：$target',
      if (item['action'] case 'delete') '拟议操作：删除',
      if (item['action'] case 'removeStoppedContainer') '拟议操作：移除已退出容器',
      if (item['dataEffect'] case final Object effect) '数据影响：$effect',
      ...reasons.map((reason) => reason.toString()),
      if (item['references'] case final List<Object?> references
          when references.isNotEmpty)
        '相关引用：${references.join('、')}',
      if (item['cascade'] case final List<Object?> cascade
          when cascade.isNotEmpty)
        '级联影响：${cascade.join('、')}',
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final id in identifiers)
            SelectableText(id.toString(), style: monoTextStyle(context)),
          for (final detail in details)
            SelectableText(detail, style: theme.textTheme.bodySmall),
        ],
      ),
    );
  }
}

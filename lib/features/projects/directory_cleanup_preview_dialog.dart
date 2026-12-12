import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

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
  String? _error;
  bool _selecting = false;
  bool _loading = false;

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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final path = _report?['path'] as String? ?? _path;
    final report = _report;
    final error = _error;
    final registeredPaths = _registeredPaths;
    final registeredPathsError = _registeredPathsError;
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
            FilledButton(
              onPressed: _busy || path == null ? null : _preview,
              child: Text(_loading ? '正在预览…' : '生成预览'),
            ),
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

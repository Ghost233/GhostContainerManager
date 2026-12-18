/// 清理审批操作栏、内联勾选审批区、跨目录 A 级批量区与 C 级单卷二次确认弹窗。
library;

import 'package:flutter/material.dart';

import '../../services/directory_registry.dart';
import '../../services/project_cleanup.dart';
import '../../services/project_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/text.dart';
import 'cleanup_candidate_list.dart';
import 'cleanup_labels.dart';
import 'cleanup_result_view.dart';

/// 清理预览顶部操作栏（根据当前模式与可用候选展示对应动作）。
class CleanupApprovalBar extends StatelessWidget {
  const CleanupApprovalBar({
    super.key,
    required this.mode,
    required this.hasPath,
    required this.busy,
    required this.retainedCount,
    required this.workspaceCount,
    required this.showCrossDirectoryBatch,
    required this.showRecordsButton,
    required this.onPreview,
    required this.onPrepareVolumePlan,
    required this.onApproveRetained,
    required this.onApproveWorkspace,
    required this.onWorkspacePower,
    required this.onOpenHistoryBatch,
    required this.onReadRecords,
  });

  final CleanupPreviewMode mode;
  final bool hasPath;
  final bool busy;
  final int retainedCount;
  final int workspaceCount;
  final bool showCrossDirectoryBatch;
  final bool showRecordsButton;
  final VoidCallback onPreview;
  final VoidCallback onPrepareVolumePlan;
  final VoidCallback onApproveRetained;
  final VoidCallback onApproveWorkspace;
  final ValueChanged<WorkspacePowerAction> onWorkspacePower;
  final VoidCallback onOpenHistoryBatch;
  final VoidCallback onReadRecords;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        FilledButton(
          onPressed: busy || !hasPath ? null : onPreview,
          child: const Text('生成预览'),
        ),
        if (mode == CleanupPreviewMode.deep && hasPath)
          OutlinedButton(
            onPressed: busy ? null : onPrepareVolumePlan,
            child: const Text('准备卷清理计划'),
          ),
        if (mode == CleanupPreviewMode.history && retainedCount > 0)
          OutlinedButton(
            onPressed: busy ? null : onApproveRetained,
            child: const Text('选择要回收的容器…'),
          ),
        if (mode == CleanupPreviewMode.workspace && workspaceCount > 0)
          OutlinedButton(
            onPressed: busy ? null : onApproveWorkspace,
            child: const Text('选择要释放的资源…'),
          ),
        if (mode == CleanupPreviewMode.workspace && hasPath)
          for (final action in WorkspacePowerAction.values)
            OutlinedButton(
              onPressed: busy ? null : () => onWorkspacePower(action),
              child: Text('${workspacePowerLabel(action)}工作区…'),
            ),
        if (mode == CleanupPreviewMode.history && showCrossDirectoryBatch)
          OutlinedButton(
            onPressed: busy ? null : onOpenHistoryBatch,
            child: const Text('跨目录历史清理…'),
          ),
        if (hasPath && showRecordsButton)
          OutlinedButton(
            onPressed: busy ? null : onReadRecords,
            child: const Text('读取回收记录'),
          ),
      ],
    );
  }
}

/// 内联勾选审批视图（替代原先嵌套的第 2/3 层 `_RetainedApprovalDialog`）。
///
/// 仅用于单目录历史/工作区/暂停恢复，或经 `planCleanupHistoryBatch` 生成的
/// 跨目录 A 级历史候选；严禁用于 C 级持久化数据卷。
class InlineRetainedApprovalSection extends StatefulWidget {
  const InlineRetainedApprovalSection({
    super.key,
    this.candidates = const [],
    this.groups,
    this.workspace = false,
    this.power,
    this.powerReport,
    this.initialSelectedByPath,
    this.busy = false,
    required this.onCancel,
    required this.onConfirm,
  });

  final List<Map<String, Object?>> candidates;
  final List<Map<String, Object?>>? groups;
  final bool workspace;
  final WorkspacePowerAction? power;
  final Map<String, Object?>? powerReport;

  /// 可选预选（`path -> id 集合`），仅匹配当前仍存在于 `groups` 中的候选。
  final Map<String, Set<String>>? initialSelectedByPath;
  final bool busy;
  final VoidCallback onCancel;

  /// 确认回调：返回已选候选 ID（`groups != null` 时按各组归属通过
  /// [resolveBatchApprovals] 生成逐目录批准清单）。
  final ValueChanged<Map<int, Set<String>>> onConfirm;

  @override
  State<InlineRetainedApprovalSection> createState() =>
      _InlineRetainedApprovalSectionState();
}

/// 根据每组索引的勾选 ID，组装 [CleanupHistoryApproval] 清单。
List<CleanupHistoryApproval> resolveBatchApprovals(
  List<Map<String, Object?>> groups,
  Map<int, Set<String>> selectedByGroup,
) {
  final approvals = <CleanupHistoryApproval>[];
  for (var i = 0; i < groups.length; i++) {
    final group = groups[i];
    final chosen = selectedByGroup[i];
    if (chosen == null || chosen.isEmpty) continue;
    final path = group['path'];
    final planId = group['planId'];
    if (path is! String || planId is! String) continue;
    final ids = batchGroupCandidates(group)
        .map((item) => item['id'])
        .whereType<String>()
        .where(chosen.contains)
        .toList();
    if (ids.isNotEmpty) {
      approvals.add((path: path, planId: planId, approved: ids));
    }
  }
  return approvals;
}

class _InlineRetainedApprovalSectionState
    extends State<InlineRetainedApprovalSection> {
  final Map<int, Set<String>> _selected = {};

  @override
  void initState() {
    super.initState();
    _seedInitialSelection();
  }

  void _seedInitialSelection() {
    final groups = widget.groups;
    final initial = widget.initialSelectedByPath;
    if (groups == null || initial == null) return;
    for (var i = 0; i < groups.length; i++) {
      final path = groups[i]['path'];
      if (path is! String) continue;
      final wanted = initial[path];
      if (wanted == null || wanted.isEmpty) continue;
      final valid = batchGroupCandidates(groups[i])
          .map((item) => item['id'])
          .whereType<String>()
          .where(wanted.contains)
          .toSet();
      if (valid.isNotEmpty) _selected[i] = valid;
    }
  }

  int get _selectedCount =>
      _selected.values.fold(0, (sum, set) => sum + set.length);

  void _toggle(int groupIndex, String id, bool checked) {
    setState(() {
      if (checked) {
        _selected.putIfAbsent(groupIndex, () => <String>{}).add(id);
      } else {
        final set = _selected[groupIndex];
        set?.remove(id);
        if (set != null && set.isEmpty) _selected.remove(groupIndex);
      }
    });
  }

  void _selectAll() {
    setState(() {
      final groups = widget.groups;
      if (groups != null) {
        for (var i = 0; i < groups.length; i++) {
          final ids = batchGroupCandidates(groups[i])
              .map((item) => item['id'])
              .whereType<String>()
              .toSet();
          if (ids.isNotEmpty) _selected[i] = ids;
        }
      } else {
        final ids = widget.candidates
            .map((item) => item['id'])
            .whereType<String>()
            .toSet();
        if (ids.isNotEmpty) _selected[0] = ids;
      }
    });
  }

  void _clearAll() => setState(_selected.clear);

  Widget _candidateTile(
    BuildContext context,
    int groupIndex,
    Map<String, Object?> item,
  ) {
    final id = item['id'];
    if (id is! String) return const SizedBox.shrink();
    final checked = _selected[groupIndex]?.contains(id) ?? false;
    return CheckboxListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      title: Text('${item['reference'] ?? id}'),
      subtitle: Text(
        [
          id,
          if (cleanupActionLabel(item['action']) case final String action)
            '拟议操作：$action',
          if (item['dependsOn'] case final List dependencies
              when dependencies.isNotEmpty)
            '依赖：${dependencies.join("、")}',
          if (item['references'] case final List references
              when references.isNotEmpty)
            '相关引用：${references.join('、')}',
          if (item['dataEffect'] case final Object effect)
            '数据影响：${volumeDetailText(effect)}',
          if (item['originalReplicas'] case final int count) '原副本数：$count',
        ].join('\n'),
        style: monoTextStyle(context),
      ),
      value: checked,
      onChanged: widget.busy
          ? null
          : (value) => _toggle(groupIndex, id, value == true),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final groups = widget.groups;
    final power = widget.power;
    final totalCount = groups != null
        ? groups.fold<int>(
            0,
            (sum, group) => sum + batchGroupCandidates(group).length,
          )
        : widget.candidates.length;
    final title = groups != null
        ? '批准跨目录历史清理'
        : power != null
        ? '批准${workspacePowerLabel(power)}工作区'
        : widget.workspace
        ? '批准释放工作区资源'
        : '批准回收留存容器';

    return SectionCard(
      title: title,
      actions: [
        if (totalCount > 0) ...[
          TextButton(
            onPressed: widget.busy || _selectedCount == totalCount
                ? null
                : _selectAll,
            child: const Text('全选候选'),
          ),
          TextButton(
            onPressed: widget.busy || _selectedCount == 0 ? null : _clearAll,
            child: const Text('取消全选'),
          ),
        ],
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (groups != null)
            Text(
              '仅包含符合条件的 A 级历史留存容器；不包含 B 级工作区资源或 C 级持久数据卷。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
          if (power == WorkspacePowerAction.pause)
            Text(
              '只在本次运行中保留可恢复的对象和原副本数。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
          for (final item in widget.candidates)
            _candidateTile(context, 0, item),
          if (widget.powerReport case final report?) ...[
            const SizedBox(height: 8),
            CleanupPreviewResults(report: report),
          ],
          if (groups != null) ...[
            const SizedBox(height: 8),
            for (var i = 0; i < groups.length; i++) ...[
              if (i > 0) const Divider(height: 16),
              SelectableText(
                '${groups[i]['path'] ?? ''}',
                style: monoTextStyle(context),
              ),
              if (groups[i]['error'] case final String error)
                Text(
                  batchErrorLabel(error),
                  style: TextStyle(color: colors.error),
                )
              else ...[
                if (batchGroupCandidates(groups[i]).isEmpty)
                  Text(
                    '无可批准的历史候选。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: GcmColors.textSecondary(context),
                    ),
                  ),
                for (final item in batchGroupCandidates(groups[i]))
                  _candidateTile(context, i, item),
                if (groups[i]['retained'] case final List retained
                    when retained.isNotEmpty)
                  CleanupPreviewResults(report: {'retained': retained}),
              ],
            ],
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              TextButton(
                autofocus: true,
                onPressed: widget.busy ? null : widget.onCancel,
                child: const Text('暂时保留'),
              ),
              FilledButton(
                style: power != null
                    ? null
                    : FilledButton.styleFrom(
                        backgroundColor: colors.error,
                        foregroundColor: colors.onError,
                      ),
                onPressed: widget.busy || _selectedCount == 0
                    ? null
                    : () => widget.onConfirm({
                        for (final entry in _selected.entries)
                          entry.key: Set<String>.of(entry.value),
                      }),
                child: Text(
                  '${power == null ? '回收' : workspacePowerLabel(power)}已选（$_selectedCount）',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 内联跨目录 A 级历史清理流程（替代原先第 2 层 `_HistoryBatchDialog` + 第 3 层审批弹窗）。
class InlineHistoryBatchSection extends StatefulWidget {
  const InlineHistoryBatchSection({
    super.key,
    required this.service,
    required this.paths,
    required this.onClose,
    this.onChanged,
    this.onBusyChanged,
  });

  final ProjectService service;
  final List<String> paths;
  final VoidCallback onClose;
  final VoidCallback? onChanged;
  final ValueChanged<bool>? onBusyChanged;

  @override
  State<InlineHistoryBatchSection> createState() =>
      _InlineHistoryBatchSectionState();
}

class _InlineHistoryBatchSectionState extends State<InlineHistoryBatchSection> {
  final _selectedPaths = <String>{};
  List<Map<String, Object?>>? _plannedGroups;
  List<Map<String, Object?>>? _results;
  bool _busy = false;
  String? _error;

  void _setBusy(bool value) {
    if (_busy == value) return;
    _busy = value;
    widget.onBusyChanged?.call(value);
  }

  @override
  void dispose() {
    if (_busy) {
      final notify = widget.onBusyChanged;
      _busy = false;
      if (notify != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => notify(false));
      }
    }
    super.dispose();
  }

  Future<void> _preview() async {
    if (_busy) return;
    setState(() {
      _setBusy(true);
      _error = null;
      _results = null;
      _plannedGroups = null;
    });
    try {
      final groups = await widget.service.planCleanupHistoryBatch(
        _selectedPaths.toList(),
      );
      if (mounted) setState(() => _plannedGroups = groups);
    } on Object catch (error) {
      if (mounted) {
        setState(() => _error = '无法生成跨目录历史预览：$error');
      }
    } finally {
      if (mounted) setState(() => _setBusy(false));
    }
  }

  Future<void> _execute(Map<int, Set<String>> selectedByGroup) async {
    final groups = _plannedGroups;
    if (_busy || groups == null) return;
    final selection = resolveBatchApprovals(groups, selectedByGroup);
    if (selection.isEmpty) return;
    setState(() {
      _setBusy(true);
      _error = null;
    });
    try {
      final results = await widget.service.executeCleanupHistoryBatch(
        selection,
        source: RetainedCleanupSource.desktop,
      );
      if (mounted) {
        setState(() {
          _plannedGroups = null;
          _results = results;
        });
        widget.onChanged?.call();
      }
    } on Object catch (error) {
      if (mounted) {
        setState(() => _error = '无法完成历史回收，请核对回收记录并重新预览：$error');
      }
    } finally {
      if (mounted) setState(() => _setBusy(false));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final groups = _plannedGroups;
    if (groups != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_busy) const LinearProgressIndicator(),
          InlineRetainedApprovalSection(
            groups: groups,
            busy: _busy,
            onCancel: () => setState(() => _plannedGroups = null),
            onConfirm: _execute,
          ),
        ],
      );
    }
    return SectionCard(
      title: '跨目录历史清理',
      actions: [
        if (widget.paths.isNotEmpty) ...[
          TextButton(
            onPressed: _busy || _selectedPaths.length == widget.paths.length
                ? null
                : () => setState(() => _selectedPaths.addAll(widget.paths)),
            child: const Text('全选目录'),
          ),
          TextButton(
            onPressed: _busy || _selectedPaths.isEmpty
                ? null
                : () => setState(_selectedPaths.clear),
            child: const Text('清空'),
          ),
        ],
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '选择要检查的管理目录。只回收符合条件的 A 级留存容器（B/C 级资源仅支持单目录操作）。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: GcmColors.textSecondary(context),
            ),
          ),
          const SizedBox(height: 8),
          for (final path in widget.paths)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text(path, style: monoTextStyle(context)),
              value: _selectedPaths.contains(path),
              onChanged: _busy
                  ? null
                  : (selected) => setState(() {
                      if (selected == true) {
                        _selectedPaths.add(path);
                      } else {
                        _selectedPaths.remove(path);
                      }
                    }),
            ),
          if (_busy) const LinearProgressIndicator(),
          if (_error case final error?) ...[
            const SizedBox(height: 8),
            SelectableText(
              error,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              TextButton(
                onPressed: _busy ? null : widget.onClose,
                child: const Text('返回预览'),
              ),
              FilledButton(
                onPressed: _busy || _selectedPaths.isEmpty ? null : _preview,
                child: const Text('预览历史候选'),
              ),
            ],
          ),
          if (_results case final results?) ...[
            const Divider(height: 24),
            Text('逐目录回收结果', style: theme.textTheme.titleSmall),
            const SizedBox(height: 6),
            for (final result in results) ...[
              SelectableText(
                '${result['path'] ?? ''}',
                style: monoTextStyle(context),
              ),
              CleanupOutcomeView(execution: result),
              const SizedBox(height: 8),
            ],
          ],
        ],
      ),
    );
  }
}

/// C 级单卷 / PVC 深度清理二次确认弹窗（严格逐卷确认，「取消」默认焦点）。
class VolumeConfirmationDialog extends StatelessWidget {
  const VolumeConfirmationDialog({super.key, required this.volume});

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
          SelectableText('当前挂载及引用：${volumeDetailText(volume['references'])}'),
          if (volume['previousMounts'] case final List<Object?> mounts
              when mounts.isNotEmpty)
            SelectableText('历史挂载方：${volumeDetailText(mounts)}'),
          SelectableText(
            '快照：${volumeDetailText(volume['snapshots'] ?? volume['snapshot'])}',
          ),
          SelectableText('可恢复性：${volumeDetailText(volume['recoverability'])}'),
          if (volume['pvc'] case final Object pvc)
            SelectableText('PVC：${volumeDetailText(pvc)}'),
          if (volume['pv'] case final Object pv)
            SelectableText('PV：${volumeDetailText(pv)}'),
          if (volume['reclaimPolicy'] case final Object policy)
            SelectableText('回收策略：$policy'),
          SelectableText('数据影响：${volumeDetailText(volume['dataEffect'])}'),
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

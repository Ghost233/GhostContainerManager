/// 清理执行结果、卷读回结果、计划重查结果与共享回收回执视图。
library;

import 'package:flutter/material.dart';

import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/text.dart';
import 'cleanup_candidate_list.dart';
import 'cleanup_labels.dart';

/// 通用清理 / 暂停 / 恢复执行结果。
class CleanupOutcomeView extends StatelessWidget {
  const CleanupOutcomeView({super.key, required this.execution});

  final Map<String, Object?> execution;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (execution['error'] case final String error)
        Text(
          batchErrorLabel(error),
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      for (final (key, label, severity) in [
        (
          'changed',
          execution['workspaceAction'] == 'pause' ? '已暂停' : '已恢复',
          'ready',
        ),
        ('deleted', '已删除', 'ready'),
        ('alreadyAbsent', '已不存在', 'ready'),
        ('pending', '待核对', 'warning'),
        ('skipped', '已跳过', 'stopped'),
        ('failed', '失败', 'failed'),
      ])
        if (execution[key] case final List items when items.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                StateDot(state: severity, size: 8, label: label),
                const SizedBox(width: 6),
                Text(
                  '$label（${items.length}）',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ],
            ),
          ),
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

/// 单卷 / PVC 深度清理执行结果与实际读回。
class VolumeOutcomeView extends StatelessWidget {
  const VolumeOutcomeView({super.key, required this.volume});

  final Map<String, Object?> volume;

  @override
  Widget build(BuildContext context) {
    final status = volumeStatusLabel(volume['status']);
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
          SelectableText('原因：${cleanupReasonLabel(reason)}'),
        if (readback case final Map<String, Object?> observed
            when labels.keys.any(observed.containsKey)) ...[
          for (final entry in labels.entries)
            if (observed.containsKey(entry.key))
              SelectableText(
                '实际读回 · ${entry.value}：${volumeDetailText(observed[entry.key])}',
              ),
        ] else
          const Text('实际读回：无法检查'),
      ],
    );
  }
}

/// 计划重查结果视图。
class CleanupRecheckView extends StatelessWidget {
  const CleanupRecheckView({
    super.key,
    required this.recheck,
    required this.busy,
    required this.onReapprove,
  });

  final Map<String, Object?> recheck;
  final bool busy;
  final VoidCallback onReapprove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rows = (recheck['records'] as List? ?? const [])
        .whereType<Map<String, Object?>>();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('重查结果', style: theme.textTheme.titleSmall),
        const SizedBox(height: 6),
        if (recheck['planId'] != null)
          OutlinedButton(
            onPressed: busy ? null : onReapprove,
            child: const Text('选择要重新批准的容器…'),
          )
        else
          const Text('没有可重新批准的失败项。'),
        const SizedBox(height: 8),
        for (final row in rows)
          CleanupPreviewItem(
            item: {
              ...row,
              'identity': row['id'],
              'reasons': [
                switch (row['progress']) {
                  'alreadyAbsent' when row['reconciliation'] == 'deferred' =>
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
    );
  }
}

/// 清理预览面板内的目录回收记录回看（支持按计划重查，不在 build 中变更状态或强转）。
class CleanupRecordsSection extends StatelessWidget {
  const CleanupRecordsSection({
    super.key,
    required this.records,
    required this.imageRecords,
    required this.existingRecheckPlans,
    required this.busy,
    required this.onRecheck,
  });

  final List<Map<String, Object?>> records;
  final List<Map<String, Object?>> imageRecords;
  final Set<String> existingRecheckPlans;
  final bool busy;
  final ValueChanged<String> onRecheck;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shownPlans = <String>{...existingRecheckPlans};
    final planButtonIndex = <int, String>{};
    for (var i = 0; i < records.length; i++) {
      final record = records[i];
      final status = record['status'];
      if ((status == 'failed' ||
              status == 'submitted' ||
              status == 'pending') &&
          record['workspaceKind'] != 'volume') {
        if (record['planId'] case final String planId
            when shownPlans.add(planId)) {
          planButtonIndex[i] = planId;
        }
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('最近回收记录', style: theme.textTheme.titleSmall),
        const SizedBox(height: 6),
        if (records.isEmpty && imageRecords.isEmpty) const Text('暂无回收记录'),
        for (final image in imageRecords)
          CleanupPreviewItem(
            item: {
              ...image,
              'identity': image['imageId'] ?? image['id'],
              'reason': imageHistoryResultDetail(
                image['result'] ?? image['status'],
              ),
              'reasons': [
                ?image['reason'],
                '${formatLocalTimestamp(image['time']) ?? image['time'] ?? ''} · '
                    '${reclamationSourceLabel(image['source'] ?? 'automaticHistory')}',
              ],
            },
          ),
        for (var i = 0; i < records.length; i++) ...[
          if (records[i]['workspaceKind'] == 'volume') ...[
            VolumeOutcomeView(volume: records[i]),
            SelectableText(
              '${formatLocalTimestamp(records[i]['time']) ?? records[i]['time'] ?? ''} · '
              '${reclamationSourceLabel(records[i]['source'])}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
            const SizedBox(height: 8),
          ] else
            CleanupPreviewItem(
              item: {
                ...records[i],
                'identity': records[i]['id'],
                'reason':
                    '${reclamationResultLabel(records[i])} · '
                    '${cleanupReasonLabel(records[i]['reason'] ?? '未知')}',
                'reasons': [
                  if (records[i]['workspaceKind'] case final String kind)
                    workspaceKindLabel(kind),
                  '${formatLocalTimestamp(records[i]['time']) ?? records[i]['time'] ?? ''} · '
                      '${reclamationSourceLabel(records[i]['source'])}',
                  if (records[i]['observation'] case final String observation)
                    switch (observation) {
                      'present' => '读回：原生 ID 仍存在',
                      'absent' => '读回：原生 ID 已不存在',
                      _ => '读回不可用',
                    },
                  if (records[i]['finalizers']
                      case final List<Object?> finalizers
                      when finalizers.isNotEmpty)
                    'Finalizer：${finalizers.join(', ')}',
                ],
              },
            ),
          if (planButtonIndex[i] case final String planId)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: OutlinedButton(
                onPressed: busy ? null : () => onRecheck(planId),
                child: const Text('重查此计划'),
              ),
            ),
        ],
      ],
    );
  }
}

/// 统一的回收回执条目（供「资源回收 → 回收记录」与「管理目录 → 记录」复用）。
class ReclamationReceiptTile extends StatelessWidget {
  const ReclamationReceiptTile({super.key, required this.row});

  final Map<String, Object?> row;

  @override
  Widget build(BuildContext context) {
    final result = reclamationResultLabel(row);
    final timeText = formatLocalTimestamp(row['time']);
    final source = reclamationSourceLabel(row['source']);
    final directory = row['path'] ?? row['project'];
    final identity = row['id'] ?? row['imageId'];
    final title =
        '${row['reference'] ?? row['imageId'] ?? row['id'] ?? '未知资源'}';
    final severity = reclamationResultSeverity(row);
    return ExpansionTile(
      key: PageStorageKey((
        row['planId'],
        row['time'],
        row['source'],
        row['id'],
        row['imageId'],
        row['reference'],
      )),
      leading: StateDot(state: severity, size: 8, label: result),
      title: Text(title),
      subtitle: Text(
        '$result · $source${timeText == null ? '' : ' · $timeText'}',
      ),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      children: [
        SelectionArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (directory case final String path)
                Text(
                  '${path.startsWith('/') ? '目录' : '项目'}：$path',
                  style: monoTextStyle(context),
                )
              else
                const Text('管理目录未知'),
              if (identity case final String id)
                Text('资源身份：$id', style: monoTextStyle(context))
              else
                const Text('资源身份未知'),
              if (row['planId'] case final String id)
                Text('计划：$id', style: monoTextStyle(context)),
              if (row['workspaceKind'] case final String kind)
                Text('类别：${workspaceKindLabel(kind)}'),
              Text('记录原因：${cleanupReasonLabel(row['reason'] ?? '未知')}'),
              Text(switch (row) {
                {
                  'source': 'automaticHistory',
                  'reason': 'verifiedReplacement',
                } =>
                  '保护检查：已核对替代版本与引用',
                _ => '保护检查：未记录详细检查结果',
              }),
              const Text('空间变化：未知'),
            ],
          ),
        ),
      ],
    );
  }
}

/// 清理预览候选列表、单条展示与宽屏并排详情面板。
library;

import 'package:flutter/material.dart';

import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/text.dart';
import 'cleanup_labels.dart';

/// 选中待查看详情的预览条目。
typedef SelectedCleanupItem = ({
  String key,
  String group,
  Map<String, Object?> item,
});

/// 生成预览条目的稳定键。
String cleanupItemSelectionKey(
  String group,
  Map<String, Object?> item,
  int index,
) =>
    '$group:${item['id'] ?? item['identity'] ?? item['reference'] ?? item['path'] ?? ''}:$index';

/// 按分组展示清理预览结果；可选支持点击条目以在侧栏并排查看详情。
class CleanupPreviewResults extends StatelessWidget {
  const CleanupPreviewResults({
    super.key,
    required this.report,
    this.selectedKey,
    this.onSelectItem,
  });

  final Map<String, Object?> report;
  final String? selectedKey;
  final ValueChanged<SelectedCleanupItem>? onSelectItem;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final group in cleanupGroupLabels.entries)
          if (report[group.key] case final List<Object?> rows)
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
              initiallyExpanded: rows.isNotEmpty,
              title: Row(
                children: [
                  StateDot(
                    state: _groupSeverity(group.key),
                    size: 8,
                    label: group.value,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${group.value}（${rows.length}）',
                      style: theme.textTheme.titleSmall,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              children: [
                if (rows.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      '无',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: GcmColors.textSecondary(context),
                      ),
                    ),
                  )
                else
                  for (var i = 0; i < rows.length; i++)
                    if (rows[i] case final Map<String, Object?> item)
                      _CleanupCandidateRow(
                        group: group.key,
                        item: item,
                        itemKey: cleanupItemSelectionKey(group.key, item, i),
                        selected:
                            selectedKey != null &&
                            selectedKey ==
                                cleanupItemSelectionKey(group.key, item, i),
                        onSelect: onSelectItem,
                      ),
              ],
            ),
      ],
    );
  }
}

class _CleanupCandidateRow extends StatelessWidget {
  const _CleanupCandidateRow({
    required this.group,
    required this.item,
    required this.itemKey,
    required this.selected,
    required this.onSelect,
  });

  final String group;
  final Map<String, Object?> item;
  final String itemKey;
  final bool selected;
  final ValueChanged<SelectedCleanupItem>? onSelect;

  @override
  Widget build(BuildContext context) {
    final child = Padding(
      padding: EdgeInsets.fromLTRB(onSelect == null ? 0 : 8, 6, 8, 6),
      child: CleanupPreviewItem(
        item: item,
        bottomPadding: 4,
        selectable: onSelect == null,
      ),
    );
    if (onSelect == null) {
      return CleanupPreviewItem(item: item);
    }
    return DecoratedBox(
      decoration: BoxDecoration(
        color: selected ? GcmColors.selectedRowSurface(context) : null,
        border: Border(
          left: BorderSide(
            color: selected
                ? Theme.of(context).colorScheme.primary
                : Theme.of(context).colorScheme.outlineVariant,
            width: selected ? 3 : 1,
          ),
        ),
      ),
      child: InkWell(
        onTap: () => onSelect!((key: itemKey, group: group, item: item)),
        child: child,
      ),
    );
  }
}

/// 单条清理预览资源摘要。
class CleanupPreviewItem extends StatelessWidget {
  const CleanupPreviewItem({
    super.key,
    required this.item,
    this.bottomPadding = 12,
    this.selectable = true,
  });

  final Map<String, Object?> item;
  final double bottomPadding;

  /// 当外层包有 [InkWell] 时置为 `false`，避免 [SelectionArea] 抢占点击事件。
  final bool selectable;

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
      if (item['kind'] case final Object kind) '类型：${cleanupKindLabel(kind)}',
      if (item['originalReplicas'] case final int count) '原副本数：$count',
      if (item['desiredReplicas'] case final int count) '期望副本数：$count',
      if (item['replicas'] case final int count) '当前副本数：$count',
      if (item['readyReplicas'] case final int count) '就绪副本数：$count',
      if (item['namespace'] case final String namespace) '命名空间：$namespace',
      if (item['namespaceUid'] case final String uid) '命名空间 UID：$uid',
      if (item['targetId'] case final String target) '目标：$target',
      if (cleanupActionLabel(item['action']) case final String action)
        '拟议操作：$action',
      if (item['dependsOn'] case final List dependencies
          when dependencies.isNotEmpty)
        '依赖：${dependencies.join("、")}',
      if (item['dataEffect'] case final Object effect)
        '数据影响：${volumeDetailText(effect)}',
      ...reasons.map(cleanupReasonLabel),
      if (item['references'] case final List<Object?> references
          when references.isNotEmpty)
        '相关引用：${references.join('、')}',
      if (item['cascade'] case final List<Object?> cascade
          when cascade.isNotEmpty)
        '级联影响：${cascade.join('、')}',
    ];
    final column = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final id in identifiers)
          Text(id.toString(), style: monoTextStyle(context)),
        for (final detail in details)
          Text(detail, style: theme.textTheme.bodySmall),
      ],
    );
    return Padding(
      padding: EdgeInsets.only(bottom: bottomPadding),
      child: selectable ? SelectionArea(child: column) : column,
    );
  }
}

/// 宽屏并排详情面板：未选中条目时展示分组概览，选中后展示完整引用、保护原因、级联与数据影响。
class CleanupCandidateDetailPane extends StatelessWidget {
  const CleanupCandidateDetailPane({
    super.key,
    required this.report,
    this.selected,
    this.onConfirmVolume,
    this.volumeBusy = false,
  });

  final Map<String, Object?>? report;
  final SelectedCleanupItem? selected;
  final ValueChanged<Map<String, Object?>>? onConfirmVolume;
  final bool volumeBusy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = GcmColors.textSecondary(context);
    final current = selected;
    if (current == null) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('详情检查', style: theme.textTheme.titleSmall),
            const SizedBox(height: 6),
            Text(
              report == null
                  ? '生成预览后，可在此并排查看每个资源的引用关系、保护原因、级联影响与数据影响。'
                  : '点击左侧任一条目查看完整引用、保护原因、级联与数据影响。',
              style: theme.textTheme.bodySmall?.copyWith(color: secondary),
            ),
            if (report case final activeReport?) ...[
              const SizedBox(height: 12),
              for (final entry in cleanupGroupLabels.entries)
                if (activeReport[entry.key] case final List<Object?> rows)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        StateDot(
                          state: _groupSeverity(entry.key),
                          size: 8,
                          label: entry.value,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            entry.value,
                            style: theme.textTheme.bodyMedium,
                          ),
                        ),
                        Text(
                          '${rows.length} 项',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: secondary,
                          ),
                        ),
                      ],
                    ),
                  ),
            ],
          ],
        ),
      );
    }

    final item = current.item;
    final groupLabel = cleanupGroupLabels[current.group] ?? current.group;
    final title =
        '${item['reference'] ?? item['identity'] ?? item['id'] ?? item['path'] ?? '资源'}';
    final reasons = <Object?>{
      item['reason'],
      if (item['reasons'] case final List<Object?> list) ...list,
    }.nonNulls.toList();
    final references = (item['references'] as List? ?? const []).nonNulls
        .toList();
    final dependsOn = (item['dependsOn'] as List? ?? const []).nonNulls
        .toList();
    final cascade = (item['cascade'] as List? ?? const []).nonNulls.toList();
    final canConfirmVolume =
        onConfirmVolume != null &&
        (item['action'] == 'removeVolume' ||
            item['action'] == 'deletePersistentVolumeClaim') &&
        item['id'] is String;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: SelectionArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                StateDot(
                  state: _groupSeverity(current.group),
                  size: 8,
                  label: groupLabel,
                ),
                const SizedBox(width: 6),
                Text(
                  groupLabel,
                  style: theme.textTheme.bodySmall?.copyWith(color: secondary),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              title,
              style: theme.textTheme.titleSmall,
              overflow: TextOverflow.ellipsis,
              maxLines: 2,
            ),
            const SizedBox(height: 12),
            SectionCard(
              title: '资源属性',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (item['kind'] case final Object kind)
                    _DetailKv(label: '类型', value: cleanupKindLabel(kind)),
                  if (item['identity'] case final Object identity)
                    _DetailKv(
                      label: '原生身份',
                      value: identity.toString(),
                      mono: true,
                      copyable: true,
                    ),
                  if (item['id'] case final Object id
                      when id != item['identity'])
                    _DetailKv(
                      label: '标识',
                      value: id.toString(),
                      mono: true,
                      copyable: true,
                    ),
                  if (item['path'] case final Object path)
                    _DetailKv(
                      label: '路径',
                      value: path.toString(),
                      mono: true,
                      copyable: true,
                    ),
                  if (item['namespace'] case final String ns)
                    _DetailKv(label: '命名空间', value: ns, mono: true),
                  if (item['namespaceUid'] case final String uid)
                    _DetailKv(
                      label: '命名空间 UID',
                      value: uid,
                      mono: true,
                      copyable: true,
                    ),
                  if (item['targetId'] case final String target)
                    _DetailKv(label: '目标', value: target, mono: true),
                  if (cleanupActionLabel(item['action']) case final String act)
                    _DetailKv(label: '拟议操作', value: act),
                  if (item['originalReplicas'] case final int count)
                    _DetailKv(label: '原副本数', value: '$count'),
                  if (item['desiredReplicas'] case final int count)
                    _DetailKv(label: '期望副本数', value: '$count'),
                  if (item['replicas'] case final int count)
                    _DetailKv(label: '当前副本数', value: '$count'),
                  if (item['readyReplicas'] case final int count)
                    _DetailKv(label: '就绪副本数', value: '$count'),
                ],
              ),
            ),
            const SizedBox(height: 10),
            SectionCard(
              title: '数据影响',
              child: Text(
                item['dataEffect'] == null
                    ? '未报告额外数据影响（以实际执行核对为准）。'
                    : volumeDetailText(item['dataEffect']),
                style: theme.textTheme.bodySmall,
              ),
            ),
            const SizedBox(height: 10),
            SectionCard(
              title: '保护原因',
              child: reasons.isEmpty
                  ? Text(
                      '无附加原因。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: secondary,
                      ),
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final reason in reasons)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Text(
                              cleanupReasonLabel(reason),
                              style: theme.textTheme.bodySmall,
                            ),
                          ),
                      ],
                    ),
            ),
            const SizedBox(height: 10),
            SectionCard(
              title: '引用与依赖',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (dependsOn.isNotEmpty) ...[
                    Text(
                      '依赖对象',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: secondary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    for (final dep in dependsOn)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: CopyValue(value: dep.toString()),
                      ),
                    const SizedBox(height: 6),
                  ],
                  if (references.isNotEmpty) ...[
                    Text(
                      '相关引用',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: secondary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    for (final ref in references)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: CopyValue(value: ref.toString()),
                      ),
                  ],
                  if (dependsOn.isEmpty && references.isEmpty)
                    Text(
                      '未发现引用或依赖。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: secondary,
                      ),
                    ),
                ],
              ),
            ),
            if (cascade.isNotEmpty) ...[
              const SizedBox(height: 10),
              SectionCard(
                title: '级联影响',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final entry in cascade)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Text(
                          entry.toString(),
                          style: monoTextStyle(context),
                        ),
                      ),
                  ],
                ),
              ),
            ],
            if (canConfirmVolume) ...[
              const SizedBox(height: 12),
              OutlinedButton(
                onPressed: volumeBusy ? null : () => onConfirmVolume!(item),
                child: Text('单卷核对与删除：${item['reference'] ?? item['id']}…'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DetailKv extends StatelessWidget {
  const _DetailKv({
    required this.label,
    required this.value,
    this.mono = false,
    this.copyable = false,
  });

  final String label;
  final String value;
  final bool mono;
  final bool copyable;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: GcmColors.textSecondary(context),
            ),
          ),
          const SizedBox(height: 2),
          if (copyable)
            CopyValue(value: value)
          else
            Text(
              value,
              style: mono ? monoTextStyle(context) : theme.textTheme.bodySmall,
            ),
        ],
      ),
    );
  }
}

String _groupSeverity(String group) => switch (group) {
  'candidates' => 'ready',
  'confirmationRequired' => 'warning',
  'unavailable' => 'failed',
  _ => 'stopped',
};

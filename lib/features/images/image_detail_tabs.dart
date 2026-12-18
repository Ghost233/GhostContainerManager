/// Detail tabs for `ImagesPage`: `标签/层`, `引用关系`, and `审计`.
library;

import 'package:flutter/material.dart' hide ImageInfo;

import '../../services/image_models.dart';
import '../../services/image_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/text.dart' hide formatBytes;
import '../projects/directory_cleanup_preview_dialog.dart'
    show cleanupReasonLabel;
import '../resource_browser.dart';

/// Displays all tags pointing to an image digest along with `historyImage` layers.
class ImageTagsAndLayersTab extends StatefulWidget {
  const ImageTagsAndLayersTab({
    super.key,
    required this.service,
    required this.reference,
    required this.tags,
    required this.deleteButtonBuilder,
    required this.onAddTag,
    required this.onPush,
  });

  final ImageService service;
  final String reference;
  final List<ImageInfo> tags;
  final Widget Function(ImageInfo alias) deleteButtonBuilder;
  final VoidCallback onAddTag;
  final ValueChanged<ImageInfo> onPush;

  @override
  State<ImageTagsAndLayersTab> createState() => _ImageTagsAndLayersTabState();
}

class _ImageTagsAndLayersTabState extends State<ImageTagsAndLayersTab> {
  late Future<List<ImageHistoryLayer>> _history = widget.service.historyImage(
    widget.reference,
  );

  @override
  void didUpdateWidget(covariant ImageTagsAndLayersTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reference != widget.reference) {
      _history = widget.service.historyImage(widget.reference);
    }
  }

  void _reload() {
    setState(() {
      _history = widget.service.historyImage(widget.reference);
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        SectionCard(
          title: '镜像标签',
          actions: [
            TextButton.icon(
              onPressed: widget.onAddTag,
              icon: const Icon(Icons.label_outline, size: 16),
              label: const Text('添加标签'),
            ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final alias in widget.tags)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Expanded(child: CopyValue(value: alias.reference)),
                      if (!alias.isDangling)
                        IconButton(
                          tooltip: '推送 ${alias.reference}',
                          icon: const Icon(Icons.upload_outlined, size: 18),
                          onPressed: () => widget.onPush(alias),
                        ),
                      widget.deleteButtonBuilder(alias),
                    ],
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        SectionCard(
          title: '镜像层历史',
          actions: [
            IconButton(
              tooltip: '刷新层历史',
              icon: const Icon(Icons.refresh, size: 18),
              onPressed: _reload,
            ),
          ],
          child: FutureBuilder<List<ImageHistoryLayer>>(
            future: _history,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return Text(
                  '无法读取层历史：${snapshot.error}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: GcmColors.stateFailed(context),
                  ),
                );
              }
              final layers = snapshot.data;
              if (layers == null) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 16),
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              if (layers.isEmpty) {
                return Text(
                  '暂无层历史记录',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: GcmColors.textSecondary(context),
                  ),
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < layers.length; i++) ...[
                    if (i > 0) const Divider(height: 12),
                    _LayerRow(layer: layers[i], index: i + 1),
                  ],
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

class _LayerRow extends StatelessWidget {
  const _LayerRow({required this.layer, required this.index});

  final ImageHistoryLayer layer;
  final int index;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final sizeText = layer.sizeBytes != null
        ? formatBytes(layer.sizeBytes)
        : layer.sizeLabel;
    final when = layer.createdSince ?? layer.createdAt ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              '#$index',
              style: theme.textTheme.labelSmall?.copyWith(
                color: GcmColors.textSecondary(context),
                fontWeight: FontWeight.w600,
              ),
            ),
            Text(
              sizeText,
              style: monoTextStyle(context)
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
            if (when.isNotEmpty)
              Text(
                when,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: GcmColors.textSecondary(context),
                ),
              ),
            if (layer.id.isNotEmpty && layer.id != '<missing>')
              Text(
                layer.id.length > 19 ? layer.id.substring(0, 19) : layer.id,
                style: monoTextStyle(context)
                    ?.copyWith(color: GcmColors.textSecondary(context)),
              ),
          ],
        ),
        if (layer.createdBy.isNotEmpty) ...[
          const SizedBox(height: 4),
          SelectableText(layer.createdBy, style: monoTextStyle(context)),
        ],
        if (layer.comment.isNotEmpty) ...[
          const SizedBox(height: 2),
          Text(
            layer.comment,
            style: theme.textTheme.bodySmall?.copyWith(
              color: GcmColors.textSecondary(context),
            ),
          ),
        ],
      ],
    );
  }
}

/// Protection reasons, clickable management directories, and references.
class ImageReferencesTab extends StatelessWidget {
  const ImageReferencesTab({
    super.key,
    required this.row,
    this.onOpenContainer,
    this.onOpenDirectory,
  });

  final ResourceRow row;
  final ValueChanged<String>? onOpenContainer;
  final ValueChanged<String>? onOpenDirectory;

  static bool _looksLikeContainerId(String reference) {
    final trimmed = reference.trim();
    if (trimmed.isEmpty || trimmed.contains(' · ') || trimmed.contains('/')) {
      return false;
    }
    return RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]*$').hasMatch(trimmed);
  }

  @override
  Widget build(BuildContext context) {
    final protection = row.protection;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        SectionCard(
          title: '保护原因',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(protection.group.label),
              if (protection.reasons.isEmpty) const Text('当前没有可核实的保护原因'),
              for (final reason in protection.reasons)
                Text(cleanupReasonLabel(reason)),
            ],
          ),
        ),
        const SizedBox(height: 12),
        SectionCard(
          title: '管理目录',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!protection.directoryKnown)
                const Text('目录归属待核实')
              else if (protection.directories.isEmpty)
                const Text('未关联'),
              for (final path in protection.directories)
                Row(
                  children: [
                    Expanded(child: CopyValue(value: path)),
                    if (onOpenDirectory != null)
                      IconButton(
                        tooltip: '打开管理目录',
                        icon: const Icon(Icons.open_in_new, size: 16),
                        onPressed: () => onOpenDirectory!(path),
                      ),
                  ],
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        SectionCard(
          title: '引用',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (protection.references.isEmpty) const Text('未发现引用'),
              for (final reference in protection.references)
                Row(
                  children: [
                    Expanded(child: CopyValue(value: reference)),
                    if (onOpenContainer != null &&
                        _looksLikeContainerId(reference))
                      IconButton(
                        tooltip: '打开容器 $reference',
                        icon: const Icon(Icons.open_in_new, size: 16),
                        onPressed: () => onOpenContainer!(reference),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Image deletion audit records backed by `ImageService.queryDeletionAudit`.
class ImageAuditTab extends StatefulWidget {
  const ImageAuditTab({
    super.key,
    required this.service,
    required this.reference,
    this.imageId,
  });

  final ImageService service;
  final String reference;
  final String? imageId;

  @override
  State<ImageAuditTab> createState() => _ImageAuditTabState();
}

class _ImageAuditTabState extends State<ImageAuditTab> {
  bool _showAll = false;
  List<Map<String, Object?>> _entries = const [];
  int _total = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant ImageAuditTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reference != widget.reference ||
        oldWidget.imageId != widget.imageId) {
      _load();
    }
  }

  void _load() {
    try {
      final hasFullId =
          widget.imageId != null && isFullImageId(widget.imageId!);
      final result = widget.service.queryDeletionAudit(
        imageId: _showAll || !hasFullId ? null : widget.imageId,
        reference: _showAll || hasFullId ? null : widget.reference,
        limit: 50,
      );
      _entries = result.entries;
      _total = result.total;
      _error = null;
    } catch (error) {
      _entries = const [];
      _total = 0;
      _error = '$error';
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilterChip(
                key: const Key('image-audit-all-toggle'),
                label: const Text('全部镜像审计'),
                selected: _showAll,
                visualDensity: VisualDensity.compact,
                onSelected: (value) => setState(() {
                  _showAll = value;
                  _load();
                }),
              ),
              Text(
                '共 $_total 条记录',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: GcmColors.textSecondary(context),
                ),
              ),
              IconButton(
                tooltip: '刷新审计',
                icon: const Icon(Icons.refresh, size: 18),
                onPressed: () => setState(_load),
              ),
            ],
          ),
        ),
        Expanded(
          child: _error != null
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    '审计加载失败：$_error',
                    style: TextStyle(color: GcmColors.stateFailed(context)),
                  ),
                )
              : _entries.isEmpty
              ? Center(
                  child: Text(
                    _showAll ? '暂无镜像删除审计记录' : '当前镜像暂无删除审计记录',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: GcmColors.textSecondary(context),
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(16),
                  itemCount: _entries.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final entry = _entries[index];
                    final result = '${entry['result'] ?? 'unknown'}';
                    final reason = '${entry['reason'] ?? ''}';
                    final source = '${entry['source'] ?? ''}';
                    final timeRaw = entry['time'] as String?;
                    final parsed = timeRaw == null
                        ? null
                        : DateTime.tryParse(timeRaw)?.toLocal();
                    final tone = switch (result) {
                      'deleted' || 'tagRemoved' => 'running',
                      'retained' || 'pending' => 'warning',
                      'failed' => 'failed',
                      _ => 'unknown',
                    };
                    return SectionCard(
                      title: '${entry['reference'] ?? widget.reference}',
                      actions: [
                        StateDot(state: tone, size: 8),
                        const SizedBox(width: 4),
                        Text(
                          result,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: GcmColors.stateColorOf(context, tone),
                          ),
                        ),
                      ],
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (parsed != null)
                            KeyValueRow(
                              label: '时间',
                              value: formatDateTime(parsed),
                            ),
                          KeyValueRow(label: '来源', value: source),
                          if (reason.isNotEmpty)
                            KeyValueRow(
                              label: '原因',
                              value: cleanupReasonLabel(reason),
                            ),
                          if (entry['project'] case final String project
                              when project.isNotEmpty)
                            KeyValueRow(
                              label: '项目/目录',
                              value: project,
                              copyable: true,
                              mono: true,
                            ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

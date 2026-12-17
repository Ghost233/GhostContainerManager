/// 镜像页（#20 / ui-ia.md 通用约束）：列表 + 检查器详情 + 拉取对话框。
///
/// 数据源 = ImageService（T5）：镜像域无轮询需求，页面就绪时拉一次，
/// 刷新/拉取/删除后显式重载。运行时未就绪遵循 D8 全局态，复用统一占位页。
///
/// 验收对应：列表 reference/大小/创建时间 + dangling 标记（验收 1）、
/// inspect 配置摘要详情（验收 1）、拉取进度实时可取消（验收 2）、
/// 删除确认与错误呈现（验收 3）。
library;

import 'dart:async';

// Flutter 的 painting 库自带同名 ImageInfo，隐藏以使用镜像域模型。
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart' hide ImageInfo;

import '../../app/placeholders.dart';
import '../../app/section_widgets.dart';
import '../../services/errors.dart';
import '../../services/image_deletion_audit.dart';
import '../../services/image_models.dart';
import '../../services/image_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart';
import '../../services/resource_protection.dart';
import '../../ui/desktop_layout.dart';
import '../resource_browser.dart';
import '../system/readiness_controller.dart';

/// 镜像列表页：工具栏（搜索/计数/拉取/刷新）+ 行列表。
class ImagesPage extends StatefulWidget {
  const ImagesPage({
    super.key,
    required this.service,
    required this.controller,
    required this.onOpenRuntime,
    this.layout,
    this.readProtection,
  });

  final ImageService service;
  final DesktopLayout? layout;
  final ReadResourceProtection? readProtection;
  final ReadinessController controller;

  /// 「打开引导检查」次按钮（跳到运行时页），与占位页语义一致。
  final VoidCallback onOpenRuntime;

  @override
  State<ImagesPage> createState() => _ImagesPageState();
}

class _ImagesPageState extends State<ImagesPage> {
  List<ImageInfo> _images = const [];
  bool _loading = true;
  Object? _error;
  GcmException? _protectionError;
  Map<ResourceKey, ResourceProtection> _protection = const {};
  bool _refreshing = false;
  final Set<String> _deleting = <String>{};
  bool _importing = false;
  Map<String, Object?>? _lastExportReceipt;

  bool get _ready => widget.controller.readiness?.ready ?? false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_syncWithReadiness);
    _syncWithReadiness();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncWithReadiness);
    super.dispose();
  }

  /// 就绪状态变化时接/断数据（D8：未就绪是全局态）。
  void _syncWithReadiness() {
    if (_ready && _loading && _error == null) {
      unawaited(_refresh());
    }
    if (mounted) setState(() {});
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() {
      _refreshing = true;
      _protectionError = null;
    });
    try {
      final images = await widget.service.listImages();
      Map<ResourceKey, ResourceProtection>? protection;
      GcmException? protectionError;
      if (widget.readProtection case final read?) {
        try {
          protection = await read('image');
        } on GcmException catch (e) {
          protectionError = e;
        } catch (e) {
          protectionError = GcmException(
            GcmErrorCode.internal,
            '无法读取镜像保护状态',
            cause: e,
          );
        }
      }
      if (!mounted) return;
      setState(() {
        _images = images;
        _loading = false;
        _error = null;
        _protectionError = protectionError;
        if (protection != null) {
          _protection = protection;
        }
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = e;
        });
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _openPullDialog() async {
    final pulled = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => _PullDialog(service: widget.service),
    );
    if (pulled == true) await _refresh();
  }

  Future<void> _importArchive() async {
    setState(() => _importing = true);
    try {
      final file = await openFile(
        acceptedTypeGroups: const [_imageArchiveType],
      );
      if (file == null || !mounted) return;
      final checksum = await showDialog<String>(
        context: context,
        builder: (context) => _ImageArchiveImportDialog(
          fileName: file.name,
          computeChecksum: () => widget.service.archives.checksum(file.path),
        ),
      );
      if (checksum == null || !mounted) return;
      final receipt = await widget.service.archives.load(
        file.path,
        expectedSha256: checksum,
        confirmTagChanges: true,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('镜像已导入 ${receipt['context']}，未启动容器。')),
      );
      await _refresh();
    } catch (error) {
      if (mounted) await _showArchiveError(context, '导入失败', error);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _confirmDelete(ImageInfo image) async {
    if (!_canDelete(image)) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        // ui-ia.md 删除确认弹窗 480 宽。
        content: SizedBox(
          width: 480,
          child: Text(
            '删除镜像 ${image.displayReference}？\n'
            '此操作移除该 tag；未被引用的层由运行时回收。',
          ),
        ),
        title: const Text('删除镜像'),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_canDelete(image)) return;
    setState(() => _deleting.add(image.reference));
    try {
      if (widget.readProtection case final read?) {
        final evidence = (await read(
          'image',
        ))[(kind: 'image', identity: image.digest!)];
        if (!mounted) return;
        if (evidence == null || !_deletable(evidence)) {
          throw const GcmException(
            GcmErrorCode.conflict,
            '镜像保护状态已改变，请刷新并查看引用与保护。',
          );
        }
      }
      final audit = await widget.service.delete(
        image.reference,
        expectedImageId: image.digest,
        source: ImageDeletionSource.ui,
      );
      if (mounted && audit == ImageDeletionAuditStatus.failed) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('镜像已删除，删除审计写入失败。')));
      }
      await _refresh();
    } on GcmException catch (e) {
      // 先清行内 spinner 再弹错误对话框（弹窗期间不能留着无限动画）。
      if (!mounted) return;
      setState(() => _deleting.remove(image.reference));
      // 被容器引用等失败以对话框呈现完整错误码与提示（验收 3）。
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('删除失败'),
          content: SizedBox(
            width: 480,
            child: Text(
              '${e.message}\n错误码：${e.code.wireName}'
              '${e.hint != null ? '\n${e.hint}' : ''}'
              '${e.auditStatus == ImageDeletionAuditStatus.failed.name ? '\n删除审计写入失败。' : ''}',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('好'),
            ),
          ],
        ),
      );
    } finally {
      if (mounted) setState(() => _deleting.remove(image.reference));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) {
      return PlaceholderSectionPage(
        title: '镜像',
        controller: widget.controller,
        onOpenRuntime: widget.onOpenRuntime,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildToolbar(context),
        if (_protectionError case final error?)
          SectionErrorBanner(error: error, onRetry: _refresh),
        if (_lastExportReceipt case final receipt?)
          _ExportReceiptBanner(
            receipt: receipt,
            onDismiss: () => setState(() => _lastExportReceipt = null),
          ),
        Expanded(child: _buildBody(context)),
      ],
    );
  }

  Widget _buildToolbar(BuildContext context) {
    final theme = Theme.of(context);
    final unique = _images.map(_identity).toSet();
    final dangling = _images
        .where((image) => image.isDangling)
        .map(_identity)
        .toSet();
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 8),
      child: Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            '共 ${unique.length} 个镜像（悬空 ${dangling.length}）',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.outline,
            ),
          ),
          const SizedBox(width: 12),
          OutlinedButton.icon(
            onPressed: _importing ? null : _importArchive,
            icon: _importing
                ? const GcmInlineSpinner()
                : const Icon(Icons.file_open_outlined, size: 18),
            label: const Text('导入镜像'),
          ),
          const SizedBox(width: 8),
          FilledButton.tonalIcon(
            onPressed: _openPullDialog,
            icon: const Icon(Icons.download, size: 18),
            label: const Text('拉取镜像'),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh, size: 18),
            onPressed: _refresh,
          ),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loading && _images.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _images.isEmpty) {
      return _ErrorState(error: _error!, onRetry: _refresh);
    }
    final identities = <String, Map<String, ImageInfo>>{};
    for (final image in _images) {
      identities.putIfAbsent(_identity(image), () => {})[image.reference] =
          image;
    }
    final aliases = <String, List<ImageInfo>>{
      for (final entry in identities.entries)
        entry.key: entry.value.values.toList(),
    };
    final grouped = [
      for (final entry in aliases.entries) _row(entry.key, entry.value),
    ];
    final raw = <ResourceRow>[];
    for (final entry in identities.entries) {
      for (final image in entry.value.values) {
        final id = '${entry.key}:${image.reference}';
        aliases[id] = [image];
        raw.add(_row(id, [image]));
      }
    }
    final browser = ResourceBrowser(
      page: '镜像',
      rows: grouped,
      raw: raw,
      layout: widget.layout,
      empty: _EmptyState(onPull: _openPullDialog),
      detail: (row, back) {
        final tags = aliases[row.id]!;
        final image = tags.first;
        return ResourceDetailTabs(
          onBack: back,
          backLabel: '返回镜像列表',
          tabs: {
            '信息': _ImageDetailView(
              key: ValueKey(image.reference),
              service: widget.service,
              reference: image.reference,
              expectedId: image.digest,
              onExported: (receipt) {
                if (mounted) setState(() => _lastExportReceipt = receipt);
              },
            ),
            '引用与保护': ResourceProtectionDetail(row: row),
            '镜像标签': ListView(
              padding: const EdgeInsets.all(16),
              children: [
                for (final alias in tags)
                  ListTile(
                    title: CopyValue(value: alias.reference),
                    trailing: _deleteButton(alias),
                  ),
              ],
            ),
          },
        );
      },
    );
    return _error == null
        ? browser
        : Column(
            children: [
              Text('刷新失败：$_error'),
              Expanded(child: browser),
            ],
          );
  }

  String _identity(ImageInfo image) => switch (image.digest) {
    final String id when isFullImageId(id) => id,
    _ => 'ref:${image.reference}:${image.digest}:${image.createdAt}',
  };

  ResourceProtection _evidence(ImageInfo image) =>
      _protection[(kind: 'image', identity: _identity(image))] ??
      const ResourceProtection(
        incomplete: true,
        directoryKnown: false,
        reasons: {'inventoryIncomplete'},
      );

  bool _deletable(ResourceProtection p) =>
      !p.incomplete && !p.builtin && !p.inUse && !p.retained;
  bool _canDelete(ImageInfo image) =>
      !_refreshing &&
      _error == null &&
      isFullImageId(image.digest ?? '') &&
      _deletable(_evidence(image));

  Widget _deleteButton(ImageInfo image) {
    final deleting = _deleting.contains(image.reference);
    final allowed = _canDelete(image);
    return IconButton(
      tooltip: deleting
          ? '删除中'
          : allowed
          ? '删除'
          : '不可删除，查看引用与保护',
      icon: deleting
          ? const GcmInlineSpinner()
          : const Icon(Icons.delete_outline, size: 18),
      onPressed: deleting || !allowed ? null : () => _confirmDelete(image),
    );
  }

  ResourceRow _row(String id, List<ImageInfo> aliases) {
    final image = aliases.first;
    final evidence = _evidence(image);
    return ResourceRow(
      id: id,
      name: image.displayReference,
      type: image.isDangling ? '悬空' : '已标记',
      searchTerms: aliases.expand(
        (alias) => [alias.displayReference, ...alias.repoDigests],
      ),
      protection: evidence,
      subtitle: Wrap(
        spacing: 8,
        children: [
          Text(formatImageSize(image.sizeBytes)),
          if (image.createdAt != null) Text(_formatDate(image.createdAt!)),
          if (image.isDangling) const Text('悬空'),
          if (aliases.length > 1) Text('${aliases.length} 个标签'),
          if (evidence.incomplete) const Text('待核实'),
        ],
      ),
      trailing: aliases.length == 1 ? _deleteButton(image) : null,
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onPull});

  final VoidCallback onPull;

  @override
  Widget build(BuildContext context) {
    // ui-ia.md 四态模板：空态 = 图标 + 一句话 + 主操作。
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.layers_outlined,
            size: 40,
            color: Theme.of(context).colorScheme.outline,
          ),
          const SizedBox(height: 12),
          Text('暂无镜像，拉取一个开始使用', style: Theme.of(context).textTheme.bodyMedium),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: onPull,
            icon: const Icon(Icons.download, size: 18),
            label: const Text('拉取镜像'),
          ),
        ],
      ),
    );
  }
}

class _ErrorState extends StatelessWidget {
  const _ErrorState({required this.error, required this.onRetry});

  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final message = switch (error) {
      GcmException e => '${e.message}（${e.code.wireName}）',
      _ => '$error',
    };
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.error_outline,
            size: 40,
            color: Theme.of(context).colorScheme.error,
          ),
          const SizedBox(height: 12),
          Text(message, style: Theme.of(context).textTheme.bodyMedium),
          const SizedBox(height: 16),
          OutlinedButton(onPressed: onRetry, child: const Text('重试')),
        ],
      ),
    );
  }
}

/// 检查器详情：image_inspect 的配置摘要（验收 1）。
class _ImageDetailView extends StatefulWidget {
  const _ImageDetailView({
    super.key,
    required this.service,
    required this.reference,
    required this.expectedId,
    this.onExported,
  });

  final ImageService service;
  final String reference;
  final String? expectedId;
  final ValueChanged<Map<String, Object?>>? onExported;

  @override
  State<_ImageDetailView> createState() => _ImageDetailViewState();
}

class _ImageDetailViewState extends State<_ImageDetailView>
    with AutomaticKeepAliveClientMixin {
  ImageInspection? _inspection;
  Object? _error;
  bool _exporting = false;

  @override
  bool get wantKeepAlive => true;

  Future<void> _exportArchive() async {
    setState(() => _exporting = true);
    try {
      final file = await getSaveLocation(
        acceptedTypeGroups: const [_imageArchiveType],
        suggestedName:
            '${widget.reference.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_')}.tar',
      );
      if (file == null || !mounted) return;
      final path = file.path.endsWith('.tar') ? file.path : '${file.path}.tar';
      final current = await widget.service.inspect(widget.reference);
      if (current.digest == null || current.digest != widget.expectedId) {
        throw StateError('镜像标签指向的 ID 已变更，请刷新列表。');
      }
      final receipt = await widget.service.archives.save(
        widget.reference,
        path,
      );
      widget.onExported?.call(receipt);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('镜像已导出'),
          content: SizedBox(
            width: 540,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(receipt['path']! as String),
                const SizedBox(height: 12),
                Text('Docker context：${receipt['context']}'),
                const Text('SHA-256'),
                CopyValue(value: receipt['sha256']! as String),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('好'),
            ),
          ],
        ),
      );
    } catch (error) {
      if (mounted) await _showArchiveError(context, '导出失败', error);
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final inspection = await widget.service.inspect(widget.reference);
      if (widget.expectedId != null && inspection.digest != widget.expectedId) {
        throw StateError('镜像标签指向的 ID 已变更，请刷新列表。');
      }
      if (mounted) setState(() => _inspection = inspection);
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  widget.reference,
                  style: theme.textTheme.titleLarge,
                ),
              ),
              OutlinedButton.icon(
                onPressed: _inspection == null || _exporting
                    ? null
                    : _exportArchive,
                icon: _exporting
                    ? const GcmInlineSpinner()
                    : const Icon(Icons.save_alt, size: 18),
                label: const Text('导出镜像'),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Expanded(
            child: switch ((_inspection, _error)) {
              (_, final Object error) => _ErrorState(
                error: error,
                onRetry: () {
                  setState(() => _error = null);
                  unawaited(_load());
                },
              ),
              (null, null) => const Center(child: CircularProgressIndicator()),
              (final ImageInspection inspection, null) => ListView(
                children: [
                  SectionCard(
                    title: '概览',
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _kv(
                          '镜像引用',
                          inspection.reference,
                          valueWidget: CopyValue(value: inspection.reference),
                        ),
                        _kv(
                          '摘要',
                          inspection.digest ?? '-',
                          valueWidget: inspection.digest == null
                              ? null
                              : CopyValue(value: inspection.digest!),
                        ),
                        _kv('大小', formatImageSize(inspection.sizeBytes)),
                        _kv('层数', '${inspection.layers}'),
                        _kv('平台', inspection.platforms.join('、')),
                      ],
                    ),
                  ),
                  const SizedBox(height: 24),
                  SectionCard(
                    title: '镜像配置',
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _kv(
                          '入口命令',
                          (inspection.entrypoint + inspection.cmd).join(' '),
                          mono: true,
                        ),
                        _kv(
                          '暴露端口',
                          inspection.exposedPorts.isEmpty
                              ? '-'
                              : inspection.exposedPorts.join('、'),
                          mono: true,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 24),
                  SectionCard(
                    title: '环境变量',
                    child: inspection.env.isEmpty
                        ? _dash(context)
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final env in inspection.env)
                                _EnvRow(entry: env),
                            ],
                          ),
                  ),
                  const SizedBox(height: 24),
                  SectionCard(
                    title: '标签',
                    child: inspection.labels.isEmpty
                        ? _dash(context)
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final entry in inspection.labels.entries)
                                _kv(
                                  entry.key,
                                  entry.value,
                                  valueWidget: CopyValue(value: entry.value),
                                ),
                            ],
                          ),
                  ),
                ],
              ),
            },
          ),
        ],
      ),
    );
  }

  Widget _kv(
    String label,
    String value, {
    bool mono = false,
    Widget? valueWidget,
  }) {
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
                  value.isEmpty ? '-' : value,
                  style: mono
                      ? monoTextStyle(context)
                      : theme.textTheme.bodyMedium,
                ),
          ),
        ],
      ),
    );
  }

  Widget _dash(BuildContext context) => Text(
    '-',
    style: Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: GcmColors.textSecondary(context)),
  );
}

/// 单条环境变量：KEY=VALUE 拆分，VALUE 用 MaskedValue 打码。
class _EnvRow extends StatelessWidget {
  const _EnvRow({required this.entry});

  final String entry;

  @override
  Widget build(BuildContext context) {
    final separator = entry.indexOf('=');
    final key = separator < 0 ? entry : entry.substring(0, separator);
    final value = separator < 0 ? '' : entry.substring(separator + 1);
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 110,
            child: Text(
              key,
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
          ),
          Expanded(child: MaskedValue(value: value)),
        ],
      ),
    );
  }
}

/// 拉取对话框（验收 2）：输入引用 → 进度条实时更新 → 可取消。
class _PullDialog extends StatefulWidget {
  const _PullDialog({required this.service});

  final ImageService service;

  @override
  State<_PullDialog> createState() => _PullDialogState();
}

class _PullDialogState extends State<_PullDialog> {
  final _referenceController = TextEditingController();
  final _platformController = TextEditingController();

  bool _pulling = false;
  ImagePullProgress? _progress;
  String? _error;
  String? _pullId;

  @override
  void dispose() {
    _referenceController.dispose();
    _platformController.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    final reference = _referenceController.text.trim();
    if (reference.isEmpty) return;
    final platform = _platformController.text.trim();
    final pullId = widget.service.newPullId();
    setState(() {
      _pulling = true;
      _error = null;
      _pullId = pullId;
    });
    try {
      final outcome = await widget.service.pull(
        reference: reference,
        platform: platform.isEmpty ? null : platform,
        pullId: pullId,
        onProgress: (progress) {
          if (mounted) setState(() => _progress = progress);
        },
      );
      if (!mounted) return;
      switch (outcome) {
        case ImagePullCompleted():
          Navigator.of(context).pop(true);
        case ImagePullCancelled():
          Navigator.of(context).pop(false);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _pulling = false;
        _error = e is GcmException ? e.message : '$e';
      });
    }
  }

  Future<void> _cancel() async {
    final pullId = _pullId;
    if (pullId != null) await widget.service.cancelPull(pullId);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final progress = _progress;
    return AlertDialog(
      title: const Text('拉取镜像'),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!_pulling) ...[
              TextField(
                controller: _referenceController,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: '镜像引用',
                  hintText: 'name:tag（如 alpine:3.19，缺省 :latest）',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (_) => _start(),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _platformController,
                decoration: const InputDecoration(
                  labelText: '平台（可选）',
                  hintText: 'linux/arm64，缺省为本机架构',
                  border: OutlineInputBorder(),
                ),
              ),
            ] else ...[
              LinearProgressIndicator(value: progress?.fraction),
              const SizedBox(height: 8),
              Text(
                progress == null
                    ? '正在连接镜像仓库…'
                    : '${progress.description ?? '下载中'}'
                          '${progress.completedBytes > 0 || progress.totalBytes != null ? ' · ${formatImageSize(progress.completedBytes)}' : ''}'
                          '${progress.totalBytes != null ? ' / ${formatImageSize(progress.totalBytes!)}' : ''}',
                style: theme.textTheme.bodySmall,
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (_pulling)
          TextButton(onPressed: _cancel, child: const Text('取消拉取'))
        else ...[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(onPressed: _start, child: const Text('拉取')),
        ],
      ],
    );
  }
}

/// 镜像大小的人类可读格式（B/KB/MB/GB，一位小数）。
String formatImageSize(int? bytes) {
  if (bytes == null) return '-';
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024.0;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(1)} ${units[unit]}';
}

String _formatDate(DateTime time) =>
    '${time.year}-${time.month.toString().padLeft(2, '0')}-'
    '${time.day.toString().padLeft(2, '0')}';

const _imageArchiveType = XTypeGroup(
  label: 'Docker 镜像归档',
  extensions: ['tar'],
  uniformTypeIdentifiers: ['public.tar-archive'],
);

Future<void> _showArchiveError(
  BuildContext context,
  String title,
  Object error,
) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(title),
    content: Text(
      error is GcmException
          ? '${error.message}${error.hint == null ? '' : '\n${error.hint}'}'
          : '无法处理镜像归档，请检查文件、权限和 Docker context。',
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('好'),
      ),
    ],
  ),
);

class _ExportReceiptBanner extends StatelessWidget {
  const _ExportReceiptBanner({required this.receipt, required this.onDismiss});

  final Map<String, Object?> receipt;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final path = receipt['path'] as String? ?? '';
    final sha256 = receipt['sha256'] as String? ?? '';
    return Material(
      color: theme.colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            const Icon(Icons.check_circle_outline, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('镜像已导出：$path', style: theme.textTheme.bodySmall),
                  if (sha256.isNotEmpty) CopyValue(value: sha256),
                ],
              ),
            ),
            IconButton(
              tooltip: '关闭',
              onPressed: onDismiss,
              icon: const Icon(Icons.close, size: 16),
            ),
          ],
        ),
      ),
    );
  }
}

class _ImageArchiveImportDialog extends StatefulWidget {
  const _ImageArchiveImportDialog({
    required this.fileName,
    this.computeChecksum,
  });
  final String fileName;
  final Future<String> Function()? computeChecksum;

  @override
  State<_ImageArchiveImportDialog> createState() =>
      _ImageArchiveImportDialogState();
}

class _ImageArchiveImportDialogState extends State<_ImageArchiveImportDialog> {
  final _checksumController = TextEditingController();
  String _checksum = '';
  bool _confirm = false;
  bool _computing = false;
  String? _computeError;

  @override
  void initState() {
    super.initState();
    final compute = widget.computeChecksum;
    if (compute != null) {
      _computing = true;
      unawaited(
        compute().then(
          (digest) {
            if (!mounted) return;
            final normalized = digest.trim().toLowerCase();
            setState(() {
              _computing = false;
              if (_checksumController.text.trim().isEmpty) {
                _checksumController.text = normalized;
                _checksum = normalized;
              }
            });
          },
          onError: (Object error) {
            if (!mounted) return;
            setState(() {
              _computing = false;
              _computeError = error is GcmException ? error.message : '$error';
            });
          },
        ),
      );
    }
  }

  @override
  void dispose() {
    _checksumController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final valid = RegExp(r'^[a-f0-9]{64}$').hasMatch(_checksum);
    return AlertDialog(
      title: const Text('导入镜像'),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.fileName),
            Text(
              _computing
                  ? '正在计算归档 SHA-256…'
                  : '已自动计算或粘贴导出时显示的 SHA-256。校验不符不会导入。',
            ),
            TextField(
              controller: _checksumController,
              decoration: InputDecoration(
                labelText: 'SHA-256',
                suffixIcon: _computing
                    ? const Padding(
                        padding: EdgeInsets.all(12),
                        child: GcmInlineSpinner(),
                      )
                    : null,
              ),
              onChanged: (value) =>
                  setState(() => _checksum = value.trim().toLowerCase()),
            ),
            if (_computeError != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '自动计算校验和失败，请手动输入：$_computeError',
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: Theme.of(context).colorScheme.error),
                ),
              ),
            CheckboxListTile(
              value: _confirm,
              onChanged: (value) => setState(() => _confirm = value == true),
              title: const Text('确认 Docker 可能覆盖归档中的同名 tag；不会启动容器。'),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: valid && _confirm
              ? () => Navigator.of(context).pop(_checksum)
              : null,
          child: const Text('校验并导入'),
        ),
      ],
    );
  }
}

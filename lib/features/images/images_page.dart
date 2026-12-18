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
import '../../app/refresh_scope.dart';
import '../../app/section_widgets.dart';
import '../../services/errors.dart';
import '../../services/image_deletion_audit.dart';
import '../../services/image_models.dart';
import '../../services/image_service.dart';
import '../../services/resource_events.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart' hide formatBytes;
import '../../services/resource_protection.dart';
import '../../ui/desktop_layout.dart';
import '../resource_browser.dart';
import '../system/readiness_controller.dart';
import 'image_detail_tabs.dart';
import 'image_dialogs.dart';

enum _ImageFilter { dangling, unused, protected, reclaimable }

class _ActivePull extends ChangeNotifier {
  _ActivePull({required this.pullId, required this.reference});

  final String pullId;
  final String reference;
  ImagePullProgress? progress;
  String? error;
  bool done = false;
  bool cancelled = false;
  bool inBackground = false;
  bool _disposed = false;

  bool get isDisposed => _disposed;

  void update() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    super.dispose();
  }
}

class _ImageTaskBannerState {
  const _ImageTaskBannerState({
    required this.label,
    required this.running,
    this.error,
    this.output,
    this.exitCode,
    this.truncated = false,
  });

  final String label;
  final bool running;
  final String? error;
  final String? output;
  final int? exitCode;
  final bool truncated;
}

/// 镜像列表页：工具栏（搜索/计数/拉取/构建/清理/刷新）+ 行列表。
class ImagesPage extends StatefulWidget {
  const ImagesPage({
    super.key,
    required this.service,
    required this.controller,
    required this.onOpenRuntime,
    this.layout,
    this.readProtection,
    this.onRunFromImage,
    this.onOpenContainer,
    this.onOpenDirectory,
  });

  final ImageService service;
  final DesktopLayout? layout;
  final ReadResourceProtection? readProtection;
  final ReadinessController controller;

  /// 「打开引导检查」次按钮（跳到运行时页），与占位页语义一致。
  final VoidCallback onOpenRuntime;

  /// Optional callback invoked when user taps 「从此镜像运行」.
  final ValueChanged<String>? onRunFromImage;

  /// Optional callback invoked when user taps a container reference.
  final ValueChanged<String>? onOpenContainer;

  /// Optional callback invoked when user taps a management directory reference.
  final ValueChanged<String>? onOpenDirectory;

  @override
  State<ImagesPage> createState() => _ImagesPageState();
}

class _ImagesPageState extends State<ImagesPage>
    with AppRefreshSubscriber<ImagesPage> {
  List<ImageInfo> _images = const [];
  bool _loading = true;
  bool _wasReady = false;
  Object? _error;
  GcmException? _protectionError;
  Map<ResourceKey, ResourceProtection> _protection = const {};
  bool _refreshing = false;
  final Set<String> _deleting = <String>{};
  final Set<String> _exporting = <String>{};
  final Set<_ImageFilter> _filters = <_ImageFilter>{};
  bool _importing = false;
  bool _pruning = false;
  Map<String, Object?>? _lastExportReceipt;
  _ActivePull? _activePull;
  _ImageTaskBannerState? _taskBanner;
  bool _disposed = false;

  bool get _ready => widget.controller.readiness?.ready ?? false;

  @override
  Set<ResourceDomain> get refreshDomains => const {
    ResourceDomain.images,
    ResourceDomain.projects,
    ResourceDomain.containers,
    ResourceDomain.compose,
    ResourceDomain.system,
  };

  @override
  void onAppRefresh(Set<ResourceDomain> domains) {
    if (!_ready || _refreshing) return;
    unawaited(_refresh());
  }

  void _disposePullDeferred(_ActivePull? target) {
    if (target == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => target.dispose());
  }

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_syncWithReadiness);
    _syncWithReadiness();
  }

  @override
  void dispose() {
    _disposed = true;
    final active = _activePull;
    _activePull = null;
    _disposePullDeferred(active);
    widget.controller.removeListener(_syncWithReadiness);
    super.dispose();
  }

  /// 就绪状态变化时接/断数据（D8：未就绪是全局态）。
  void _syncWithReadiness() {
    final ready = _ready;
    final becameReady = ready && !_wasReady;
    _wasReady = ready;
    if (becameReady || (ready && _loading && _error == null)) {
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

  _ActivePull _startPull(String reference, String? platform) {
    final previous = _activePull;
    final pullId = widget.service.newPullId();
    final state = _ActivePull(pullId: pullId, reference: reference);
    if (mounted) {
      setState(() => _activePull = state);
    } else {
      _activePull = state;
    }
    _disposePullDeferred(previous);
    unawaited(
      widget.service
          .pull(
            reference: reference,
            platform: platform,
            pullId: pullId,
            onProgress: (progress) {
              state.progress = progress;
              state.update();
            },
          )
          .then(
            (outcome) {
              state.done = true;
              state.cancelled = outcome is ImagePullCancelled;
              state.update();
              if (!_disposed && mounted) {
                if (outcome is ImagePullCompleted) {
                  unawaited(_refresh());
                  if (state.inBackground) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('镜像已拉取：${state.reference}')),
                    );
                  }
                }
                if (identical(_activePull, state) && state.inBackground) {
                  setState(() => _activePull = null);
                  _disposePullDeferred(state);
                } else {
                  setState(() {});
                }
              }
            },
            onError: (Object error) {
              state.error = error is GcmException ? error.message : '$error';
              state.done = true;
              state.update();
              if (!_disposed && mounted) {
                setState(() {});
              }
            },
          ),
    );
    return state;
  }

  Future<void> _openPullDialog({String? initialReference}) async {
    final result = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (context) => _PullDialog(
        service: widget.service,
        initialReference: initialReference,
        onStartPull: _startPull,
      ),
    );
    if (!mounted) return;
    if (result == 'background') {
      final active = _activePull;
      if (active != null && active.done) {
        if (!active.cancelled && active.error == null) {
          setState(() => _activePull = null);
          _disposePullDeferred(active);
          await _refresh();
          return;
        }
      }
      setState(() {});
      return;
    }
    final active = _activePull;
    if (active != null && !active.inBackground) {
      setState(() => _activePull = null);
      _disposePullDeferred(active);
    }
    if (result == 'completed') await _refresh();
  }

  Future<void> _openBuildDialog() async {
    if (_taskBanner?.running == true) return;
    final request = await showImageBuildDialog(context);
    if (!mounted || request == null) return;
    final label = request.tag == null ? request.contextDir : request.tag!;
    setState(() {
      _taskBanner = _ImageTaskBannerState(label: '构建镜像 $label', running: true);
    });
    try {
      final result = await widget.service.buildImage(
        contextDir: request.contextDir,
        dockerfile: request.dockerfile,
        tag: request.tag,
        target: request.target,
        platform: request.platform,
        buildArgs: request.buildArgs,
        noCache: request.noCache,
      );
      if (!mounted) return;
      setState(() {
        _taskBanner = _ImageTaskBannerState(
          label: '镜像构建完成：$label',
          running: false,
          output: result.output,
          exitCode: result.exitCode,
          truncated: result.truncated,
        );
      });
      await _refresh();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _taskBanner = _ImageTaskBannerState(
          label: '镜像构建失败：$label',
          running: false,
          error: error is GcmException
              ? [error.message, ?error.hint].join('\n')
              : '$error',
        );
      });
    }
  }

  Future<void> _tagImage(ImageInfo image) async {
    final target = await showImageTagDialog(
      context,
      source: image.displayReference,
    );
    if (!mounted || target == null) return;
    try {
      await widget.service.tagImage(image.reference, target);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已添加标签：$target')));
      await _refresh();
    } catch (error) {
      if (mounted) await _showImageError(context, '添加标签失败', error);
    }
  }

  Future<void> _pushImage(ImageInfo image) async {
    if (image.isDangling || _taskBanner?.running == true) return;
    final confirmed = await showImagePushConfirmDialog(
      context,
      reference: image.reference,
    );
    if (!mounted || !confirmed) return;
    setState(() {
      _taskBanner = _ImageTaskBannerState(
        label: '推送镜像 ${image.reference}',
        running: true,
      );
    });
    try {
      final result = await widget.service.pushImage(image.reference);
      if (!mounted) return;
      setState(() {
        _taskBanner = _ImageTaskBannerState(
          label: '镜像推送完成：${result.reference}',
          running: false,
          output: result.output,
          exitCode: result.exitCode,
          truncated: result.truncated,
        );
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _taskBanner = _ImageTaskBannerState(
          label: '镜像推送失败：${image.reference}',
          running: false,
          error: error is GcmException
              ? [error.message, ?error.hint].join('\n')
              : '$error',
        );
      });
    }
  }

  Future<void> _pruneImages() async {
    if (_pruning) return;
    final choice = await showImagePruneConfirmDialog(context);
    if (!mounted || choice == null) return;
    setState(() => _pruning = true);
    try {
      final result = await widget.service.pruneImages(all: choice.all);
      if (!mounted) return;
      setState(() => _pruning = false);
      final reclaimed = result.reclaimedBytes == null
          ? ''
          : '，释放 ${formatBytes(result.reclaimedBytes)}';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已清理 ${result.deleted.length} 个镜像 / '
            '${result.untagged.length} 个标签$reclaimed',
          ),
        ),
      );
      await _refresh();
    } on ImageDeletionBlocked catch (error) {
      if (!mounted) return;
      setState(() => _pruning = false);
      await _showImageError(
        context,
        error.reason == 'keep' ? '清理已阻止（受保留保护）' : '清理已阻止',
        error,
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _pruning = false);
      await _showImageError(context, '清理镜像失败', error);
    }
  }

  Future<void> _exportArchive(ImageInfo image) async {
    if (_exporting.contains(image.reference)) return;
    setState(() => _exporting.add(image.reference));
    try {
      final file = await getSaveLocation(
        acceptedTypeGroups: const [_imageArchiveType],
        suggestedName:
            '${image.reference.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_')}.tar',
      );
      if (file == null || !mounted) return;
      final path = file.path.endsWith('.tar') ? file.path : '${file.path}.tar';
      final current = await widget.service.inspect(image.reference);
      if (current.digest == null || current.digest != image.digest) {
        throw StateError('镜像标签指向的 ID 已变更，请刷新列表。');
      }
      final receipt = await widget.service.archives.save(image.reference, path);
      if (!mounted) return;
      setState(() {
        _exporting.remove(image.reference);
        _lastExportReceipt = receipt;
      });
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
      if (mounted) {
        setState(() => _exporting.remove(image.reference));
        await _showArchiveError(context, '导出失败', error);
      }
    } finally {
      if (mounted) setState(() => _exporting.remove(image.reference));
    }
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
              foregroundColor: Theme.of(context).colorScheme.onError,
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
        _buildFilterBar(context),
        if (_activePull case final pull? when pull.inBackground)
          _BackgroundPullBanner(
            pull: pull,
            onCancel: () => unawaited(widget.service.cancelPull(pull.pullId)),
            onRetry: () {
              final ref = pull.reference;
              setState(() => _activePull = null);
              _disposePullDeferred(pull);
              unawaited(_openPullDialog(initialReference: ref));
            },
            onDismiss: () {
              setState(() => _activePull = null);
              _disposePullDeferred(pull);
            },
          ),
        if (_taskBanner case final banner?)
          _ImageTaskBanner(
            state: banner,
            onViewOutput: banner.output == null
                ? null
                : () => unawaited(
                    showImageOutputDialog(
                      context,
                      title: banner.label,
                      output: banner.output!,
                      exitCode: banner.exitCode,
                      truncated: banner.truncated,
                    ),
                  ),
            onDismiss: banner.running
                ? null
                : () => setState(() => _taskBanner = null),
          ),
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

  Widget _buildFilterBar(BuildContext context) {
    Widget chip(_ImageFilter filter, String label, String keyName) {
      final selected = _filters.contains(filter);
      return FilterChip(
        key: Key(keyName),
        label: Text(label),
        selected: selected,
        visualDensity: VisualDensity.compact,
        onSelected: (value) => setState(() {
          if (value) {
            _filters.add(filter);
          } else {
            _filters.remove(filter);
          }
        }),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 6),
      child: Wrap(
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          chip(_ImageFilter.dangling, '仅悬空', 'images-filter-dangling'),
          chip(_ImageFilter.unused, '未使用', 'images-filter-unused'),
          chip(_ImageFilter.protected, '受保护', 'images-filter-protected'),
          chip(_ImageFilter.reclaimable, '可回收', 'images-filter-reclaimable'),
          if (_filters.isNotEmpty)
            TextButton(
              onPressed: () => setState(_filters.clear),
              child: const Text('清除筛选'),
            ),
        ],
      ),
    );
  }

  bool _matchesFilters(List<ImageInfo> aliases) {
    if (_filters.isEmpty) return true;
    final image = aliases.first;
    final evidence = _evidence(image);
    for (final filter in _filters) {
      switch (filter) {
        case _ImageFilter.dangling:
          if (!aliases.every((a) => a.isDangling)) return false;
        case _ImageFilter.unused:
          if (evidence.inUse) return false;
        case _ImageFilter.protected:
          if (!evidence.builtin && !evidence.inUse && !evidence.retained) {
            return false;
          }
        case _ImageFilter.reclaimable:
          if (evidence.group != ResourceProtectionGroup.reclaimable) {
            return false;
          }
      }
    }
    return true;
  }

  Widget _buildToolbar(BuildContext context) {
    final theme = Theme.of(context);
    final unique = _images.map(_identity).toSet();
    final dangling = _images
        .where((image) => image.isDangling)
        .map(_identity)
        .toSet();
    final taskBusy = _taskBanner?.running == true;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 8),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            '共 ${unique.length} 个镜像（悬空 ${dangling.length}）',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.outline,
            ),
          ),
          OutlinedButton.icon(
            onPressed: taskBusy ? null : _openBuildDialog,
            icon: const Icon(Icons.build_outlined, size: 17),
            label: const Text('构建镜像'),
          ),
          OutlinedButton.icon(
            onPressed: _importing ? null : _importArchive,
            icon: _importing
                ? const GcmInlineSpinner()
                : const Icon(Icons.file_open_outlined, size: 18),
            label: const Text('导入镜像'),
          ),
          OutlinedButton.icon(
            onPressed: _pruning || _refreshing ? null : _pruneImages,
            icon: _pruning
                ? const GcmInlineSpinner()
                : const Icon(Icons.cleaning_services_outlined, size: 17),
            label: const Text('清理镜像'),
          ),
          FilledButton.tonalIcon(
            onPressed:
                _activePull != null &&
                    _activePull!.inBackground &&
                    !_activePull!.done
                ? null
                : _openPullDialog,
            icon: const Icon(Icons.download, size: 18),
            label: const Text('拉取镜像'),
          ),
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
      for (final entry in aliases.entries)
        if (_matchesFilters(entry.value)) _row(entry.key, entry.value),
    ];
    final raw = <ResourceRow>[];
    for (final entry in identities.entries) {
      for (final image in entry.value.values) {
        final id = '${entry.key}:${image.reference}';
        aliases[id] = [image];
        if (_matchesFilters([image])) raw.add(_row(id, [image]));
      }
    }
    final browser = ResourceBrowser(
      page: '镜像',
      rows: grouped,
      raw: raw,
      layout: widget.layout,
      empty: _filters.isNotEmpty
          ? const Center(child: Text('没有匹配的镜像'))
          : _EmptyState(onPull: _openPullDialog),
      detail: (row, back) {
        final tags = aliases[row.id]!;
        final image = tags.first;
        final exporting = _exporting.contains(image.reference);
        final canRun =
            widget.onRunFromImage != null &&
            (!image.isDangling || image.digest != null);
        return DetailTabScaffold(
          title: image.displayReference,
          subtitle: [
            formatImageSize(image.sizeBytes),
            if (image.createdAt != null) _formatDate(image.createdAt!),
            if (image.isDangling) '悬空',
            if (tags.length > 1) '${tags.length} 个标签',
          ].join(' · '),
          onBack: back,
          backLabel: '返回镜像列表',
          actions: [
            Tooltip(
              message: widget.onRunFromImage == null
                  ? '当前入口暂不支持直接运行'
                  : (canRun ? '使用此镜像创建容器' : '悬空镜像缺少有效摘要'),
              child: FilledButton.tonalIcon(
                onPressed: canRun
                    ? () => widget.onRunFromImage!(image.reference)
                    : null,
                icon: const Icon(Icons.play_arrow_outlined, size: 17),
                label: const Text('从此镜像运行'),
              ),
            ),
            OutlinedButton.icon(
              onPressed: () => _tagImage(image),
              icon: const Icon(Icons.label_outline, size: 17),
              label: const Text('打标签'),
            ),
            Tooltip(
              message: image.isDangling ? '悬空镜像需先打标签才能推送' : '推送到仓库',
              child: OutlinedButton.icon(
                onPressed: image.isDangling || _taskBanner?.running == true
                    ? null
                    : () => _pushImage(image),
                icon: const Icon(Icons.upload_outlined, size: 17),
                label: const Text('推送'),
              ),
            ),
            OutlinedButton.icon(
              onPressed: exporting ? null : () => _exportArchive(image),
              icon: exporting
                  ? const GcmInlineSpinner()
                  : const Icon(Icons.save_alt, size: 17),
              label: const Text('导出镜像'),
            ),
            if (tags.length == 1)
              _deleteButton(image, tooltipOverride: '删除当前镜像'),
          ],
          tabs: [
            DetailTab(
              label: '信息',
              child: _ImageDetailView(
                key: ValueKey(image.reference),
                service: widget.service,
                reference: image.reference,
                expectedId: image.digest,
              ),
            ),
            DetailTab(
              label: '标签/层',
              badge: tags.length > 1 ? tags.length : null,
              child: ImageTagsAndLayersTab(
                key: ValueKey('layers:${image.reference}'),
                service: widget.service,
                reference: image.reference,
                tags: tags,
                deleteButtonBuilder: _deleteButton,
                onAddTag: () => _tagImage(image),
                onPush: _pushImage,
              ),
            ),
            DetailTab(
              label: '引用关系',
              badge: row.protection.references.isNotEmpty
                  ? row.protection.references.length
                  : null,
              child: ImageReferencesTab(
                row: row,
                onOpenContainer: widget.onOpenContainer,
                onOpenDirectory: widget.onOpenDirectory,
              ),
            ),
            DetailTab(
              label: '审计',
              child: ImageAuditTab(
                key: ValueKey('audit:${image.reference}'),
                service: widget.service,
                reference: image.reference,
                imageId: image.digest,
              ),
            ),
          ],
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

  Widget _deleteButton(ImageInfo image, {String? tooltipOverride}) {
    final deleting = _deleting.contains(image.reference);
    final allowed = _canDelete(image);
    return IconButton(
      tooltip: deleting
          ? '删除中'
          : allowed
          ? (tooltipOverride ?? '删除')
          : '不可删除，查看引用关系',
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
  });

  final ImageService service;
  final String reference;
  final String? expectedId;

  @override
  State<_ImageDetailView> createState() => _ImageDetailViewState();
}

class _ImageDetailViewState extends State<_ImageDetailView>
    with AutomaticKeepAliveClientMixin {
  ImageInspection? _inspection;
  Object? _error;

  @override
  bool get wantKeepAlive => true;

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
    return Padding(
      padding: const EdgeInsets.all(16),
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
              actions: [
                TextButton(
                  onPressed: () => unawaited(
                    showImageRawInspectDialog(
                      context,
                      reference: widget.reference,
                      service: widget.service,
                    ),
                  ),
                  child: const Text('原始 JSON'),
                ),
              ],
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
            const SizedBox(height: 16),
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
            const SizedBox(height: 16),
            SectionCard(
              title: '环境变量',
              child: inspection.env.isEmpty
                  ? _dash(context)
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final env in inspection.env) _EnvRow(entry: env),
                      ],
                    ),
            ),
            const SizedBox(height: 16),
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

/// 拉取对话框（验收 2）：输入引用 → 进度条实时更新 → 可取消或转入后台横幅。
class _PullDialog extends StatefulWidget {
  const _PullDialog({
    required this.service,
    required this.onStartPull,
    this.initialReference,
  });

  final ImageService service;
  final _ActivePull Function(String reference, String? platform) onStartPull;
  final String? initialReference;

  @override
  State<_PullDialog> createState() => _PullDialogState();
}

class _PullDialogState extends State<_PullDialog> {
  late final _referenceController = TextEditingController(
    text: widget.initialReference ?? '',
  );
  final _platformController = TextEditingController();
  _ActivePull? _pull;
  String? _error;

  @override
  void dispose() {
    if (_pull case final pull? when !pull.isDisposed) {
      pull.removeListener(_onPullChanged);
    }
    _referenceController.dispose();
    _platformController.dispose();
    super.dispose();
  }

  void _onPullChanged() {
    final pull = _pull;
    if (!mounted || pull == null || pull.inBackground) return;
    if (pull.done) {
      pull.removeListener(_onPullChanged);
      if (pull.error != null) {
        setState(() {
          _error = pull.error;
          _pull = null;
        });
      } else {
        Navigator.of(context).pop(pull.cancelled ? 'cancelled' : 'completed');
      }
      return;
    }
    setState(() {});
  }

  void _start() {
    final reference = _referenceController.text.trim();
    if (reference.isEmpty) return;
    final platform = _platformController.text.trim();
    setState(() => _error = null);
    final pull = widget.onStartPull(
      reference,
      platform.isEmpty ? null : platform,
    );
    if (_pull case final previous? when !previous.isDisposed) {
      previous.removeListener(_onPullChanged);
    }
    _pull = pull;
    pull.addListener(_onPullChanged);
    if (pull.done) {
      _onPullChanged();
    } else {
      setState(() {});
    }
  }

  Future<void> _cancel() async {
    final pull = _pull;
    if (pull != null) await widget.service.cancelPull(pull.pullId);
  }

  void _moveToBackground() {
    final pull = _pull;
    if (pull == null) return;
    pull.inBackground = true;
    if (!pull.isDisposed) pull.removeListener(_onPullChanged);
    Navigator.of(context).pop('background');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pull = _pull;
    final pulling = pull != null && !pull.done;
    final progress = pull?.progress;
    return PopScope(
      canPop: !pulling,
      child: AlertDialog(
        title: const Text('拉取镜像'),
        content: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!pulling) ...[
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
                  _formatPullProgress(progress),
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
          if (pulling) ...[
            TextButton(onPressed: _moveToBackground, child: const Text('后台运行')),
            TextButton(onPressed: _cancel, child: const Text('取消拉取')),
          ] else ...[
            TextButton(
              onPressed: () => Navigator.of(context).pop('cancelled'),
              child: const Text('取消'),
            ),
            FilledButton(onPressed: _start, child: const Text('拉取')),
          ],
        ],
      ),
    );
  }
}

String _formatPullProgress(ImagePullProgress? progress) => progress == null
    ? '正在连接镜像仓库…'
    : '${progress.description ?? '下载中'}'
          '${progress.completedBytes > 0 || progress.totalBytes != null ? ' · ${formatImageSize(progress.completedBytes)}' : ''}'
          '${progress.totalBytes != null ? ' / ${formatImageSize(progress.totalBytes!)}' : ''}';

class _BackgroundPullBanner extends StatelessWidget {
  const _BackgroundPullBanner({
    required this.pull,
    required this.onCancel,
    required this.onRetry,
    required this.onDismiss,
  });

  final _ActivePull pull;
  final VoidCallback onCancel;
  final VoidCallback onRetry;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: pull,
      builder: (context, _) {
        final failed = pull.error != null;
        return Material(
          color: failed
              ? theme.colorScheme.errorContainer
              : theme.colorScheme.secondaryContainer,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        failed
                            ? '拉取失败：${pull.reference} — ${pull.error}'
                            : '正在拉取：${pull.reference} · '
                                  '${_formatPullProgress(pull.progress)}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: failed
                              ? theme.colorScheme.onErrorContainer
                              : theme.colorScheme.onSecondaryContainer,
                        ),
                      ),
                      if (!failed && !pull.done) ...[
                        const SizedBox(height: 6),
                        LinearProgressIndicator(value: pull.progress?.fraction),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (failed) ...[
                  TextButton(onPressed: onRetry, child: const Text('重试')),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: onDismiss,
                    icon: const Icon(Icons.close, size: 16),
                  ),
                ] else if (!pull.done)
                  TextButton(onPressed: onCancel, child: const Text('取消拉取')),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ImageTaskBanner extends StatelessWidget {
  const _ImageTaskBanner({
    required this.state,
    this.onViewOutput,
    this.onDismiss,
  });

  final _ImageTaskBannerState state;
  final VoidCallback? onViewOutput;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final failed = state.error != null;
    final fg = failed
        ? theme.colorScheme.onErrorContainer
        : theme.colorScheme.onSecondaryContainer;
    return Material(
      color: failed
          ? theme.colorScheme.errorContainer
          : theme.colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    state.running ? '正在${state.label}…' : state.label,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: fg,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (state.error case final error?)
                    Text(
                      error,
                      style: theme.textTheme.bodySmall?.copyWith(color: fg),
                    ),
                  if (state.running) ...[
                    const SizedBox(height: 6),
                    const LinearProgressIndicator(),
                  ],
                ],
              ),
            ),
            if (onViewOutput != null)
              TextButton(onPressed: onViewOutput, child: const Text('查看输出')),
            if (onDismiss != null)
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

Future<void> _showImageError(
  BuildContext context,
  String title,
  Object error,
) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(title),
    content: SizedBox(
      width: 480,
      child: Text(
        error is GcmException
            ? '${error.message}\n错误码：${error.code.wireName}'
                  '${error.hint == null ? '' : '\n${error.hint}'}'
            : '$error',
      ),
    ),
    actions: [
      TextButton(
        autofocus: true,
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('好'),
      ),
    ],
  ),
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
          autofocus: true,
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

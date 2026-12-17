/// 项目详情（D11 终轮版）：标题栏操作组 + 镜像列表卡 + 成员容器表 +
/// 回收报告卡 + 底部构建日志面板（与卡片区块共存）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/container_models.dart';
import '../../services/container_service.dart';
import '../../services/errors.dart';
import '../../services/image_deletion_audit.dart';
import '../../services/image_footprint_service.dart';
import '../../services/image_service.dart';
import '../../services/kubernetes_service.dart';
import '../../services/project_service.dart';
import '../../ui/colors.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart';
import '../containers/container_detail.dart' show ContainerLogTab;
import '../containers/containers_page.dart' show ContainerStateDot;
import 'directory_cleanup_preview_dialog.dart';
import 'project_dialogs.dart';

/// 构建日志面板状态。
///
/// cancelled：构建/推送被用户取消。当前 ProjectBuildResult 无取消标记
/// （仅 exitCode），service 层不可区分取消与失败，故取消暂归 failed；
/// 保留此态待 service 暴露取消信号后映射。
enum BuildLogState { closed, running, success, failed, cancelled }

enum _FootprintPhase { calculating, ready, unavailable }

class _ImageFootprintState {
  const _ImageFootprintState(this.phase, [this.footprint]);

  final _FootprintPhase phase;
  final ImageDiskFootprint? footprint;
}

class ProjectDetailView extends StatefulWidget {
  const ProjectDetailView({
    super.key,
    required this.service,
    required this.containerService,
    required this.imageService,
    required this.footprintService,
    required this.project,
    this.kubernetes,
    this.appRoot,
    required this.onBack,
  });

  final ProjectService service;
  final ContainerService containerService;
  final ImageService imageService;
  final ImageFootprintService footprintService;
  final KubernetesService? kubernetes;
  final String? appRoot;
  final String project;
  final VoidCallback onBack;

  @override
  State<ProjectDetailView> createState() => _ProjectDetailViewState();
}

class _ProjectDetailViewState extends State<ProjectDetailView> {
  ProjectDetails? _details;
  Object? _error;
  bool _loading = true;
  final Map<String, _ImageFootprintState> _footprints = {};
  final Map<String, int?> _containerDiskBytes = {};
  int _footprintGeneration = 0;
  int _footprintDone = 0;
  int _footprintTotal = 0;

  /// 上次回收报告（dryRun=false 完成后展示）。
  ProjectReclaimReport? _lastReclaim;

  /// 上次回收完成时间（报告卡时间注记）。
  DateTime? _lastReclaimAt;

  /// 构建日志面板。
  BuildLogState _logState = BuildLogState.closed;
  String _logTitle = '';
  final List<String> _logLines = [];
  String? _lastFailureLogPath;
  int _buildSequence = 0;
  bool _followLog = true;
  bool _reclaiming = false;
  final Set<String> _busyContainers = {};
  final Set<String> _busyImages = {};

  /// 日志面板滚动控制器：新行追加时自动跟随到底部。
  final ScrollController _logScrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(covariant ProjectDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.appRoot != widget.appRoot && _details != null) {
      _startFootprintCalculations(_details!);
    }
  }

  @override
  void dispose() {
    _footprintGeneration += 1;
    _logScrollController.dispose();
    super.dispose();
  }

  /// 是否有镜像的展开大小算不出来（显示「重试计算」）。
  bool get _hasFootprintFailures => _footprints.values.any(
    (state) =>
        state.phase == _FootprintPhase.unavailable ||
        (state.phase == _FootprintPhase.ready &&
            state.footprint?.expandedBytes == null),
  );

  /// 日志追加后平滑跟随最新输出（尊重用户手动上滚与减少动态效果）。
  void _scrollLogToBottom() {
    if (!mounted || !_followLog) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_logScrollController.hasClients || !_followLog) return;
      final target = _logScrollController.position.maxScrollExtent;
      if (MediaQuery.disableAnimationsOf(context)) {
        _logScrollController.jumpTo(target);
      } else {
        unawaited(
          _logScrollController.animateTo(
            target,
            duration: GcmMotion.scrollFollowDuration,
            curve: GcmMotion.scrollFollowCurve,
          ),
        );
      }
    });
  }

  Future<void> _refresh() async {
    try {
      final details = await widget.service.getProject(project: widget.project);
      if (!mounted) return;
      setState(() {
        _details = details;
        _loading = false;
        _error = null;
      });
      unawaited(_startFootprintCalculations(details));
    } catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = error;
        });
      }
    }
  }

  /// 计算镜像三口径（下载/展开/实占）与容器实占。
  ///
  /// 展开需要解压层，耗时可观：逐镜像串行算、每算完一个就刷新一行；
  /// 页面销毁或刷新换代时旧计算直接丢弃，不写状态。
  Future<void> _startFootprintCalculations(ProjectDetails details) async {
    final generation = ++_footprintGeneration;
    final root = widget.appRoot ?? ImageFootprintService.defaultAppRoot();
    final containersByImage = <String, List<String>>{};
    for (final container in details.containers) {
      containersByImage
          .putIfAbsent(container.image, () => <String>[])
          .add(container.id);
    }
    setState(() {
      _containerDiskBytes.clear();
      _footprintDone = 0;
      _footprintTotal = details.images
          .where((image) => image.digest != null)
          .length;
      for (final image in details.images) {
        _footprints[image.reference] = image.digest == null
            ? const _ImageFootprintState(_FootprintPhase.unavailable)
            : const _ImageFootprintState(_FootprintPhase.calculating);
      }
    });
    for (final container in details.containers) {
      unawaited(() async {
        int? bytes;
        try {
          bytes = await widget.footprintService.containerDirectoryBytes(
            container.id,
            appRoot: root,
          );
        } catch (_) {
          // A missing daemon value is unavailable, never a fabricated zero.
        }
        if (!mounted || generation != _footprintGeneration) return;
        setState(() => _containerDiskBytes[container.id] = bytes);
      }());
    }
    for (final image in details.images) {
      final digest = image.digest;
      if (digest == null) continue;
      unawaited(() async {
        try {
          final footprint = await widget.footprintService.footprintFor(
            digest: digest,
            containerIds:
                containersByImage[image.reference] ?? const <String>[],
            appRoot: widget.appRoot,
          );
          if (!mounted || generation != _footprintGeneration) return;
          setState(() {
            _footprints[image.reference] = _ImageFootprintState(
              _FootprintPhase.ready,
              footprint,
            );
            _footprintDone += 1;
          });
        } catch (_) {
          if (!mounted || generation != _footprintGeneration) return;
          setState(() {
            _footprints[image.reference] = const _ImageFootprintState(
              _FootprintPhase.unavailable,
            );
            _footprintDone += 1;
          });
        }
      }());
    }
  }

  /// 下一个构建镜像名：自由命名 {prefix}-{自定义名}，UI 默认 go{n} 递增。
  String get _nextBuildName {
    final images = _details?.images ?? const <ProjectImageStatus>[];
    var max = 0;
    final pattern = RegExp(
      '^${RegExp.escape(widget.project)}-go(\\d+):latest\$',
    );
    for (final image in images) {
      final match = pattern.firstMatch(image.reference);
      if (match != null) {
        final n = int.tryParse(match.group(1)!) ?? 0;
        if (n > max) max = n;
      }
    }
    return 'go${max + 1}';
  }

  Future<void> _build() async {
    final name = _nextBuildName;
    final sequence = ++_buildSequence;
    setState(() {
      _followLog = true;
      _logState = BuildLogState.running;
      _logTitle = '构建 ${widget.project}-$name:latest';
      _logLines.clear();
    });
    try {
      final result = await widget.service.buildProject(
        project: widget.project,
        name: name,
        onProgress: (line) {
          if (!mounted || sequence != _buildSequence) return;
          setState(() => _logLines.add(line));
          _scrollLogToBottom();
        },
      );
      if (!mounted || sequence != _buildSequence) return;
      setState(() {
        _logState = result.exitCode == 0
            ? BuildLogState.success
            : BuildLogState.failed;
        if (result.failureLogPath != null) {
          _lastFailureLogPath = result.failureLogPath;
        }
      });
      unawaited(_refresh());
    } catch (error) {
      if (!mounted || sequence != _buildSequence) return;
      setState(() {
        _logState = BuildLogState.failed;
        _logLines.add('$error');
      });
      _scrollLogToBottom();
    }
  }

  /// 推送最新镜像到本地 registry（deleteLocal:false，进度进日志面板）。
  Future<void> _push() async {
    final name = _latestBuiltName;
    final sequence = ++_buildSequence;
    setState(() {
      _followLog = true;
      _logState = BuildLogState.running;
      _logTitle = '推送 ${widget.project}-$name:latest → $localRegistryPrefix';
      _logLines.clear();
    });
    try {
      await widget.service.publishProject(
        project: widget.project,
        name: name,
        onProgress: (line) {
          if (!mounted || sequence != _buildSequence) return;
          setState(() => _logLines.add(line));
          _scrollLogToBottom();
        },
      );
      if (!mounted || sequence != _buildSequence) return;
      setState(() => _logState = BuildLogState.success);
      unawaited(_refresh());
    } catch (error) {
      if (!mounted || sequence != _buildSequence) return;
      setState(() {
        _logState = BuildLogState.failed;
        _logLines.add('$error');
        if (error is GcmException &&
            error.auditStatus == ImageDeletionAuditStatus.failed.name) {
          _logLines.add(_auditWarning);
        }
      });
      _scrollLogToBottom();
    }
  }

  /// 最近构建的镜像名（go{n} 最大值；无则 go1）。
  String get _latestBuiltName {
    final images = _details?.images ?? const <ProjectImageStatus>[];
    var max = 0;
    final pattern = RegExp(
      '^${RegExp.escape(widget.project)}-go(\\d+):latest\$',
    );
    for (final image in images) {
      final match = pattern.firstMatch(image.reference);
      if (match != null) {
        final n = int.tryParse(match.group(1)!) ?? 0;
        if (n > max) max = n;
      }
    }
    return 'go${max == 0 ? 1 : max}';
  }

  Future<void> _showLastFailureLog() async {
    String content;
    final path = _lastFailureLogPath;
    if (path != null) {
      try {
        content = await File(path).readAsString();
      } catch (error) {
        content = '读取失败日志失败：$error';
      }
    } else {
      // 本会话无失败路径时，回退读最新落盘失败日志（跨会话回看）。
      // readLatest 需 imageName，遍历项目镜像取第一个非空结果。
      content = '暂无失败构建日志';
      final images = _details?.images ?? const <ProjectImageStatus>[];
      for (final image in images) {
        try {
          final log = await widget.service.buildLogStore.readLatest(
            project: widget.project,
            imageName: _imageName(image.reference),
          );
          if (log != null) {
            content = log;
            break;
          }
        } catch (_) {
          // 单镜像读取失败继续尝试下一个。
        }
      }
    }
    if (!mounted) return;
    setState(() {
      _followLog = true;
      _logState = BuildLogState.failed;
      _logTitle = '上次失败日志';
      _logLines
        ..clear()
        ..addAll(content.split('\n').where((line) => line.isNotEmpty));
    });
    _scrollLogToBottom();
  }

  Future<void> _reclaim() async {
    if (_reclaiming) return;
    setState(() => _reclaiming = true);
    try {
      // dryRun 预演拿销毁清单。
      ProjectReclaimReport preview;
      try {
        preview = await widget.service.reclaimProject(
          project: widget.project,
          dryRun: true,
        );
      } catch (error) {
        _showError(error);
        return;
      }
      if (!mounted) return;
      final confirmation = await showReclaimDialog(
        context,
        project: widget.project,
        preview: preview,
      );
      if (confirmation == null || !confirmation.confirmed || !mounted) return;
      try {
        final report = await widget.service.reclaimProject(
          project: widget.project,
          force: confirmation.force,
          approvedImages: preview.imageCandidates,
        );
        if (!mounted) return;
        setState(() {
          _lastReclaim = report;
          _lastReclaimAt = DateTime.now();
        });
        if (_auditFailed(report.imageDeletionAudit)) _showError(_auditWarning);
        unawaited(_refresh());
      } catch (error) {
        _showError(error);
      }
    } finally {
      if (mounted) setState(() => _reclaiming = false);
    }
  }

  Future<void> _deleteLocalCopy(ProjectImageStatus image) async {
    if (_busyImages.contains(image.reference)) return;
    final choice = await showDeleteLocalCopyDialog(
      context,
      reference: image.reference,
    );
    if (choice == null || !mounted) return;
    final name = _imageName(image.reference);
    setState(() => _busyImages.add(image.reference));
    try {
      if (choice == DeleteLocalChoice.archiveAndDelete) {
        final result = await widget.service.publishProject(
          project: widget.project,
          name: name,
          deleteLocal: true,
          expectedImageId: image.digest,
        );
        final warnings = <String>[];
        if (result.retainedLocal.isNotEmpty) {
          final retained = result.retainedLocal
              .map((image) => '${image.reference}（${image.reason}）')
              .join('、');
          warnings.add('归档成功，已保留本地镜像：$retained');
        }
        if (_auditFailed(result.imageDeletionAudit)) {
          warnings.add(_auditWarning);
        }
        if (warnings.isNotEmpty) _showError(warnings.join('\n'));
      } else {
        final status = await widget.imageService.delete(
          image.reference,
          expectedImageId: image.digest,
          project: widget.project,
          source: ImageDeletionSource.ui,
        );
        if (status == ImageDeletionAuditStatus.failed) {
          _showError('镜像已删除。$_auditWarning');
        }
      }
      unawaited(_refresh());
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _busyImages.remove(image.reference));
    }
  }

  String _imageName(String reference) {
    final prefix = '${widget.project}-';
    final suffix = ':latest';
    var name = reference;
    if (name.startsWith(prefix)) name = name.substring(prefix.length);
    if (name.endsWith(suffix)) {
      name = name.substring(0, name.length - suffix.length);
    }
    return name;
  }

  static const _auditWarning = '镜像删除审计写入失败。';

  bool _auditFailed(List<Map<String, Object?>> receipts) => receipts.any(
    (receipt) => receipt['status'] == ImageDeletionAuditStatus.failed.name,
  );

  void _showError(Object error) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          error is GcmException
              ? '${error.code.name}: ${error.message}'
                    '${error.hint == null ? '' : '\n${error.hint}'}'
                    '${error.auditStatus == ImageDeletionAuditStatus.failed.name ? '\n$_auditWarning' : ''}'
              : '$error',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildTitleBar(theme),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('项目详情加载失败：$_error'),
                      const SizedBox(height: 12),
                      OutlinedButton(
                        onPressed: _refresh,
                        child: const Text('重试'),
                      ),
                    ],
                  ),
                )
              : _buildBody(theme),
        ),
        if (_logState != BuildLogState.closed) _buildLogPanel(theme),
      ],
    );
  }

  Widget _buildTitleBar(ThemeData theme) {
    final actions = Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        FilledButton.icon(
          key: const Key('build-button'),
          onPressed: _logState == BuildLogState.running ? null : _build,
          icon: const Icon(Icons.build, size: 16),
          label: const Text('构建新版本'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 32),
            padding: const EdgeInsets.symmetric(horizontal: 10),
          ),
        ),
        OutlinedButton.icon(
          key: const Key('push-button'),
          onPressed: _logState == BuildLogState.running ? null : _push,
          icon: const Icon(Icons.cloud_upload_outlined, size: 16),
          label: const Text('推送到本地 registry…'),
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 32),
            padding: const EdgeInsets.symmetric(horizontal: 10),
          ),
        ),
        OutlinedButton.icon(
          key: const Key('reclaim-button'),
          onPressed: _reclaiming ? null : _reclaim,
          icon: const Icon(Icons.delete_sweep, size: 16),
          label: const Text('一键回收…'),
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 32),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            foregroundColor: theme.colorScheme.error,
          ),
        ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 8),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth >= 680) {
            return Row(
              children: [
                TextButton.icon(
                  onPressed: widget.onBack,
                  icon: const Icon(Icons.chevron_left, size: 18),
                  label: const Text('返回'),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    widget.project,
                    style: theme.textTheme.titleLarge,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '$projectLabel=${widget.project}',
                    style: monoTextStyle(context)?.copyWith(
                      color: GcmColors.textSecondary(context),
                      fontSize: 11,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const Spacer(),
                actions,
              ],
            );
          }
          return Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton.icon(
                onPressed: widget.onBack,
                icon: const Icon(Icons.chevron_left, size: 18),
                label: const Text('返回'),
              ),
              Text(
                widget.project,
                style: theme.textTheme.titleLarge,
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                '$projectLabel=${widget.project}',
                style: monoTextStyle(context)?.copyWith(
                  color: GcmColors.textSecondary(context),
                  fontSize: 11,
                ),
                overflow: TextOverflow.ellipsis,
              ),
              actions,
            ],
          );
        },
      ),
    );
  }

  Widget _buildBody(ThemeData theme) {
    final details = _details!;
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
      children: [
        if (details.path case final path?)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton.icon(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => DirectoryCleanupPreviewDialog(
                  service: widget.service,
                  kubernetes: widget.kubernetes,
                  initialDirectory: path,
                  onChanged: () => unawaited(_refresh()),
                ),
              ),
              icon: const Icon(Icons.fact_check_outlined, size: 16),
              label: const Text('目录清理预览…'),
            ),
          ),
        _buildImagesCard(theme, details),
        const SizedBox(height: 16),
        _buildContainersCard(theme, details),
        if (_lastReclaim != null) ...[
          const SizedBox(height: 16),
          _buildReclaimReportCard(theme, _lastReclaim!),
        ],
      ],
    );
  }

  Widget _buildImagesCard(ThemeData theme, ProjectDetails details) {
    final images = details.images.toList()
      ..sort(
        (a, b) => (b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0))
            .compareTo(a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0)),
      );
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('镜像列表', style: theme.textTheme.titleSmall),
                Tooltip(
                  message:
                      '镜像大小和逻辑大小由 Docker 引擎报告；组合大小加上容器可写层。'
                      '共享镜像层可能重复，不代表可独立回收的宿主磁盘字节。',
                  child: Icon(
                    Icons.info_outline,
                    size: 14,
                    color: GcmColors.textSecondary(context),
                  ),
                ),
                if (_footprintTotal > 0 && _footprintDone < _footprintTotal)
                  Text(
                    '计算展开大小 $_footprintDone/$_footprintTotal',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: GcmColors.textSecondary(context),
                    ),
                  ),
                if (_hasFootprintFailures)
                  TextButton(
                    key: const Key('retry-image-footprints'),
                    onPressed: () {
                      final details = _details;
                      if (details != null) {
                        unawaited(_startFootprintCalculations(details));
                      }
                    },
                    child: const Text('重试计算'),
                  ),
                if (_lastFailureLogPath != null || images.isNotEmpty)
                  TextButton(
                    key: const Key('view-failure-log'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      minimumSize: Size.zero,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                    ),
                    onPressed: _showLastFailureLog,
                    child: const Text('查看上次失败日志'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (images.isEmpty)
              Text(
                '该项目暂无镜像',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: GcmColors.textSecondary(context),
                ),
              ),
            for (final image in images)
              _buildImageRow(theme, image, details.containers),
          ],
        ),
      ),
    );
  }

  Widget _buildImageRow(
    ThemeData theme,
    ProjectImageStatus image,
    List<ContainerSnapshotInfo> containers,
  ) {
    final members = containers
        .where((c) => c.image == image.reference)
        .toList(growable: false);
    final running = members
        .where((c) => c.state == ContainerState.running)
        .length;
    final footprint = _footprints[image.reference];
    final expanded = switch (footprint?.phase) {
      _FootprintPhase.calculating => '计算中…',
      _FootprintPhase.ready when footprint?.footprint?.expandedBytes != null =>
        formatBytes(footprint!.footprint!.expandedBytes!),
      _ => '—',
    };
    final actual = footprint?.phase == _FootprintPhase.ready
        ? formatBytes(footprint!.footprint!.actualDiskBytes)
        : '—';
    final statStyle = theme.textTheme.bodySmall?.copyWith(
      color: GcmColors.textSecondary(context),
    );
    return Padding(
      key: Key('project-image-${image.reference}'),
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                flex: 3,
                child: Text(
                  image.reference,
                  style: monoTextStyle(context),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              SizedBox(
                width: 70,
                child: Text(
                  image.inUse ? '使用中' : '未使用',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: image.inUse
                        ? GcmColors.stateColorOf(context, 'running')
                        : GcmColors.textSecondary(context),
                  ),
                ),
              ),
              SizedBox(
                width: 90,
                child: Text(
                  image.pushedToRegistry ? '已推送 registry' : '仅本地',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: image.pushedToRegistry
                        ? theme.colorScheme.primary
                        : GcmColors.textSecondary(context),
                  ),
                ),
              ),
              // 删除本地副本限定「未使用且已推送」（可从 registry 恢复，避免丢失）。
              if (!image.inUse && image.pushedToRegistry)
                TextButton(
                  key: Key('delete-local-${image.reference}'),
                  onPressed: _busyImages.contains(image.reference)
                      ? null
                      : () => _deleteLocalCopy(image),
                  child: const Text('删除本地副本…'),
                ),
            ],
          ),
          const SizedBox(height: 2),
          Wrap(
            spacing: 12,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('容器', style: statStyle),
              Text('运行 $running / 共 ${members.length}', style: statStyle),
              Text(
                '下载 ${image.sizeBytes == null ? '—' : formatBytes(image.sizeBytes!)}',
                style: statStyle,
              ),
              Text('展开 $expanded', style: statStyle),
              Text('实占 $actual', style: statStyle),
              SizedBox(
                width: 110,
                child: Text(
                  image.createdAt == null
                      ? '—'
                      : formatDateTime(image.createdAt!),
                  style: statStyle,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildContainersCard(ThemeData theme, ProjectDetails details) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text('成员容器', style: theme.textTheme.titleSmall),
                const SizedBox(width: 6),
                Tooltip(
                  message: 'Docker 引擎报告的容器可写层大小；不包含镜像共享层、卷或绑定挂载数据。',
                  child: Icon(
                    Icons.info_outline,
                    size: 14,
                    color: GcmColors.textSecondary(context),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (details.containers.isEmpty)
              Text(
                '该项目暂无成员容器',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: GcmColors.textSecondary(context),
                ),
              )
            else ...[
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  children: [
                    const SizedBox(width: 22),
                    Expanded(
                      flex: 3,
                      child: Text('容器', style: theme.textTheme.labelSmall),
                    ),
                    Expanded(
                      flex: 3,
                      child: Text('镜像', style: theme.textTheme.labelSmall),
                    ),
                    Expanded(
                      flex: 2,
                      child: Text('端口', style: theme.textTheme.labelSmall),
                    ),
                    SizedBox(
                      width: 80,
                      child: Text('创建', style: theme.textTheme.labelSmall),
                    ),
                    SizedBox(
                      width: 80,
                      child: Text('实占', style: theme.textTheme.labelSmall),
                    ),
                    const SizedBox(width: 150),
                  ],
                ),
              ),
              for (final container in details.containers)
                _buildContainerRow(theme, container),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildContainerRow(ThemeData theme, ContainerSnapshotInfo container) {
    final ports = container.publishedPorts.isEmpty
        ? '—'
        : container.publishedPorts
              .map((p) => '${p.hostPort}→${p.containerPort}')
              .join(', ');
    final running = container.state == ContainerState.running;
    final busy = _busyContainers.contains(container.id);
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: Row(
        children: [
          SizedBox(width: 22, child: ContainerStateDot(state: container.state)),
          Expanded(
            flex: 3,
            child: Text(
              container.id,
              style: theme.textTheme.bodyMedium,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Expanded(
            flex: 3,
            child: Text(
              container.image,
              style: monoTextStyle(context),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Expanded(flex: 2, child: Text(ports, style: monoTextStyle(context))),
          SizedBox(
            width: 80,
            child: Text(
              container.createdAt == null
                  ? '—'
                  : formatRelative(container.createdAt!),
              style: theme.textTheme.bodySmall,
            ),
          ),
          SizedBox(
            width: 80,
            child: Tooltip(
              message: 'Docker 容器可写层大小，不包含卷和绑定挂载。',
              child: Text(switch (_containerDiskBytes[container.id]) {
                final int bytes => formatBytes(bytes),
                null =>
                  _containerDiskBytes.containsKey(container.id) ? '—' : '…',
              }, style: theme.textTheme.bodySmall),
            ),
          ),
          // 行内操作：启动/停止 + 日志 + 删除（复用 ContainerService）。
          SizedBox(
            width: 150,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                IconButton(
                  key: Key('container-toggle-${container.id}'),
                  icon: Icon(running ? Icons.stop : Icons.play_arrow, size: 16),
                  tooltip: running ? '停止' : '启动',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(
                    width: 36,
                    height: 36,
                  ),
                  onPressed: busy ? null : () => _toggleContainer(container),
                ),
                IconButton(
                  key: Key('container-logs-${container.id}'),
                  icon: const Icon(Icons.article_outlined, size: 16),
                  tooltip: '日志',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(
                    width: 36,
                    height: 36,
                  ),
                  onPressed: () => _showContainerLogs(container),
                ),
                IconButton(
                  key: Key('container-delete-${container.id}'),
                  icon: const Icon(Icons.delete_outline, size: 16),
                  tooltip: '删除',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(
                    width: 36,
                    height: 36,
                  ),
                  color: theme.colorScheme.error,
                  onPressed: busy ? null : () => _deleteContainer(container),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 启动/停止成员容器。
  Future<void> _toggleContainer(ContainerSnapshotInfo container) async {
    if (_busyContainers.contains(container.id)) return;
    setState(() => _busyContainers.add(container.id));
    try {
      if (container.state == ContainerState.running) {
        await widget.containerService.stop(container.id);
      } else {
        await widget.containerService.start(container.id);
      }
      unawaited(_refresh());
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _busyContainers.remove(container.id));
    }
  }

  /// 删除成员容器（确认弹窗；运行中提示强制）。
  Future<void> _deleteContainer(ContainerSnapshotInfo container) async {
    if (_busyContainers.contains(container.id)) return;
    final running = container.state == ContainerState.running;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除容器'),
        content: Text(
          running
              ? '容器 ${container.id} 正在运行，删除将强制停止。确认删除？'
              : '确认删除容器 ${container.id}？',
        ),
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
    if (confirmed != true || !mounted) return;
    setState(() => _busyContainers.add(container.id));
    try {
      await widget.containerService.delete(container.id, force: running);
      unawaited(_refresh());
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _busyContainers.remove(container.id));
    }
  }

  /// 查看成员容器日志（弹窗复用 ContainerLogTab）。
  void _showContainerLogs(ContainerSnapshotInfo container) {
    showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        child: SizedBox(
          width: 640,
          height: 480,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '容器日志 ${container.id}',
                        style: Theme.of(context).textTheme.titleSmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ContainerLogTab(
                  service: widget.containerService,
                  containerId: container.id,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildReclaimReportCard(ThemeData theme, ProjectReclaimReport report) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text('回收报告', style: theme.textTheme.titleSmall),
                const Spacer(),
                if (_lastReclaimAt != null)
                  Text(
                    formatDateTime(_lastReclaimAt!),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: GcmColors.textSecondary(context),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '已释放 ${formatBytes(report.disk.reclaimedBytes)}',
              style: theme.textTheme.headlineSmall,
            ),
            const SizedBox(height: 4),
            Text(
              '执行链路：container prune → image delete → image prune',
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
            const SizedBox(height: 8),
            if (report.deletedContainers.isNotEmpty)
              Text(
                '删除容器：${report.deletedContainers.join('、')}',
                style: theme.textTheme.bodySmall,
              ),
            if (report.deletedImages.isNotEmpty)
              Text(
                '删除镜像：${report.deletedImages.join('、')}',
                style: theme.textTheme.bodySmall,
              ),
            for (final retained in report.retainedImages)
              Text(
                '保留 ${retained.reference}（${retained.reason}）',
                style: theme.textTheme.bodySmall,
              ),
            for (final skipped in report.skippedExternalImages)
              Text(
                '跳过 ${skipped.reference}（外部容器引用：${skipped.usedBy.join('、')}）',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: GcmColors.textSecondary(context),
                ),
              ),
            const SizedBox(height: 8),
            Text(
              '删 tag 只释放独占层；最后一个引用删除 + GC 后才真正回收磁盘。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLogPanel(ThemeData theme) {
    final statusText = switch (_logState) {
      BuildLogState.running => '进行中',
      BuildLogState.success => '成功',
      BuildLogState.failed => '失败',
      BuildLogState.cancelled => '已取消',
      BuildLogState.closed => '',
    };
    return Container(
      height: 220,
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: theme.dividerColor)),
        color: theme.colorScheme.surfaceContainerLowest,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 4),
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    _logTitle,
                    style: theme.textTheme.titleSmall,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  statusText,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: switch (_logState) {
                      BuildLogState.running => theme.colorScheme.primary,
                      BuildLogState.success => GcmColors.stateColorOf(
                        context,
                        'ready',
                      ),
                      BuildLogState.failed => theme.colorScheme.error,
                      BuildLogState.cancelled => GcmColors.textSecondary(
                        context,
                      ),
                      BuildLogState.closed => null,
                    },
                  ),
                ),
                const Spacer(),
                if (_logLines.isNotEmpty)
                  IconButton(
                    icon: const Icon(Icons.copy, size: 16),
                    tooltip: '复制日志',
                    onPressed: () {
                      unawaited(
                        Clipboard.setData(
                          ClipboardData(text: _logLines.join('\n')),
                        ),
                      );
                    },
                  ),
                IconButton(
                  key: const Key('build-log-close'),
                  icon: const Icon(Icons.close, size: 18),
                  tooltip: '关闭',
                  onPressed: () =>
                      setState(() => _logState = BuildLogState.closed),
                ),
              ],
            ),
          ),
          Expanded(
            child: _logLines.isEmpty
                ? Center(
                    child: Text('等待构建输出…', style: theme.textTheme.bodySmall),
                  )
                : NotificationListener<ScrollNotification>(
                    onNotification: (notification) {
                      if (notification is ScrollUpdateNotification &&
                          notification.dragDetails != null) {
                        final metrics = notification.metrics;
                        _followLog =
                            metrics.pixels >= metrics.maxScrollExtent - 24;
                      }
                      return false;
                    },
                    child: SelectionArea(
                      child: ListView(
                        controller: _logScrollController,
                        padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
                        children: [
                          for (final line in _logLines)
                            Text(line, style: monoTextStyle(context)),
                        ],
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

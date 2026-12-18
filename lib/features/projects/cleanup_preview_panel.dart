/// 可复用的目录清理预览与执行面板（供响应式弹窗与「管理目录 → 回收」标签页共用）。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../../services/directory_registry.dart';
import '../../services/errors.dart';
import '../../services/kubernetes_service.dart';
import '../../services/project_cleanup.dart';
import '../../services/project_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/text.dart';
import 'cleanup_approval_bar.dart';
import 'cleanup_candidate_list.dart';
import 'cleanup_labels.dart';
import 'cleanup_result_view.dart';
import 'directory_cleanup_policy_dialog.dart';

class _PendingApproval {
  const _PendingApproval({
    required this.planId,
    required this.path,
    required this.candidates,
    required this.workspace,
    this.power,
  });

  final String planId;
  final String path;
  final List<Map<String, Object?>> candidates;
  final bool workspace;
  final WorkspacePowerAction? power;
}

/// 目录清理主工作区：支持历史/工作区/深度模式、自动预览、宽屏并排详情、
/// 内联审批与跨目录 A 级批量（无三层嵌套弹窗）、以及 C 级逐卷二次确认。
class CleanupPreviewPanel extends StatefulWidget {
  const CleanupPreviewPanel({
    super.key,
    required this.service,
    this.kubernetes,
    this.selectDirectory,
    this.initialDirectory,
    this.initialMode = CleanupPreviewMode.history,
    this.initialReport,
    this.initialPowerAction,
    this.autoLoad = false,
    this.lockDirectory = false,
    this.showCrossDirectoryBatch = true,
    this.showPolicyButton = true,
    this.showRecordsButton = true,
    this.onChanged,
    this.onBusyChanged,
  });

  final ProjectService service;
  final KubernetesService? kubernetes;
  final Future<String?> Function()? selectDirectory;
  final String? initialDirectory;
  final CleanupPreviewMode initialMode;
  final Map<String, Object?>? initialReport;
  final WorkspacePowerAction? initialPowerAction;
  final bool autoLoad;
  final bool lockDirectory;
  final bool showCrossDirectoryBatch;
  final bool showPolicyButton;
  final bool showRecordsButton;
  final VoidCallback? onChanged;
  final ValueChanged<bool>? onBusyChanged;

  @override
  State<CleanupPreviewPanel> createState() => _CleanupPreviewPanelState();
}

class _CleanupPreviewPanelState extends State<CleanupPreviewPanel> {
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
  SelectedCleanupItem? _selectedItem;
  _PendingApproval? _pendingApproval;
  bool _batchMode = false;
  bool _batchBusy = false;
  String? _error;
  bool _selecting = false;
  bool _loading = false;
  bool _showingVolumeDialog = false;
  int _requestId = 0;

  bool get _busy => _selecting || _loading || _batchBusy;

  @override
  void initState() {
    super.initState();
    _path = widget.initialDirectory;
    _mode = widget.initialMode;
    _report = widget.initialReport;
    if (!widget.lockDirectory) {
      unawaited(_loadRegisteredDirectories());
    }
    if (widget.initialPowerAction != null && _path != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_startApproval(power: widget.initialPowerAction));
        }
      });
    } else if (widget.autoLoad && _path != null && _report == null) {
      _loading = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onBusyChanged?.call(_busy);
      });
      unawaited(_runPreview(_path!, _mode, ++_requestId));
    }
  }

  void _setBusy({
    bool? selecting,
    bool? loading,
    bool? batchBusy,
    bool? showingVolumeDialog,
  }) {
    final wasBusy = _busy;
    if (selecting != null) _selecting = selecting;
    if (loading != null) _loading = loading;
    if (batchBusy != null) _batchBusy = batchBusy;
    if (showingVolumeDialog != null) _showingVolumeDialog = showingVolumeDialog;
    final nowBusy = _busy;
    if (wasBusy != nowBusy) {
      widget.onBusyChanged?.call(nowBusy);
    }
  }

  Future<void> _loadRegisteredDirectories() async {
    try {
      final paths = await widget.service.registeredCleanupDirectories();
      if (mounted) setState(() => _registeredPaths = paths);
    } on Object catch (error) {
      if (mounted) setState(() => _registeredPathsError = '读取已登记目录失败：$error');
    }
  }

  void _setPath(String path) {
    _requestId++;
    setState(() {
      _path = path;
      _report = null;
      _powerReport = null;
      _volumePlan = null;
      _execution = null;
      _recheckReport = null;
      _records = null;
      _imageRecords = null;
      _selectedItem = null;
      _pendingApproval = null;
      _batchMode = false;
      _setBusy(batchBusy: false);
      _error = null;
    });
  }

  Future<void> _selectDirectory() async {
    if (_busy) return;
    setState(() => _setBusy(selecting: true));
    try {
      final path =
          await (widget.selectDirectory?.call() ??
              getDirectoryPath(confirmButtonText: '选择管理目录'));
      if (!mounted || path == null) return;
      _setPath(path);
    } on Object catch (error) {
      if (mounted) setState(() => _error = '选择目录失败：$error');
    } finally {
      if (mounted) setState(() => _setBusy(selecting: false));
    }
  }

  Future<void> _preview() async {
    final path = _path;
    if (_busy || path == null) return;
    final id = ++_requestId;
    setState(() {
      _setBusy(loading: true);
      _report = null;
      _selectedItem = null;
      _pendingApproval = null;
      _error = null;
    });
    await _runPreview(path, _mode, id);
  }

  Future<void> _runPreview(String path, CleanupPreviewMode mode, int id) async {
    try {
      final report = await widget.service.previewDirectoryCleanup(
        path: path,
        mode: mode,
        kubernetes: widget.kubernetes,
      );
      if (mounted && id == _requestId) {
        setState(() {
          _report = report;
          _selectedItem = null;
        });
      }
    } on Object catch (error) {
      if (mounted && id == _requestId) {
        setState(() => _error = '预览失败：${_formatError(error)}');
      }
    } finally {
      if (mounted && id == _requestId) {
        setState(() => _setBusy(loading: false));
      }
    }
  }

  Future<void> _prepareVolumePlan() async {
    final path = _path;
    if (_busy || path == null) return;
    setState(() {
      _setBusy(loading: true);
      _volumePlan = null;
      _pendingApproval = null;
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
    } on Object catch (error) {
      if (mounted) setState(() => _error = '无法准备卷清理计划，请重新检查：$error');
    } finally {
      if (mounted) setState(() => _setBusy(loading: false));
    }
  }

  Future<void> _confirmVolume(Map<String, Object?> volume) async {
    final path = _path;
    final planId = _volumePlan?['planId'];
    final id = volume['id'];
    if (_busy || path == null || planId is! String || id is! String) return;
    setState(() {
      _setBusy(loading: true, showingVolumeDialog: true);
      _error = null;
    });
    try {
      final approved = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => VolumeConfirmationDialog(volume: volume),
      );
      if (!mounted || approved != true) return;
      setState(() {
        _setBusy(showingVolumeDialog: false);
        _volumePlan = null;
        _report = null;
        _selectedItem = null;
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
      if (mounted) {
        setState(() => _execution = result);
        widget.onChanged?.call();
      }
    } on GcmException catch (error) {
      if (mounted) setState(() => _error = '卷清理未完成：${error.message}');
    } on Object catch (error) {
      if (mounted) {
        setState(() => _error = '无法核实卷清理结果，请读取回收记录并重新准备计划：$error');
      }
    } finally {
      if (mounted) {
        setState(() => _setBusy(loading: false, showingVolumeDialog: false));
      }
    }
  }

  List<Map<String, Object?>> get _retainedCandidates => cleanupReportRows(
    _report,
    'confirmationRequired',
  ).where(isALevelRetainedCandidate).toList();

  List<Map<String, Object?>> get _workspaceCandidates => cleanupReportRows(
    _report,
    'confirmationRequired',
  ).where(isBLevelWorkspaceCandidate).toList();

  Future<void> _startApproval({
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
      _setBusy(loading: true);
      _pendingApproval = null;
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
        _powerReport = {
          'retained': plan['retained'],
          'unavailable': plan['unavailable'],
        };
      }
      final candidates = (plan['candidates'] as List? ?? const [])
          .whereType<Map<String, Object?>>()
          .where(
            (item) =>
                power != null || recheck != null || shown.contains(item['id']),
          )
          .toList();
      final planId = plan['planId'];
      if (candidates.isEmpty || planId is! String) {
        setState(() {
          _error = switch (power) {
            WorkspacePowerAction.pause => '没有可以安全暂停的工作负载。',
            WorkspacePowerAction.resume => '本次运行没有可恢复的工作负载。可按当前配置启动所需服务。',
            null => '可批准的资源已变化，请重新预览。',
          };
        });
        return;
      }
      setState(() {
        _pendingApproval = _PendingApproval(
          planId: planId,
          path: path,
          candidates: candidates,
          workspace: workspace,
          power: power,
        );
      });
    } on Object catch (error) {
      if (mounted) {
        setState(
          () => _error = power == null
              ? '无法准备审批计划，请重新预览：${_formatError(error)}'
              : '无法准备工作区${workspacePowerLabel(power)}：${_formatError(error)}',
        );
      }
    } finally {
      if (mounted) setState(() => _setBusy(loading: false));
    }
  }

  Future<void> _executeApproval(Map<int, Set<String>> selectedByGroup) async {
    final pending = _pendingApproval;
    if (_busy || pending == null) return;
    final approved = selectedByGroup[0]?.toList() ?? const <String>[];
    if (approved.isEmpty) return;
    setState(() {
      _setBusy(loading: true);
      _error = null;
    });
    try {
      final execution = await widget.service.executeProjectCleanup(
        path: pending.path,
        planId: pending.planId,
        approved: approved,
        source: RetainedCleanupSource.desktop,
      );
      if (mounted) {
        setState(() {
          _pendingApproval = null;
          _report = null;
          _selectedItem = null;
          _execution = execution;
          _recheckReport = null;
          _records = null;
          _imageRecords = null;
        });
        widget.onChanged?.call();
      }
    } on Object catch (error) {
      if (mounted) {
        setState(
          () => _error = pending.power == null
              ? '无法执行清理。请核对回收记录并重新预览：${_formatError(error)}'
              : '无法核实工作区${workspacePowerLabel(pending.power!)}。'
                    '请刷新并检查当前状态：${_formatError(error)}',
        );
      }
    } finally {
      if (mounted) setState(() => _setBusy(loading: false));
    }
  }

  Future<void> _readRecords() async {
    final path = _path;
    if (_busy || path == null) return;
    setState(() {
      _setBusy(loading: true);
      _error = null;
    });
    try {
      final records = (await widget.service.retainedCleanupRecords(path))
          .take(50)
          .toList();
      final observed = List<Map<String, Object?>>.generate(
        records.length,
        (index) => records[index].toJson(),
      );
      final toObserve = <int>[
        for (var i = 0; i < records.length; i++)
          if (records[i].outcome.status.needsReadback ||
              records[i].workspaceKind == 'volume')
            i,
      ];
      if (toObserve.isNotEmpty) {
        var cursor = 0;
        final workers = math.min(3, toObserve.length);
        await Future.wait([
          for (var w = 0; w < workers; w++)
            () async {
              while (cursor < toObserve.length && mounted) {
                final index = toObserve[cursor++];
                observed[index] = await widget.service
                    .observeRetainedCleanupRecord(
                      records[index],
                      kubernetes: widget.kubernetes,
                    );
              }
            }(),
        ]);
      }
      final imageRecords = await widget.service.imageHistoryRecords(path);
      if (mounted) {
        setState(() {
          _records = observed;
          _imageRecords = imageRecords;
        });
      }
    } on Object catch (error) {
      if (mounted) setState(() => _error = '无法读取回收记录：${_formatError(error)}');
    } finally {
      if (mounted) setState(() => _setBusy(loading: false));
    }
  }

  Future<void> _recheck(String planId) async {
    final path = _path;
    if (_busy || path == null) return;
    setState(() {
      _setBusy(loading: true);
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
    } on Object catch (error) {
      if (mounted) {
        setState(() => _error = '无法重查此计划的回收结果：${_formatError(error)}');
      }
    } finally {
      if (mounted) setState(() => _setBusy(loading: false));
    }
  }

  Set<String> _executionRecheckPlans() => <String>{
    if (_execution case {'planId': final String id}
        when _execution?['workspaceAction'] == null &&
            _execution?['volumes'] == null)
      if ([
        'pending',
        'failed',
      ].any((key) => (_execution?[key] as List?)?.isNotEmpty ?? false))
        id,
  };

  Widget _buildHeader(BuildContext context, String? path, {bool wide = false}) {
    final theme = Theme.of(context);
    final secondary = GcmColors.textSecondary(context);
    final registeredPaths = _registeredPaths;
    final registeredPathsError = _registeredPathsError;
    final directoryStatus = directoryStatusBanner(_report?['directoryStatus']);
    final showStandalonePath =
        !widget.lockDirectory &&
        path != null &&
        (registeredPaths == null || !registeredPaths.contains(path));

    Widget? dropdown() {
      if (registeredPaths == null || registeredPaths.isEmpty) return null;
      final uniquePaths = registeredPaths.toSet().toList(growable: false);
      return DropdownButton<String>(
        value: uniquePaths.contains(_path) ? _path : null,
        hint: const Text('选择已登记目录'),
        isExpanded: true,
        isDense: true,
        items: [
          for (final directory in uniquePaths)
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
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!widget.lockDirectory) ...[
          if (wide) ...[
            Row(
              children: [
                Text('管理目录', style: theme.textTheme.titleSmall),
                const SizedBox(width: 10),
                Expanded(
                  child: registeredPathsError != null
                      ? SelectableText(
                          registeredPathsError,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.error,
                          ),
                        )
                      : registeredPaths == null
                      ? Text(
                          '正在读取已登记目录…',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: secondary,
                          ),
                        )
                      : dropdown() ??
                            Text(
                              '暂无已登记目录',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: secondary,
                              ),
                            ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: _busy ? null : _selectDirectory,
                  icon: const Icon(Icons.folder_open, size: 16),
                  label: const Text('选择目录…'),
                ),
                if (path != null && widget.showPolicyButton) ...[
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: _busy
                        ? null
                        : () => showDialog<void>(
                            context: context,
                            barrierDismissible: false,
                            builder: (context) => DirectoryCleanupPolicyDialog(
                              path: path,
                              service: widget.service,
                              onChanged: widget.onChanged,
                            ),
                          ),
                    child: const Text('目录策略…'),
                  ),
                ],
              ],
            ),
          ] else ...[
            Text('管理目录', style: theme.textTheme.titleSmall),
            const SizedBox(height: 6),
            if (registeredPathsError != null)
              SelectableText(
                registeredPathsError,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              )
            else if (registeredPaths == null)
              Text(
                '正在读取已登记目录…',
                style: theme.textTheme.bodySmall?.copyWith(color: secondary),
              )
            else if (dropdown() case final menu?) ...[
              menu,
              const SizedBox(height: 6),
            ],
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                OutlinedButton.icon(
                  onPressed: _busy ? null : _selectDirectory,
                  icon: const Icon(Icons.folder_open, size: 16),
                  label: const Text('选择目录…'),
                ),
                if (path != null && widget.showPolicyButton)
                  OutlinedButton(
                    onPressed: _busy
                        ? null
                        : () => showDialog<void>(
                            context: context,
                            barrierDismissible: false,
                            builder: (context) => DirectoryCleanupPolicyDialog(
                              path: path,
                              service: widget.service,
                              onChanged: widget.onChanged,
                            ),
                          ),
                    child: const Text('目录策略…'),
                  ),
              ],
            ),
          ],
          if (showStandalonePath) ...[
            const SizedBox(height: 4),
            SelectableText(path, style: monoTextStyle(context)),
          ],
          const SizedBox(height: 8),
        ] else if (path != null && widget.showPolicyButton) ...[
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: OutlinedButton(
              onPressed: _busy
                  ? null
                  : () => showDialog<void>(
                      context: context,
                      barrierDismissible: false,
                      builder: (context) => DirectoryCleanupPolicyDialog(
                        path: path,
                        service: widget.service,
                        onChanged: widget.onChanged,
                      ),
                    ),
              child: const Text('目录策略…'),
            ),
          ),
        ],
        if (directoryStatus != null) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainer,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: GcmColors.stateColorOf(
                  context,
                  directoryStatusSeverity(_report?['directoryStatus']),
                ),
              ),
            ),
            child: Row(
              children: [
                StateDot(
                  state: directoryStatusSeverity(_report?['directoryStatus']),
                  size: 8,
                  label: directoryStatusLabel(_report?['directoryStatus']),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    directoryStatus,
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('清理模式', style: theme.textTheme.titleSmall),
            for (final mode in CleanupPreviewMode.values)
              ChoiceChip(
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                label: Text(cleanupModeLabel(mode)),
                selected: _mode == mode,
                onSelected: _busy
                    ? null
                    : (selected) {
                        if (!selected || _mode == mode) return;
                        _requestId++;
                        setState(() {
                          _mode = mode;
                          _report = null;
                          _powerReport = null;
                          _volumePlan = null;
                          _selectedItem = null;
                          _pendingApproval = null;
                          _error = null;
                        });
                      },
              ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          cleanupModeDescription(_mode),
          style: theme.textTheme.bodySmall?.copyWith(color: secondary),
        ),
        const SizedBox(height: 10),
        CleanupApprovalBar(
          mode: _mode,
          hasPath: path != null,
          busy: _busy,
          retainedCount: _retainedCandidates.length,
          workspaceCount: _workspaceCandidates.length,
          showCrossDirectoryBatch:
              widget.showCrossDirectoryBatch &&
              !widget.lockDirectory &&
              registeredPaths != null &&
              registeredPaths.isNotEmpty,
          showRecordsButton: widget.showRecordsButton,
          onPreview: _preview,
          onPrepareVolumePlan: _prepareVolumePlan,
          onApproveRetained: _startApproval,
          onApproveWorkspace: _startApproval,
          onWorkspacePower: (action) => _startApproval(power: action),
          onOpenHistoryBatch: () => setState(() {
            _batchMode = true;
            _pendingApproval = null;
            _error = null;
          }),
          onReadRecords: _readRecords,
        ),
        if (_loading && !_showingVolumeDialog) ...[
          const SizedBox(height: 8),
          const LinearProgressIndicator(),
        ],
        if (_error case final error?) ...[
          const SizedBox(height: 8),
          SelectableText(
            error,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildResultsColumn(BuildContext context, {required bool wide}) {
    final theme = Theme.of(context);
    final volumePlan = _volumePlan;
    final report = _report;
    final recheck = _recheckReport;
    final execution = _execution;
    final recheckPlans = _executionRecheckPlans();

    void selectItem(SelectedCleanupItem selected) {
      setState(() => _selectedItem = selected);
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_mode == CleanupPreviewMode.deep && volumePlan != null) ...[
          Text('卷清理计划', style: theme.textTheme.titleSmall),
          const SizedBox(height: 6),
          if (volumePlan['error'] case final String error)
            Text(
              batchErrorLabel(error),
              style: TextStyle(color: theme.colorScheme.error),
            ),
          if (volumePlan['candidates'] case final List<Object?> candidates)
            if (candidates.isEmpty)
              const Text('没有可批准的数据卷。')
            else
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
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
                ],
              ),
          const SizedBox(height: 8),
          CleanupPreviewResults(
            report: {...volumePlan}..remove('candidates'),
            selectedKey: wide ? _selectedItem?.key : null,
            onSelectItem: wide ? selectItem : null,
          ),
          const SizedBox(height: 16),
        ],
        if (report != null) ...[
          CleanupPreviewResults(
            report: report,
            selectedKey: wide ? _selectedItem?.key : null,
            onSelectItem: wide ? selectItem : null,
          ),
          const SizedBox(height: 16),
        ],
        if (execution != null) ...[
          Text(switch (execution['workspaceAction']) {
            'pause' => '暂停结果',
            'resume' => '恢复结果',
            _ when execution['volumes'] is List => '卷清理结果',
            _ => '回收结果',
          }, style: theme.textTheme.titleSmall),
          const SizedBox(height: 6),
          if (execution['volumes'] case final List<Object?> volumes
              when volumes.isNotEmpty)
            for (final volume in volumes.whereType<Map<String, Object?>>())
              VolumeOutcomeView(volume: volume)
          else
            CleanupOutcomeView(execution: execution),
          for (final plan in recheckPlans)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: OutlinedButton(
                  onPressed: _busy ? null : () => _recheck(plan),
                  child: const Text('重查此计划'),
                ),
              ),
            ),
          const SizedBox(height: 16),
        ],
        if (_powerReport case final powerReport?) ...[
          CleanupPreviewResults(
            report: powerReport,
            selectedKey: wide ? _selectedItem?.key : null,
            onSelectItem: wide ? selectItem : null,
          ),
          const SizedBox(height: 16),
        ],
        if (recheck != null) ...[
          CleanupRecheckView(
            recheck: recheck,
            busy: _busy,
            onReapprove: () => _startApproval(recheck: recheck),
          ),
          const SizedBox(height: 16),
        ],
        if (_records case final records?)
          CleanupRecordsSection(
            records: records,
            imageRecords: _imageRecords ?? const [],
            existingRecheckPlans: recheckPlans,
            busy: _busy,
            onRecheck: _recheck,
          ),
      ],
    );
  }

  bool _isSelectedVolumeCandidate() {
    final plan = _volumePlan;
    final selected = _selectedItem;
    if (plan == null || plan['planId'] is! String || selected == null) {
      return false;
    }
    if (selected.group == 'retained' || selected.group == 'unavailable') {
      return false;
    }
    final selectedId = selected.item['id'];
    if (selectedId is! String) return false;
    final candidates = plan['candidates'];
    if (candidates is! List<Object?>) return false;
    return candidates.any(
      (candidate) =>
          candidate is Map<Object?, Object?> && candidate['id'] == selectedId,
    );
  }

  @override
  Widget build(BuildContext context) {
    final path = _report?['path'] as String? ?? _path;

    if (_batchMode) {
      final uniquePaths = (_registeredPaths ?? const <String>[]).toSet().toList(
        growable: false,
      );
      return SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: InlineHistoryBatchSection(
          service: widget.service,
          paths: uniquePaths,
          onClose: () => setState(() {
            _batchMode = false;
            _setBusy(batchBusy: false);
          }),
          onChanged: widget.onChanged,
          onBusyChanged: (busy) {
            if (mounted) setState(() => _setBusy(batchBusy: busy));
          },
        ),
      );
    }

    if (_pendingApproval case final pending?) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_loading) ...[
              const LinearProgressIndicator(),
              const SizedBox(height: 8),
            ],
            if (_error case final error?) ...[
              SelectableText(
                error,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: Theme.of(context).colorScheme.error),
              ),
              const SizedBox(height: 8),
            ],
            InlineRetainedApprovalSection(
              candidates: pending.candidates,
              workspace: pending.workspace,
              power: pending.power,
              powerReport: pending.power == null ? null : _powerReport,
              busy: _busy,
              onCancel: () => setState(() => _pendingApproval = null),
              onConfirm: _executeApproval,
            ),
          ],
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide =
            constraints.maxWidth >= 700 &&
            constraints.hasBoundedHeight &&
            constraints.maxHeight >= 400;
        if (!wide) {
          return SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeader(context, path),
                const SizedBox(height: 16),
                _buildResultsColumn(context, wide: false),
              ],
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: constraints.maxHeight * 0.65,
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: _buildHeader(context, path, wide: true),
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    flex: 5,
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(16),
                      child: _buildResultsColumn(context, wide: true),
                    ),
                  ),
                  const VerticalDivider(width: 1),
                  Expanded(
                    flex: 4,
                    child: CleanupCandidateDetailPane(
                      report: _report ?? _powerReport,
                      selected: _selectedItem,
                      onConfirmVolume: _isSelectedVolumeCandidate()
                          ? _confirmVolume
                          : null,
                      volumeBusy: _busy,
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

String _formatError(Object error) =>
    error is GcmException ? error.message : '$error';

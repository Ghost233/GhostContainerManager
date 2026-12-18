/// 独立资源回收页：全局 A 级自动回收开关、受控并发（并发 3）渐进式目录盘点、
/// 直接跨目录 A 级批量勾选与批准、单目录快捷跳转与统一回收记录。
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/refresh_scope.dart';
import '../../services/directory_registry.dart';
import '../../services/errors.dart';
import '../../services/kubernetes_service.dart';
import '../../services/project_cleanup.dart';
import '../../services/project_service.dart';
import '../../services/resource_events.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/text.dart';
import '../keyboard_shortcuts.dart';
import 'cleanup_approval_bar.dart';
import 'cleanup_labels.dart';
import 'cleanup_result_view.dart';
import 'directory_cleanup_preview_dialog.dart';

enum _DirectoryQuickAction { history, workspace, pause, deep }

class ReclamationPage extends StatefulWidget {
  const ReclamationPage({super.key, required this.service, this.kubernetes});

  final ProjectService service;
  final KubernetesService? kubernetes;

  @override
  State<ReclamationPage> createState() => _ReclamationPageState();
}

class _ReclamationPageState extends State<ReclamationPage>
    with AppRefreshSubscriber<ReclamationPage> {
  static const int _previewConcurrency = 3;

  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _storage = PageStorageBucket();

  Future<({int? images, int? volumes})>? _usage;
  Future<({List<Map<String, Object?>> records, bool incomplete})>? _audit;

  final Map<String, Map<String, Object?>?> _directories = {};
  final Set<String> _loadingDirectories = {};
  final Map<String, String> _directoryErrors = {};
  final Map<String, Set<String>> _selectedALevel = {};

  bool _listingDirectories = true;
  bool _inventoryError = false;
  String? _inventoryErrorDetail;
  bool _showInventoryErrorDetail = false;
  bool _showRecords = false;
  String? _sourceFilter;

  bool? _globalAutoReclaim;
  bool _globalPolicyBusy = false;
  bool _batchBusy = false;
  bool _showingBatchDialog = false;
  List<Map<String, Object?>>? _lastBatchResults;

  int _loadGeneration = 0;

  bool get _anyLoading => _listingDirectories || _loadingDirectories.isNotEmpty;

  @override
  Set<ResourceDomain> get refreshDomains => const {
    ResourceDomain.projects,
    ResourceDomain.directories,
    ResourceDomain.containers,
    ResourceDomain.images,
    ResourceDomain.system,
  };

  @override
  void onAppRefresh(Set<ResourceDomain> domains) {
    if (_anyLoading || _batchBusy || _globalPolicyBusy) return;
    _refresh();
  }

  @override
  void initState() {
    super.initState();
    _startRefresh(initial: true);
  }

  @override
  void dispose() {
    _loadGeneration++;
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _refresh() => _startRefresh(initial: false);

  void _startRefresh({required bool initial}) {
    final generation = ++_loadGeneration;
    final usage = widget.service.reclamationDiskUsage();
    final audit = _audit != null ? widget.service.reclamationRecords() : null;
    if (initial) {
      _usage = usage;
      _listingDirectories = true;
      _inventoryError = false;
      _inventoryErrorDetail = null;
      _showInventoryErrorDetail = false;
    } else {
      setState(() {
        _usage = usage;
        if (audit != null) _audit = audit;
        _listingDirectories = true;
        _inventoryError = false;
        _inventoryErrorDetail = null;
        _showInventoryErrorDetail = false;
      });
    }
    unawaited(_loadInventory(generation));
  }

  Future<void> _loadInventory(int generation) async {
    try {
      final paths = await widget.service.registeredCleanupDirectories();
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _listingDirectories = false;
        final existing = Map<String, Map<String, Object?>?>.of(_directories);
        _directories
          ..clear()
          ..addEntries(paths.map((path) => MapEntry(path, existing[path])));
        _directoryErrors.removeWhere((path, _) => !paths.contains(path));
        _selectedALevel.removeWhere((path, _) => !paths.contains(path));
        _loadingDirectories
          ..clear()
          ..addAll(paths);
      });
      unawaited(_loadGlobalPolicy(paths, generation));
      if (paths.isEmpty) return;

      var cursor = 0;
      final workers = math.min(_previewConcurrency, paths.length);
      await Future.wait([
        for (var i = 0; i < workers; i++)
          () async {
            while (cursor < paths.length &&
                mounted &&
                generation == _loadGeneration) {
              final path = paths[cursor++];
              await _previewSingleDirectory(path, generation);
            }
          }(),
      ]);
    } on Object catch (error) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _listingDirectories = false;
        _directories.clear();
        _loadingDirectories.clear();
        _directoryErrors.clear();
        _selectedALevel.clear();
        _inventoryError = true;
        _inventoryErrorDetail = error is GcmException
            ? error.message
            : '$error';
        _showInventoryErrorDetail = false;
      });
    }
  }

  Future<void> _previewSingleDirectory(String path, int generation) async {
    try {
      final report = await widget.service.previewDirectoryCleanup(
        path: path,
        mode: CleanupPreviewMode.history,
        kubernetes: widget.kubernetes,
      );
      if (!mounted || generation != _loadGeneration) return;
      final validIds = _aLevelCandidateIds(report);
      setState(() {
        _directories[path] = report;
        _directoryErrors.remove(path);
        _loadingDirectories.remove(path);
        final selected = _selectedALevel[path];
        if (selected != null) {
          selected.removeWhere((id) => !validIds.contains(id));
          if (selected.isEmpty) _selectedALevel.remove(path);
        }
      });
    } on Object catch (error) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _directories[path] = const {'directoryStatus': 'unavailable'};
        _directoryErrors[path] = error is GcmException
            ? error.message
            : '$error';
        _loadingDirectories.remove(path);
        _selectedALevel.remove(path);
      });
    }
  }

  Future<void> _retryDirectory(String path) async {
    if (_loadingDirectories.contains(path)) return;
    final generation = _loadGeneration;
    setState(() {
      _loadingDirectories.add(path);
      _directoryErrors.remove(path);
    });
    await _previewSingleDirectory(path, generation);
  }

  Future<void> _loadGlobalPolicy(List<String> paths, int generation) async {
    final probes = <String>[
      ...paths,
      if (paths.isEmpty) Platform.environment['HOME'] ?? '/',
    ];
    for (final probe in probes) {
      if (probe.isEmpty) continue;
      try {
        final policy = await widget.service.readDirectoryCleanupPolicy(probe);
        if (!mounted || generation != _loadGeneration) return;
        setState(() => _globalAutoReclaim = policy.imageHistoryGlobalEnabled);
        return;
      } on Object {
        // 某个目录缺失或不可核实时尝试下一个候选。
      }
    }
    if (mounted &&
        generation == _loadGeneration &&
        _globalAutoReclaim == null) {
      setState(() => _globalAutoReclaim = null);
    }
  }

  Future<void> _toggleGlobalAutoReclaim(bool enabled) async {
    if (_globalPolicyBusy) return;
    setState(() => _globalPolicyBusy = true);
    try {
      await widget.service.setImageHistoryGlobalEnabled(enabled);
      if (mounted) {
        setState(() => _globalAutoReclaim = enabled);
      }
    } on Object catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('更新全局 A 级自动回收失败：$error')));
      }
    } finally {
      if (mounted) setState(() => _globalPolicyBusy = false);
    }
  }

  Set<String> _aLevelCandidateIds(Map<String, Object?>? report) =>
      cleanupReportRows(report, 'confirmationRequired')
          .where(isALevelRetainedCandidate)
          .map((row) => row['id'])
          .whereType<String>()
          .toSet();

  bool _matchesInventoryRow(String query, Map<String, Object?> row) => _matches(
    query,
    [row['reference'], row['kind'], row['identity'], row['id'], row['reason']],
  );

  Map<String, Set<String>> _visibleALevelByPath(String query) {
    final map = <String, Set<String>>{};
    for (final MapEntry(key: path, value: report) in _directories.entries) {
      final pathMatches = _matches(query, [path]);
      final ids = <String>{};
      for (final row in cleanupReportRows(report, 'confirmationRequired')) {
        if (!isALevelRetainedCandidate(row)) continue;
        final id = row['id'];
        if (id is! String) continue;
        if (pathMatches || _matchesInventoryRow(query, row)) {
          ids.add(id);
        }
      }
      if (ids.isNotEmpty) map[path] = ids;
    }
    return map;
  }

  int _countIds(Map<String, Set<String>> map) =>
      map.values.fold(0, (sum, set) => sum + set.length);

  void _toggleALevel(String path, String id, bool selected) {
    setState(() {
      if (selected) {
        _selectedALevel.putIfAbsent(path, () => <String>{}).add(id);
      } else {
        final set = _selectedALevel[path];
        set?.remove(id);
        if (set != null && set.isEmpty) _selectedALevel.remove(path);
      }
    });
  }

  Future<void> _batchApproveSelected() async {
    if (_batchBusy) return;
    final selectedPaths = _selectedALevel.entries
        .where((entry) => entry.value.isNotEmpty)
        .map((entry) => entry.key)
        .toList();
    if (selectedPaths.isEmpty) return;

    final shownByPath = {
      for (final path in selectedPaths)
        path: _aLevelCandidateIds(_directories[path]),
    };
    final initialByPath = {
      for (final entry in _selectedALevel.entries)
        if (entry.value.isNotEmpty) entry.key: Set<String>.of(entry.value),
    };

    setState(() => _batchBusy = true);
    try {
      final rawGroups = await widget.service.planCleanupHistoryBatch(
        selectedPaths,
      );
      if (!mounted) return;
      final groups = <Map<String, Object?>>[
        for (final group in rawGroups)
          if (group['path'] case final String groupPath)
            {
              ...group,
              if (group['candidates'] is List)
                'candidates': batchGroupCandidates(group)
                    .where(
                      (item) =>
                          shownByPath[groupPath]?.contains(item['id']) ?? false,
                    )
                    .toList(),
            }
          else
            group,
      ];
      setState(() => _showingBatchDialog = true);
      final confirmed = await showDialog<Map<int, Set<String>>>(
        context: context,
        barrierDismissible: false,
        builder: (context) {
          final size = MediaQuery.sizeOf(context);
          final width = math.min(720.0, math.max(280.0, size.width - 48.0));
          final maxHeight = math.max(320.0, size.height - 96.0);
          return Dialog(
            insetPadding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: width,
                maxHeight: maxHeight,
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: InlineRetainedApprovalSection(
                  groups: groups,
                  initialSelectedByPath: initialByPath,
                  onCancel: () => Navigator.of(context).pop(),
                  onConfirm: (selected) => Navigator.of(context).pop(selected),
                ),
              ),
            ),
          );
        },
      );
      if (!mounted || confirmed == null) return;
      setState(() => _showingBatchDialog = false);
      final approvals = resolveBatchApprovals(groups, confirmed);
      if (approvals.isEmpty) return;
      final results = await widget.service.executeCleanupHistoryBatch(
        approvals,
        source: RetainedCleanupSource.desktop,
      );
      if (!mounted) return;
      setState(() {
        _selectedALevel.clear();
        _lastBatchResults = results;
      });
      _refresh();
    } on Object catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('跨目录历史批量回收失败：$error')));
      }
    } finally {
      if (mounted) {
        setState(() {
          _batchBusy = false;
          _showingBatchDialog = false;
        });
      }
    }
  }

  Future<void> _openDirectory(
    String path, {
    CleanupPreviewMode mode = CleanupPreviewMode.history,
    WorkspacePowerAction? powerAction,
  }) async {
    var changed = false;
    final cachedReport =
        mode == CleanupPreviewMode.history &&
            powerAction == null &&
            !_directoryErrors.containsKey(path)
        ? _directories[path]
        : null;
    await showDialog<void>(
      context: context,
      builder: (_) => DirectoryCleanupPreviewDialog(
        service: widget.service,
        kubernetes: widget.kubernetes,
        initialDirectory: path,
        initialMode: mode,
        initialReport: cachedReport,
        initialPowerAction: powerAction,
        onChanged: () => changed = true,
      ),
    );
    if (mounted && changed) _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final query = _search.text.trim().toLowerCase();
    final visibleALevel = _visibleALevelByPath(query);
    final totalVisibleALevel = _countIds(visibleALevel);
    final selectedALevelCount = _countIds(_selectedALevel);
    final allVisibleSelected =
        totalVisibleALevel > 0 &&
        visibleALevel.entries.every(
          (entry) => entry.value.every(
            (id) => _selectedALevel[entry.key]?.contains(id) ?? false,
          ),
        );

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
            _searchFocus.requestFocus,
      },
      child: Focus(
        autofocus: true,
        onKeyEvent: (_, event) => handleEscapeKeyEvent(
          event,
          _search.text.isNotEmpty ? () => setState(_search.clear) : null,
        ),
        child: PageStorage(
          bucket: _storage,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Wrap(
                spacing: 16,
                runSpacing: 8,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('资源回收', style: theme.textTheme.titleLarge),
                  _buildGlobalToggle(context),
                ],
              ),
              const SizedBox(height: 12),
              _buildUsage(),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final records in [false, true])
                    ChoiceChip(
                      visualDensity: VisualDensity.compact,
                      label: Text(records ? '回收记录' : '资源盘点'),
                      selected: _showRecords == records,
                      onSelected: (selected) {
                        if (!selected) return;
                        setState(() {
                          _showRecords = records;
                          if (records) {
                            _audit ??= widget.service.reclamationRecords();
                          }
                        });
                      },
                    ),
                  IconButton(
                    tooltip: '刷新回收页',
                    onPressed: _refresh,
                    icon: const Icon(Icons.refresh),
                  ),
                  if (!_showRecords &&
                      (totalVisibleALevel > 0 || selectedALevelCount > 0)) ...[
                    TextButton(
                      onPressed: _batchBusy
                          ? null
                          : () => setState(() {
                              if (totalVisibleALevel == 0) {
                                _selectedALevel.clear();
                              } else if (allVisibleSelected) {
                                for (final entry in visibleALevel.entries) {
                                  final set = _selectedALevel[entry.key];
                                  set?.removeAll(entry.value);
                                  if (set != null && set.isEmpty) {
                                    _selectedALevel.remove(entry.key);
                                  }
                                }
                              } else {
                                for (final entry in visibleALevel.entries) {
                                  _selectedALevel
                                      .putIfAbsent(entry.key, () => <String>{})
                                      .addAll(entry.value);
                                }
                              }
                            }),
                      child: Text(
                        totalVisibleALevel == 0 || allVisibleSelected
                            ? '取消全选'
                            : '全选 A 级候选（$totalVisibleALevel）',
                      ),
                    ),
                    FilledButton(
                      key: const Key('reclamation-batch-approve'),
                      style: FilledButton.styleFrom(
                        backgroundColor: GcmColors.destructive(context),
                        foregroundColor: theme.colorScheme.onError,
                      ),
                      onPressed: _batchBusy || selectedALevelCount == 0
                          ? null
                          : _batchApproveSelected,
                      child: Text('批量回收已选（$selectedALevelCount）'),
                    ),
                  ],
                  if (!_showRecords && _loadingDirectories.isNotEmpty)
                    Text(
                      '已检查 ${_directories.length - _loadingDirectories.length}/${_directories.length}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: GcmColors.textSecondary(context),
                      ),
                    ),
                ],
              ),
              if (!_showRecords && _lastBatchResults != null) ...[
                const SizedBox(height: 12),
                _buildBatchResultsBanner(_lastBatchResults!),
              ],
              const SizedBox(height: 8),
              TextField(
                controller: _search,
                focusNode: _searchFocus,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  isDense: true,
                  border: const OutlineInputBorder(),
                  prefixIcon: const Icon(Icons.search, size: 16),
                  hintText: '搜索名称、身份或目录',
                  suffixIcon: _search.text.isEmpty
                      ? null
                      : Focus(
                          canRequestFocus: false,
                          descendantsAreFocusable: false,
                          child: IconButton(
                            tooltip: '清除搜索',
                            icon: const Icon(Icons.clear, size: 16),
                            onPressed: () {
                              setState(_search.clear);
                              _searchFocus.requestFocus();
                            },
                          ),
                        ),
                ),
              ),
              const SizedBox(height: 12),
              if (_showRecords) _buildRecords() else ..._buildInventory(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildGlobalToggle(BuildContext context) {
    final theme = Theme.of(context);
    final value = _globalAutoReclaim;
    return Tooltip(
      message: value == null
          ? '当前无法读取全局 A 级自动回收策略'
          : '自动清理已被新版本替换的旧镜像（全应用生效）。关闭后，尚未提交的回收停止。',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '全局 A 级自动回收',
            style: theme.textTheme.bodySmall?.copyWith(
              color: GcmColors.textSecondary(context),
            ),
          ),
          const SizedBox(width: 6),
          Switch(
            key: const Key('reclamation-global-auto-reclaim'),
            value: value ?? false,
            onChanged: value == null || _globalPolicyBusy
                ? null
                : _toggleGlobalAutoReclaim,
          ),
        ],
      ),
    );
  }

  Widget _buildBatchResultsBanner(List<Map<String, Object?>> results) {
    return SectionCard(
      title: '最近批量回收结果',
      actions: [
        IconButton(
          tooltip: '收起结果',
          icon: const Icon(Icons.close, size: 16),
          onPressed: () => setState(() => _lastBatchResults = null),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final result in results) ...[
            SelectableText(
              '${result['path'] ?? ''}',
              style: monoTextStyle(context),
            ),
            CleanupOutcomeView(execution: result),
            const SizedBox(height: 6),
          ],
        ],
      ),
    );
  }

  Widget _buildUsage() {
    final partial =
        _inventoryError ||
        _loadingDirectories.isNotEmpty ||
        _directories.values.any(
          (report) =>
              report?['directoryStatus'] == 'unavailable' ||
              cleanupReportRows(report, 'unavailable').isNotEmpty,
        );
    final completedCount = _directories.values
        .where((report) => report != null)
        .length;
    String count(String group) {
      if (_listingDirectories || (_anyLoading && completedCount == 0)) {
        return '读取中…';
      }
      final total = _directories.entries
          .expand(
            (dir) => [
              for (final row in cleanupReportRows(dir.value, group))
                (
                  dir.key,
                  row['kind'],
                  row['identity'] ?? row['id'] ?? row['reference'],
                ),
            ],
          )
          .toSet()
          .length;
      return partial ? (total == 0 ? '未知' : '已知 $total 项') : '$total 项';
    }

    return FutureBuilder(
      future: _usage,
      builder: (context, snapshot) {
        String size(int? bytes) =>
            snapshot.connectionState != ConnectionState.done
            ? '读取中…'
            : bytes == null
            ? '未知'
            : formatBytes(bytes);
        return Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            _UsagePill(text: '镜像占用 ${size(snapshot.data?.images)}'),
            _UsagePill(text: '卷占用 ${size(snapshot.data?.volumes)}'),
            _UsagePill(text: '历史候选 ${count('confirmationRequired')}'),
            _UsagePill(text: '保留 ${count('retained')}'),
          ],
        );
      },
    );
  }

  List<Widget> _buildInventory() {
    final theme = Theme.of(context);
    final query = _search.text.trim().toLowerCase();
    final directories = <Widget>[];
    for (final MapEntry(key: path, value: report) in _directories.entries) {
      final isDirLoading = _loadingDirectories.contains(path);
      final errorMessage = _directoryErrors[path];
      final rawStatus = report?['directoryStatus'];
      final status = rawStatus == null || rawStatus == 'available'
          ? null
          : directoryStatusLabel(rawStatus);
      final pathMatches = _matches(query, [path]);
      final rows = <Widget>[];
      for (final (group, label) in const [
        ('confirmationRequired', '需要明确确认'),
        ('retained', '保留'),
        ('unavailable', '无法检查'),
        ('unassociated', '未关联'),
      ]) {
        for (final row in cleanupReportRows(report, group)) {
          if (!pathMatches &&
              group != 'unavailable' &&
              !_matchesInventoryRow(query, row)) {
            continue;
          }
          final title = '${row['reference'] ?? row['identity'] ?? '未知资源'}';
          final rawId = row['id'];
          final rowId = rawId is String ? rawId : null;
          final canBatchSelect =
              group == 'confirmationRequired' &&
              isALevelRetainedCandidate(row) &&
              rowId != null;
          final checked =
              canBatchSelect &&
              (_selectedALevel[path]?.contains(rowId) ?? false);
          rows.add(
            ExpansionTile(
              key: PageStorageKey((
                path,
                group,
                row['kind'],
                row['identity'],
                row['id'],
                title,
              )),
              leading: canBatchSelect
                  ? Tooltip(
                      message: '加入跨目录 A 级批量回收',
                      child: Checkbox(
                        key: Key('batch-select-$path-$rowId'),
                        value: checked,
                        onChanged: _batchBusy
                            ? null
                            : (value) =>
                                  _toggleALevel(path, rowId, value == true),
                      ),
                    )
                  : StateDot(
                      state: switch (group) {
                        'confirmationRequired' => 'warning',
                        'unavailable' => 'failed',
                        _ => 'stopped',
                      },
                      size: 8,
                      label: label,
                    ),
              title: Text(title),
              subtitle: Text('$label · ${cleanupKindLabel(row['kind'])}'),
              tilePadding: const EdgeInsetsDirectional.only(start: 32, end: 16),
              expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
              childrenPadding: const EdgeInsets.symmetric(horizontal: 16),
              children: [CleanupPreviewItem(item: row)],
            ),
          );
        }
      }
      final exception =
          status != null || cleanupReportRows(report, 'unavailable').isNotEmpty;
      if (!pathMatches && rows.isEmpty && !exception) continue;
      final subtitle = [
        if (isDirLoading) '正在检查…',
        ?status,
        if (cleanupReportRows(report, 'unavailable').isNotEmpty) '存在无法检查的资源',
      ].join(' · ');
      directories.add(
        ExpansionTile(
          key: query.isEmpty
              ? PageStorageKey((path, exception))
              : ValueKey(('search', path)),
          initiallyExpanded: query.isNotEmpty || exception,
          leading: isDirLoading
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : StateDot(
                  state: rawStatus == null
                      ? 'stopped'
                      : directoryStatusSeverity(rawStatus),
                  size: 8,
                  label: status ?? '目录已核实',
                ),
          title: Text(path, style: monoTextStyle(context)),
          subtitle: subtitle.isEmpty ? null : Text(subtitle),
          expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TextButton(
                    key: Key('open-cleanup-$path'),
                    onPressed: isDirLoading ? null : () => _openDirectory(path),
                    child: const Text('打开目录清理…'),
                  ),
                  PopupMenuButton<_DirectoryQuickAction>(
                    tooltip: '单目录快捷操作',
                    enabled: !isDirLoading,
                    onSelected: (action) {
                      switch (action) {
                        case _DirectoryQuickAction.history:
                          unawaited(
                            _openDirectory(
                              path,
                              mode: CleanupPreviewMode.history,
                            ),
                          );
                        case _DirectoryQuickAction.workspace:
                          unawaited(
                            _openDirectory(
                              path,
                              mode: CleanupPreviewMode.workspace,
                            ),
                          );
                        case _DirectoryQuickAction.pause:
                          unawaited(
                            _openDirectory(
                              path,
                              mode: CleanupPreviewMode.workspace,
                              powerAction: WorkspacePowerAction.pause,
                            ),
                          );
                        case _DirectoryQuickAction.deep:
                          unawaited(
                            _openDirectory(path, mode: CleanupPreviewMode.deep),
                          );
                      }
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                        value: _DirectoryQuickAction.history,
                        child: Text('历史清理'),
                      ),
                      PopupMenuItem(
                        value: _DirectoryQuickAction.workspace,
                        child: Text('工作区释放'),
                      ),
                      PopupMenuItem(
                        value: _DirectoryQuickAction.pause,
                        child: Text('暂停工作区'),
                      ),
                      PopupMenuItem(
                        value: _DirectoryQuickAction.deep,
                        child: Text('深度清理'),
                      ),
                    ],
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 6,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '快捷操作',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: isDirLoading
                                  ? GcmColors.textSecondary(context)
                                  : theme.colorScheme.primary,
                            ),
                          ),
                          Icon(
                            Icons.arrow_drop_down,
                            size: 16,
                            color: isDirLoading
                                ? GcmColors.textSecondary(context)
                                : theme.colorScheme.primary,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (isDirLoading && report == null)
              const ListTile(title: Text('正在检查目录…')),
            if (errorMessage != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(
                      errorMessage,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                    TextButton(
                      onPressed: isDirLoading
                          ? null
                          : () => _retryDirectory(path),
                      child: const Text('重试检查'),
                    ),
                  ],
                ),
              ),
            if (report != null && rows.isEmpty && status == null)
              const ListTile(title: Text('没有可显示的资源')),
            ...rows,
          ],
        ),
      );
    }
    return [
      if (_anyLoading || (_batchBusy && !_showingBatchDialog))
        const LinearProgressIndicator(),
      if (_inventoryError)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('无法读取已登记目录。请刷新重试。'),
              if (_inventoryErrorDetail != null) ...[
                TextButton(
                  onPressed: () => setState(
                    () =>
                        _showInventoryErrorDetail = !_showInventoryErrorDetail,
                  ),
                  child: Text(_showInventoryErrorDetail ? '隐藏错误详情' : '查看错误详情'),
                ),
                if (_showInventoryErrorDetail)
                  SelectableText(
                    _inventoryErrorDetail!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
              ],
            ],
          ),
        ),
      if (!_anyLoading && !_inventoryError && directories.isEmpty)
        Text(_directories.isEmpty ? '暂无已登记目录' : '没有匹配的资源'),
      ...directories,
    ];
  }

  Widget _buildRecords() => FutureBuilder(
    future: _audit,
    builder: (context, snapshot) {
      final audit = snapshot.data;
      if (snapshot.connectionState != ConnectionState.done) {
        return const LinearProgressIndicator();
      }
      if (audit == null) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('无法读取回收记录。请刷新重试。'),
            if (snapshot.hasError)
              SelectableText(
                '${snapshot.error}',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: Theme.of(context).colorScheme.error),
              ),
          ],
        );
      }
      final query = _search.text.trim().toLowerCase();
      final sources = {
        for (final row in audit.records) reclamationSourceLabel(row['source']),
      }.toList()..sort();
      final activeSource =
          _sourceFilter != null && sources.contains(_sourceFilter)
          ? _sourceFilter
          : null;
      final records = audit.records.where((row) {
        final sourceLabel = reclamationSourceLabel(row['source']);
        if (activeSource != null && sourceLabel != activeSource) return false;
        return _matches(query, [
          row['reference'],
          row['id'],
          row['imageId'],
          row['path'],
          row['project'],
          sourceLabel,
        ]);
      }).toList();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (audit.incomplete) const Text('部分回收记录无法读取。请刷新重试。'),
          if (sources.isNotEmpty) ...[
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                ChoiceChip(
                  visualDensity: VisualDensity.compact,
                  label: const Text('全部来源'),
                  selected: activeSource == null,
                  onSelected: (_) => setState(() => _sourceFilter = null),
                ),
                for (final source in sources)
                  ChoiceChip(
                    visualDensity: VisualDensity.compact,
                    label: Text(source),
                    selected: activeSource == source,
                    onSelected: (selected) => setState(
                      () => _sourceFilter = selected ? source : null,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
          ],
          if (audit.records.isNotEmpty)
            Text(
              '搜索范围：最近 100 条回收记录',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: GcmColors.textSecondary(context)),
            ),
          if (records.isEmpty && !audit.incomplete)
            Text(query.isEmpty && activeSource == null ? '暂无回收记录' : '没有匹配的记录'),
          for (final row in records) ReclamationReceiptTile(row: row),
        ],
      );
    },
  );
}

class _UsagePill extends StatelessWidget {
  const _UsagePill({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Text(text, style: theme.textTheme.bodySmall),
    );
  }
}

bool _matches(String query, List<Object?> values) =>
    query.isEmpty ||
    values.whereType<String>().any(
      (value) => value.toLowerCase().contains(query),
    );

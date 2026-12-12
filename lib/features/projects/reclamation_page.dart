import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/kubernetes_service.dart';
import '../../services/project_cleanup.dart';
import '../../services/project_service.dart';
import '../../ui/text.dart';
import 'directory_cleanup_preview_dialog.dart';

class ReclamationPage extends StatefulWidget {
  const ReclamationPage({super.key, required this.service, this.kubernetes});

  final ProjectService service;
  final KubernetesService? kubernetes;

  @override
  State<ReclamationPage> createState() => _ReclamationPageState();
}

class _ReclamationPageState extends State<ReclamationPage> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _storage = PageStorageBucket();
  Future<({int? images, int? volumes})>? _usage;
  Future<({List<Map<String, Object?>> records, bool incomplete})>? _audit;
  final _directories = <String, Map<String, Object?>?>{};
  bool _loading = true;
  bool _inventoryError = false;
  bool _showRecords = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _refresh() {
    setState(() {
      _usage = widget.service.reclamationDiskUsage();
      if (_audit != null) _audit = widget.service.reclamationRecords();
      _loading = true;
      _inventoryError = false;
    });
    unawaited(_loadInventory());
  }

  Future<void> _loadInventory() async {
    try {
      final paths = await widget.service.registeredCleanupDirectories();
      if (!mounted) return;
      setState(() {
        _directories.removeWhere((path, _) => !paths.contains(path));
        for (final path in paths) {
          _directories.putIfAbsent(path, () => null);
        }
      });
      for (final path in paths) {
        Map<String, Object?> report;
        try {
          report = await widget.service.previewDirectoryCleanup(
            path: path,
            mode: CleanupPreviewMode.history,
            kubernetes: widget.kubernetes,
          );
        } on Object {
          report = const {'directoryStatus': 'unavailable'};
        }
        if (!mounted) return;
        setState(() => _directories[path] = report);
      }
    } on Object {
      if (mounted) {
        setState(() {
          _directories.clear();
          _inventoryError = true;
        });
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openDirectory(String path) async {
    await showDialog<void>(
      context: context,
      builder: (_) => DirectoryCleanupPreviewDialog(
        service: widget.service,
        kubernetes: widget.kubernetes,
        initialDirectory: path,
      ),
    );
    if (mounted) _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
            _searchFocus.requestFocus,
      },
      child: Focus(
        canRequestFocus: false,
        child: PageStorage(
          bucket: _storage,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text('资源回收', style: theme.textTheme.titleLarge),
              const SizedBox(height: 12),
              _buildUsage(),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final records in [false, true])
                    ChoiceChip(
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
                    onPressed: _loading ? null : _refresh,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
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
                      : IconButton(
                          tooltip: '清除搜索',
                          icon: const Icon(Icons.clear, size: 16),
                          onPressed: () {
                            setState(_search.clear);
                            _searchFocus.requestFocus();
                          },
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

  Widget _buildUsage() {
    final partial =
        _inventoryError ||
        _directories.values.any(
          (report) =>
              report?['directoryStatus'] == 'unavailable' ||
              _rows(report, 'unavailable').isNotEmpty,
        );
    String count(String group) {
      if (_loading) return '读取中…';
      final total = _directories.entries
          .expand(
            (dir) => [
              for (final row in _rows(dir.value, group))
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
          spacing: 20,
          runSpacing: 8,
          children: [
            Text('镜像占用 ${size(snapshot.data?.images)}'),
            Text('卷占用 ${size(snapshot.data?.volumes)}'),
            Text('历史候选 ${count('confirmationRequired')}'),
            Text('保留 ${count('retained')}'),
          ],
        );
      },
    );
  }

  List<Widget> _buildInventory() {
    final query = _search.text.trim().toLowerCase();
    final directories = <Widget>[];
    for (final MapEntry(key: path, value: report) in _directories.entries) {
      final status = switch (report?['directoryStatus']) {
        'missing' => '目录已不存在',
        'identityChanged' => '目录身份已变化',
        'identityUnverified' => '目录身份无法核实',
        'unavailable' => '无法检查目录',
        _ => null,
      };
      final pathMatches = _matches(query, [path]);
      final rows = <Widget>[];
      for (final (group, label) in const [
        ('confirmationRequired', '需要明确确认'),
        ('retained', '保留'),
        ('unavailable', '无法检查'),
        ('unassociated', '未关联'),
      ]) {
        for (final row in _rows(report, group)) {
          if (!pathMatches &&
              group != 'unavailable' &&
              !_matches(query, [
                row['reference'],
                row['kind'],
                row['identity'],
                row['id'],
                row['reason'],
              ])) {
            continue;
          }
          final title = '${row['reference'] ?? row['identity'] ?? '未知资源'}';
          rows.add(
            ExpansionTile(
              key: PageStorageKey((
                path,
                group,
                row['kind'],
                row['identity'],
                title,
              )),
              title: Text(title),
              subtitle: Text('$label · ${row['kind'] ?? '盘点状态'}'),
              tilePadding: const EdgeInsetsDirectional.only(start: 32, end: 16),
              expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
              childrenPadding: const EdgeInsets.symmetric(horizontal: 16),
              children: [CleanupPreviewItem(item: row)],
            ),
          );
        }
      }
      final exception =
          status != null || _rows(report, 'unavailable').isNotEmpty;
      if (!pathMatches && rows.isEmpty && !exception) continue;
      final subtitle = [
        ?status,
        if (_rows(report, 'unavailable').isNotEmpty) '存在无法检查的资源',
      ].join(' · ');
      directories.add(
        ExpansionTile(
          key: query.isEmpty ? PageStorageKey(path) : ValueKey((path, query)),
          initiallyExpanded: query.isNotEmpty || exception,
          title: Text(path, style: monoTextStyle(context)),
          subtitle: subtitle.isEmpty ? null : Text(subtitle),
          expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: _loading ? null : () => _openDirectory(path),
                child: const Text('打开目录清理…'),
              ),
            ),
            if (report == null) const ListTile(title: Text('正在检查目录…')),
            if (report != null && rows.isEmpty && status == null)
              const ListTile(title: Text('没有可显示的资源')),
            ...rows,
          ],
        ),
      );
    }
    return [
      if (_loading) const LinearProgressIndicator(),
      if (_inventoryError) const Text('无法读取已登记目录。请刷新重试。'),
      if (!_loading && !_inventoryError && directories.isEmpty)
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
      if (audit == null) return const Text('无法读取回收记录。请刷新重试。');
      final query = _search.text.trim().toLowerCase();
      final records = audit.records.where(
        (row) => _matches(query, [
          row['reference'],
          row['id'],
          row['imageId'],
          row['path'],
          row['project'],
          _sourceLabel(row['source']),
        ]),
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (audit.incomplete) const Text('部分回收记录无法读取。请刷新重试。'),
          if (audit.records.isNotEmpty) const Text('搜索范围：最近 100 条回收记录'),
          if (records.isEmpty && !audit.incomplete)
            Text(query.isEmpty ? '暂无回收记录' : '没有匹配的记录'),
          for (final row in records) _ReclamationReceipt(row: row),
        ],
      );
    },
  );
}

bool _matches(String query, List<Object?> values) =>
    query.isEmpty ||
    values.whereType<String>().any(
      (value) => value.toLowerCase().contains(query),
    );

Iterable<Map<String, Object?>> _rows(
  Map<String, Object?>? report,
  String key,
) => (report?[key] as List? ?? const []).whereType<Map<String, Object?>>();

String _sourceLabel(Object? source) => switch (source) {
  'automaticHistory' => '自动回收',
  'desktop' || 'ui' => '桌面',
  'mcp' => 'MCP',
  'preauthorized' => '预授权回收',
  'manual' || 'approvedCleanup' => '人工批准',
  'projectReclaim' => '项目回收',
  'publishDeleteLocal' || 'publishRollback' => '镜像归档',
  _ => '来源未知',
};

class _ReclamationReceipt extends StatelessWidget {
  const _ReclamationReceipt({required this.row});

  final Map<String, Object?> row;

  @override
  Widget build(BuildContext context) {
    final result = switch (row['status'] ?? row['result']) {
      'deleted' when row['reason'] == 'eligible' => '删除请求已成功',
      'deleted' => '已删除',
      'alreadyAbsent' => '原生对象已不存在',
      'tagRemoved' => '仅移除标签',
      'skipped' => '已跳过',
      'retained' => '已保留',
      'failed' => '失败',
      'submitted' || 'pending' => '待核对',
      _ => '结果未知',
    };
    final time = DateTime.tryParse('${row['time']}')?.toLocal();
    final source = _sourceLabel(row['source']);
    final directory = row['path'] ?? row['project'];
    return ExpansionTile(
      key: PageStorageKey((
        row['planId'],
        row['time'],
        row['source'],
        row['id'],
        row['reference'],
      )),
      title: Text('${row['reference'] ?? '未知资源'}'),
      subtitle: Text(
        '$result · $source${time == null ? '' : ' · ${formatDateTime(time)}'}',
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
              if ((row['id'] ?? row['imageId']) case final String id)
                Text('资源身份：$id', style: monoTextStyle(context))
              else
                const Text('资源身份未知'),
              if (row['planId'] case final String id)
                Text('计划：$id', style: monoTextStyle(context)),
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

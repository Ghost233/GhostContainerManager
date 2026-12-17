import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/kubernetes_service.dart';
import '../../services/project_cleanup.dart';
import '../../services/project_service.dart';
import '../../ui/components.dart';
import '../../ui/desktop_layout.dart';
import '../../ui/text.dart';
import 'directory_cleanup_preview_dialog.dart';
import 'startup_inventory_dialog.dart';

class ManagementDirectoriesPage extends StatefulWidget {
  const ManagementDirectoriesPage({
    super.key,
    required this.service,
    required this.layout,
    required this.legacyProjects,
    this.kubernetes,
  });

  final ProjectService service;
  final DesktopLayout layout;
  final Widget legacyProjects;
  final KubernetesService? kubernetes;

  @override
  State<ManagementDirectoriesPage> createState() =>
      _ManagementDirectoriesPageState();
}

class _ManagementDirectoriesPageState extends State<ManagementDirectoriesPage> {
  static const _layoutPage = 'management-directory';
  static const _registeredGroup = 'registered';
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  late Future<Map<String, String>> _directories;
  String? _selectedPath;
  bool _legacy = false;
  bool _wide = false;

  @override
  void initState() {
    super.initState();
    _directories = widget.service.managedDirectoryStatuses();
  }

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _refresh() => setState(() {
    _directories = widget.service.managedDirectoryStatuses();
  });

  void _returnToSearch() {
    setState(() {
      _selectedPath = null;
      _legacy = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _openPreview([String? path]) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (_) => DirectoryCleanupPreviewDialog(
          service: widget.service,
          kubernetes: widget.kubernetes,
          initialDirectory: path,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.keyF, meta: true): () {
        if (_wide) {
          _searchFocus.requestFocus();
        } else {
          _returnToSearch();
        }
      },
      if (_selectedPath != null || _legacy)
        const SingleActivator(LogicalKeyboardKey.escape): _returnToSearch,
    },
    child: Focus(
      autofocus: true,
      child: _legacy
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextButton.icon(
                  onPressed: _returnToSearch,
                  icon: const Icon(Icons.chevron_left),
                  label: const Text('返回管理目录'),
                ),
                Expanded(child: widget.legacyProjects),
              ],
            )
          : FutureBuilder<Map<String, String>>(
              future: _directories,
              builder: (context, snapshot) => ListenableBuilder(
                listenable: widget.layout,
                builder: (context, _) => LayoutBuilder(
                  builder: (context, constraints) =>
                      _buildBrowser(context, snapshot, constraints.maxWidth),
                ),
              ),
            ),
    ),
  );

  Widget _buildBrowser(
    BuildContext context,
    AsyncSnapshot<Map<String, String>> snapshot,
    double width,
  ) {
    _wide = width >= 690;
    final paths = snapshot.data ?? const <String, String>{};
    final selected = _selectedPath;
    final status = paths[selected];
    final detail = selected == null || status == null
        ? null
        : _DirectoryDetail(
            key: ValueKey(selected),
            path: selected,
            status: status,
            service: widget.service,
            kubernetes: widget.kubernetes,
            layout: widget.layout,
            showBack: !_wide,
            onBack: _returnToSearch,
            onRefresh: _refresh,
            onPreview: () => _openPreview(selected),
            revision: _directories,
          );
    if (!_wide && detail != null) return detail;
    final list = _buildList(context, snapshot);
    if (!_wide) return list;
    final listWidth = widget.layout
        .listWidth(_layoutPage)
        .clamp(280.0, width - 320.0);
    return Row(
      children: [
        SizedBox(width: listWidth, child: list),
        PaneDivider(
          label: '调整管理目录列表宽度',
          onResize: (delta) =>
              widget.layout.setListWidth(_layoutPage, listWidth + delta),
        ),
        Expanded(child: detail ?? const Center(child: Text('选择管理目录以查看详情'))),
      ],
    );
  }

  Widget _buildList(
    BuildContext context,
    AsyncSnapshot<Map<String, String>> snapshot,
  ) {
    final paths = snapshot.data ?? const <String, String>{};
    final query = _search.text.trim().toLowerCase();
    final matches = paths.entries
        .where((entry) => entry.key.toLowerCase().contains(query))
        .toList();
    final issues = matches.where((entry) => entry.value != 'available');
    final parents = paths.keys.map((path) => File(path).parent.path).toSet();
    final registered = matches
        .where((entry) => entry.value == 'available')
        .toList();
    final hidden =
        paths.values.where((status) => status != 'available').length -
        issues.length;
    final saved = widget.layout.resourceDisclosure(_layoutPage);
    final expanded = query.isNotEmpty || !saved.contains(_registeredGroup);
    final loading = snapshot.connectionState != ConnectionState.done;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '管理目录',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新管理目录',
                    onPressed: _refresh,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
              TextField(
                controller: _search,
                focusNode: _searchFocus,
                textInputAction: TextInputAction.search,
                decoration: const InputDecoration(
                  labelText: '搜索名称或父路径',
                  prefixIcon: Icon(Icons.search),
                  isDense: true,
                ),
                onChanged: (_) => setState(() {
                  if (_selectedPath != null &&
                      !_selectedPath!.toLowerCase().contains(
                        _search.text.trim().toLowerCase(),
                      )) {
                    _selectedPath = null;
                  }
                }),
                onSubmitted: (_) {
                  if (!loading && !snapshot.hasError && matches.length == 1) {
                    setState(() => _selectedPath = matches.single.key);
                  }
                },
              ),
              Wrap(
                spacing: 8,
                children: [
                  TextButton(
                    onPressed: () => _openPreview(),
                    child: const Text('目录清理预览…'),
                  ),
                  TextButton(
                    onPressed: () =>
                        showStartupInventory(context, widget.service),
                    child: const Text('启动盘点'),
                  ),
                  TextButton(
                    onPressed: () => setState(() => _legacy = true),
                    child: const Text('按项目名称管理…'),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (loading) const LinearProgressIndicator(),
        Expanded(
          child: snapshot.hasError
              ? _ReadFailure(
                  message: '读取管理目录失败',
                  error: snapshot.error!,
                  onRetry: _refresh,
                )
              : matches.isEmpty && hidden == 0
              ? Center(
                  child: Text(
                    loading
                        ? '正在读取登记…'
                        : query.isEmpty
                        ? '尚无已登记的管理目录'
                        : '没有匹配的管理目录',
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  children: [
                    if (hidden > 0)
                      TextButton(
                        onPressed: () => setState(() => _search.clear()),
                        child: Text('查看筛选范围外的 $hidden 项异常目录'),
                      ),
                    for (final entry in issues) _row(entry, parents),
                    if (registered.isNotEmpty)
                      ListTile(
                        leading: Icon(
                          expanded ? Icons.expand_more : Icons.chevron_right,
                        ),
                        title: Text('已登记 · ${registered.length}'),
                        dense: true,
                        onTap: query.isNotEmpty
                            ? null
                            : () {
                                if (!saved.add(_registeredGroup)) {
                                  saved.remove(_registeredGroup);
                                }
                                widget.layout.setResourceDisclosure(
                                  _layoutPage,
                                  saved,
                                );
                              },
                      ),
                    if (expanded)
                      for (final entry in registered) _row(entry, parents),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _row(MapEntry<String, String> entry, Set<String> parents) => Tooltip(
    message: entry.key,
    child: ListTile(
      key: ValueKey(entry.key),
      selected: entry.key == _selectedPath,
      leading: Icon(
        entry.value == 'available'
            ? Icons.folder_outlined
            : Icons.warning_amber,
      ),
      title: Text(_directoryName(entry.key), overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            compactPathDisplay(File(entry.key).parent.path, peers: parents),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: monoTextStyle(context),
          ),
          if (entry.value != 'available') Text(_statusLabel(entry.value)),
        ],
      ),
      onTap: () => setState(() => _selectedPath = entry.key),
    ),
  );
}

String _directoryName(String path) => path == '/' ? path : path.split('/').last;

String _statusLabel(String status) => switch (status) {
  'available' => '目录已核实',
  'missing' => '目录已不存在',
  'identityChanged' => '目录身份已变更',
  _ => '目录身份待核实',
};

enum _DirectorySection {
  overview('概览'),
  resources('资源'),
  dependencies('依赖'),
  reclamation('回收'),
  history('记录');

  const _DirectorySection(this.label);
  final String label;
}

class _DirectoryDetail extends StatefulWidget {
  const _DirectoryDetail({
    super.key,
    required this.path,
    required this.status,
    required this.service,
    required this.layout,
    required this.showBack,
    required this.onBack,
    required this.onPreview,
    required this.onRefresh,
    required this.revision,
    required this.kubernetes,
  });

  final String path, status;
  final KubernetesService? kubernetes;
  final ProjectService service;
  final DesktopLayout layout;
  final bool showBack;
  final VoidCallback onBack, onPreview, onRefresh;
  final Future<Map<String, String>> revision;

  @override
  State<_DirectoryDetail> createState() => _DirectoryDetailState();
}

class _DirectoryDetailState extends State<_DirectoryDetail> {
  _DirectorySection _section = _DirectorySection.overview;
  Future<WidgetBuilder>? _content;

  @override
  void didUpdateWidget(covariant _DirectoryDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision ||
        oldWidget.status != widget.status) {
      _content = _loadSection(_section);
    }
  }

  void _switchSection(_DirectorySection section) => setState(() {
    _section = section;
    _content = _loadSection(section);
  });

  @override
  Widget build(BuildContext context) => Focus(
    autofocus: widget.showBack,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (widget.showBack)
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: widget.onBack,
                          icon: const Icon(Icons.chevron_left),
                          label: const Text('返回列表'),
                        ),
                      ),
                    )
                  else
                    const Spacer(),
                  IconButton(
                    tooltip: '刷新目录详情',
                    onPressed: widget.onRefresh,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
              Text(
                _directoryName(widget.path),
                style: Theme.of(context).textTheme.titleLarge,
              ),
              Tooltip(
                message: widget.path,
                child: CopyValue(value: widget.path),
              ),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final section in _DirectorySection.values)
                    ChoiceChip(
                      label: Text(section.label),
                      selected: _section == section,
                      onSelected: (selected) {
                        if (selected) _switchSection(section);
                      },
                    ),
                ],
              ),
            ],
          ),
        ),
        Expanded(child: _buildSection()),
      ],
    ),
  );

  Widget _buildSection() {
    Widget scroll(Widget child) => ListView(
      key: ValueKey(_section),
      padding: const EdgeInsets.all(16),
      children: [child],
    );
    if (_content case final content?) {
      return FutureBuilder<WidgetBuilder>(
        future: content,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return _ReadFailure(
              message: '读取目录${_section.label}失败',
              error: snapshot.error!,
              onRetry: () => _switchSection(_section),
            );
          }
          return scroll(snapshot.requireData(context));
        },
      );
    }
    return scroll(switch (_section) {
      _DirectorySection.overview => SectionCard(
        title: '登记状态',
        child: Text(_statusLabel(widget.status)),
      ),
      _DirectorySection.resources => Text(
        '${_statusLabel(widget.status)}，请在回收中查看原登记的保护原因。',
      ),
      _DirectorySection.reclamation => SectionCard(
        title: '目录回收',
        actions: [
          OutlinedButton(
            onPressed: widget.onPreview,
            child: const Text('打开目录清理预览…'),
          ),
        ],
        child: const Text('选择回收范围并检查受影响资源。'),
      ),
      _DirectorySection.dependencies ||
      _DirectorySection.history => const SizedBox.shrink(),
    });
  }

  Future<WidgetBuilder>? _loadSection(_DirectorySection section) =>
      switch (section) {
        _DirectorySection.resources when widget.status == 'available' =>
          _loadResources(widget.path),
        _DirectorySection.dependencies => _loadDependencies(widget.path),
        _DirectorySection.history => _loadHistory(widget.path),
        _ => null,
      };

  Future<WidgetBuilder> _loadResources(String path) async {
    final inventory = await widget.service.readManagedDirectoryResources(path);
    final observed = {
      for (final container in inventory.containers)
        container.dockerId: container,
    };
    return (_) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _resourceGroup('containers', 'Docker 登记容器', [
          if (inventory.containerIds.isEmpty) const Text('没有登记容器'),
          for (final id in inventory.containerIds)
            ListTile(
              title: Text(observed[id]?.id ?? '当前端点未观察到此容器'),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  CopyValue(value: id),
                  if (observed[id] case final container?)
                    Text(container.failure ?? container.state.wireName),
                ],
              ),
            ),
        ]),
        _resourceGroup('namespaces', 'Kubernetes 命名空间登记', [
          if (inventory.namespaces.values.every((entries) => entries.isEmpty))
            const Text('没有命名空间登记'),
          for (final target in inventory.namespaces.entries)
            for (final namespace in target.value)
              ListTile(
                title: Text(namespace),
                subtitle: CopyValue(value: target.key),
              ),
        ]),
      ],
    );
  }

  Future<WidgetBuilder> _loadDependencies(String path) async {
    final report = await widget.service.previewDirectoryCleanup(
      path: path,
      mode: CleanupPreviewMode.history,
      kubernetes: widget.kubernetes,
    );
    return (_) => SectionCard(
      title: '引用与保护',
      actions: [
        OutlinedButton(
          onPressed: widget.onPreview,
          child: const Text('查看完整回收预览…'),
        ),
      ],
      child: CleanupPreviewResults(
        report: {
          for (final name in [
            'retained',
            'confirmationRequired',
            'unavailable',
          ])
            name: report[name],
        },
      ),
    );
  }

  Future<WidgetBuilder> _loadHistory(String path) async {
    final records = await widget.service.retainedCleanupRecords(path);
    final imageRecords = await widget.service.imageHistoryRecords(path);
    return (_) => SectionCard(
      title: '回收记录',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (records.isEmpty && imageRecords.isEmpty) const Text('没有已记录的回收结果'),
          for (final record in records)
            ListTile(
              title: Text(record.reference),
              subtitle: Text(
                '${formatDateTime(record.time)} · ${cleanupReasonLabel(record.outcome.reason)}',
              ),
            ),
          for (final record in imageRecords)
            ListTile(
              title: Text(
                '${record['reference'] ?? record['imageId'] ?? record['id'] ?? '镜像'}',
              ),
              subtitle: Text(
                '${record['time'] ?? ''} · ${record['result'] ?? record['status'] ?? ''}',
              ),
            ),
        ],
      ),
    );
  }

  Widget _resourceGroup(String key, String title, List<Widget> rows) =>
      ExpansionTile(
        key: ValueKey('${widget.path}:$key'),
        title: Text(title),
        initiallyExpanded: !widget.layout
            .resourceDisclosure('management-directory.resources')
            .contains(key),
        onExpansionChanged: (expanded) {
          final collapsed = widget.layout.resourceDisclosure(
            'management-directory.resources',
          );
          if (expanded) {
            collapsed.remove(key);
          } else {
            collapsed.add(key);
          }
          widget.layout.setResourceDisclosure(
            'management-directory.resources',
            collapsed,
          );
        },
        children: rows,
      );
}

class _ReadFailure extends StatelessWidget {
  const _ReadFailure({
    required this.message,
    required this.error,
    required this.onRetry,
  });
  final String message;
  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          Text(message),
          SelectableText('$error'),
          OutlinedButton(onPressed: onRetry, child: const Text('重试')),
        ],
      ),
    ),
  );
}

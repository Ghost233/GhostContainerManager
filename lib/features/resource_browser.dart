import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/resource_protection.dart';
import '../ui/components.dart';
import '../ui/desktop_layout.dart';
import 'projects/directory_cleanup_preview_dialog.dart' show cleanupReasonLabel;

class ResourceRow {
  const ResourceRow({
    required this.id,
    required this.name,
    required this.type,
    required this.protection,
    this.searchTerms = const [],
    this.subtitle,
    this.trailing,
  });
  final String id, name, type;
  final ResourceProtection protection;
  final Iterable<String> searchTerms;
  final Widget? subtitle, trailing;
}

class ResourceBrowser extends StatefulWidget {
  const ResourceBrowser({
    super.key,
    required this.page,
    required this.rows,
    required this.detail,
    required this.empty,
    this.raw,
    this.layout,
  });
  final String page;
  final List<ResourceRow> rows;
  final Widget empty;
  final Widget Function(ResourceRow, VoidCallback) detail;
  final List<ResourceRow>? raw;
  final DesktopLayout? layout;

  @override
  State<ResourceBrowser> createState() => _ResourceBrowserState();
}

class _ResourceBrowserState extends State<ResourceBrowser> {
  static const _unassociated = '';
  static const _ownershipUnknown = '\x01';
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _collapsed = <String>{};
  String _query = '';
  String? _directory, _type, _selected;
  bool _raw = false;

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final layout = widget.layout;
    return layout == null
        ? _body(context)
        : ListenableBuilder(
            listenable: layout,
            builder: (context, _) => _body(context),
          );
  }

  Widget _body(BuildContext context) {
    final source = _raw ? widget.raw ?? widget.rows : widget.rows;
    final directories = {
      for (final row in source) ...row.protection.directories,
    };
    final types = {for (final row in source) row.type};
    final visible = source.where((row) {
      final protection = row.protection;
      final matches = [
        row.name,
        row.id,
        ...row.searchTerms,
        ...protection.directories,
      ].any((term) => term.toLowerCase().contains(_query));
      final directoryMatches = switch (_directory) {
        null => true,
        _unassociated =>
          protection.directoryKnown && protection.directories.isEmpty,
        _ownershipUnknown => !protection.directoryKnown,
        final directory => protection.directories.contains(directory),
      };
      return matches &&
          directoryMatches &&
          (_type == null || _type == row.type);
    }).toList();
    final selected = visible.where((row) => row.id == _selected).firstOrNull;
    final hiddenIssues =
        source.where((row) => row.protection.incomplete).length -
        visible.where((row) => row.protection.incomplete).length;
    final filtering = _query.isNotEmpty || _type != null || _directory != null;
    final collapsed =
        widget.layout?.resourceDisclosure(widget.page) ?? _collapsed;
    void closeDetail() => setState(() => _selected = null);
    final list = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _search,
                focusNode: _searchFocus,
                decoration: InputDecoration(
                  labelText: '搜索${widget.page}',
                  prefixIcon: const Icon(Icons.search),
                  isDense: true,
                  border: const OutlineInputBorder(),
                ),
                onChanged: (value) => setState(() {
                  _query = value.toLowerCase().trim();
                  _selected = null;
                }),
              ),
              Wrap(
                spacing: 8,
                children: [
                  _filter('目录', _directory, {
                    '未关联': _unassociated,
                    if (source.any((row) => !row.protection.directoryKnown))
                      '归属待核实': _ownershipUnknown,
                    for (final path in directories) path: path,
                  }, (value) => _directory = value),
                  _filter('类型', _type, {
                    for (final type in types) type: type,
                  }, (value) => _type = value),
                  TextButton(
                    onPressed: () => setState(() {
                      _raw = !_raw;
                      _selected = null;
                    }),
                    child: Text(_raw ? '保护分组' : '原始视图'),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (hiddenIssues > 0)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Text('筛选范围外有 $hiddenIssues 项待核实'),
          ),
        Expanded(
          child: visible.isEmpty
              ? (widget.rows.isEmpty && !filtering
                    ? widget.empty
                    : const Center(child: Text('没有匹配的资源')))
              : ListView(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                  children: [
                    if (_raw)
                      for (final row in visible) _tile(row, selected)
                    else
                      for (final group in ResourceProtectionGroup.values)
                        if (visible
                                .where((row) => row.protection.group == group)
                                .toList()
                            case final rows when rows.isNotEmpty) ...[
                          ListTile(
                            dense: true,
                            minTileHeight: 40,
                            leading: Icon(
                              !collapsed.contains(group.name) || filtering
                                  ? Icons.expand_more
                                  : Icons.chevron_right,
                            ),
                            title: Text(group.label),
                            subtitle:
                                rows.any((row) => row.protection.incomplete)
                                ? Text(
                                    '${rows.length} 项 · ${rows.where((row) => row.protection.incomplete).length} 项待核实',
                                  )
                                : Text('${rows.length} 项'),
                            onTap: filtering
                                ? null
                                : () => setState(() {
                                    if (!collapsed.remove(group.name)) {
                                      collapsed.add(group.name);
                                    }
                                    widget.layout?.setResourceDisclosure(
                                      widget.page,
                                      collapsed,
                                    );
                                  }),
                          ),
                          if (!collapsed.contains(group.name) || filtering)
                            for (final row in rows) _tile(row, selected),
                        ],
                  ],
                ),
        ),
      ],
    );
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): () {
          if (_searchFocus.context == null) {
            closeDetail();
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _searchFocus.requestFocus();
            });
          } else {
            _searchFocus.requestFocus();
          }
        },
      },
      child: Focus(
        autofocus: true,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final detail = selected == null
                ? const Center(child: Text('选择资源以查看详情'))
                : KeyedSubtree(
                    key: ValueKey(selected.id),
                    child: widget.detail(selected, closeDetail),
                  );
            if (constraints.maxWidth < 820) {
              return selected == null ? list : detail;
            }
            final width = widget.layout?.listWidth(widget.page) ?? 340;
            return Row(
              children: [
                SizedBox(
                  width: width.clamp(280, constraints.maxWidth - 320),
                  child: list,
                ),
                if (widget.layout case final layout?)
                  PaneDivider(
                    label: '调整${widget.page}列表宽度',
                    onResize: (delta) {
                      final current = width.clamp(
                        280,
                        constraints.maxWidth - 320,
                      );
                      layout.setListWidth(widget.page, current + delta);
                    },
                  )
                else
                  const VerticalDivider(width: 1),
                Expanded(child: detail),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _filter(
    String label,
    String? selected,
    Map<String, String> options,
    ValueChanged<String?> choose,
  ) => PopupMenuButton<String>(
    tooltip: '按$label筛选',
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
      child: Text(
        selected == null
            ? label
            : '$label · ${switch (selected) {
                _unassociated => '未关联',
                _ownershipUnknown => '归属待核实',
                _ => selected,
              }}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    ),
    onSelected: (value) => setState(() {
      choose(value == '\x00' ? null : value);
      _selected = null;
    }),
    itemBuilder: (_) => [
      const PopupMenuItem(value: '\x00', child: Text('全部')),
      for (final entry in options.entries)
        CheckedPopupMenuItem(
          value: entry.value,
          checked: entry.value == selected,
          child: Text(entry.key),
        ),
    ],
  );

  Widget _tile(ResourceRow row, ResourceRow? selected) => ListTile(
    key: ValueKey(row.id),
    selected: selected?.id == row.id,
    dense: true,
    minTileHeight: 44,
    title: Tooltip(
      message: row.name,
      child: Text(row.name, maxLines: 2, overflow: TextOverflow.ellipsis),
    ),
    subtitle:
        row.subtitle ??
        Text(row.protection.incomplete ? '${row.type} · 待核实' : row.type),
    trailing: row.trailing,
    onTap: () => setState(() => _selected = row.id),
  );
}

class ResourceProtectionDetail extends StatelessWidget {
  const ResourceProtectionDetail({super.key, required this.row});
  final ResourceRow row;

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(16),
    children: [
      SectionCard(
        title: '保护原因',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(row.protection.group.label),
            if (row.protection.reasons.isEmpty) const Text('当前没有可核实的保护原因'),
            for (final reason in row.protection.reasons)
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
            if (!row.protection.directoryKnown)
              const Text('目录归属待核实')
            else if (row.protection.directories.isEmpty)
              const Text('未关联'),
            for (final path in row.protection.directories)
              CopyValue(value: path),
          ],
        ),
      ),
      const SizedBox(height: 12),
      SectionCard(
        title: '引用',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (row.protection.references.isEmpty) const Text('未发现引用'),
            for (final reference in row.protection.references)
              CopyValue(value: reference),
          ],
        ),
      ),
    ],
  );
}

class ResourceDetailTabs extends StatelessWidget {
  const ResourceDetailTabs({
    super.key,
    required this.onBack,
    required this.backLabel,
    required this.tabs,
  });
  final VoidCallback onBack;
  final String backLabel;
  final Map<String, Widget> tabs;

  @override
  Widget build(BuildContext context) => DefaultTabController(
    length: tabs.length,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: onBack,
            icon: const Icon(Icons.arrow_back, size: 18),
            label: Text(backLabel),
          ),
        ),
        TabBar(
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          tabs: [for (final title in tabs.keys) Tab(child: Text(title))],
        ),
        Expanded(child: TabBarView(children: tabs.values.toList())),
      ],
    ),
  );
}

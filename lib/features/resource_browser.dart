import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/resource_protection.dart';
import '../ui/colors.dart';
import '../ui/components.dart';
import '../ui/desktop_layout.dart';
import 'projects/directory_cleanup_preview_dialog.dart' show cleanupReasonLabel;

/// Shared responsive breakpoint (px) switching between single-pane and
/// side-by-side list + detail across all resource pages.
const double kWideDetailBreakpoint = 720;

const List<ResourceProtectionGroup> _groupOrder = [
  ResourceProtectionGroup.builtin,
  ResourceProtectionGroup.inUse,
  ResourceProtectionGroup.retained,
  ResourceProtectionGroup.pending,
  ResourceProtectionGroup.reclaimable,
];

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
  final _collapsed = <String>{ResourceProtectionGroup.builtin.name};
  final _expandedOverrides = <String>{};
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
    final savedCollapsed = widget.layout?.resourceDisclosure(widget.page);
    bool isGroupCollapsed(ResourceProtectionGroup group) {
      if (savedCollapsed == null) return _collapsed.contains(group.name);
      if (savedCollapsed.contains(group.name)) return true;
      return group == ResourceProtectionGroup.builtin &&
          savedCollapsed.isEmpty &&
          !_expandedOverrides.contains(group.name);
    }

    void toggleGroup(ResourceProtectionGroup group) {
      setState(() {
        final currentlyCollapsed = isGroupCollapsed(group);
        if (savedCollapsed == null) {
          if (currentlyCollapsed) {
            _collapsed.remove(group.name);
          } else {
            _collapsed.add(group.name);
          }
          return;
        }
        final next = <String>{
          ...savedCollapsed,
          if (group != ResourceProtectionGroup.builtin &&
              savedCollapsed.isEmpty &&
              !_expandedOverrides.contains(
                ResourceProtectionGroup.builtin.name,
              ))
            ResourceProtectionGroup.builtin.name,
        };
        if (currentlyCollapsed) {
          next.remove(group.name);
          _expandedOverrides.add(group.name);
        } else {
          next.add(group.name);
          _expandedOverrides.remove(group.name);
        }
        widget.layout!.setResourceDisclosure(widget.page, next);
      });
    }

    final entries = <_BrowserListEntry>[];
    if (_raw) {
      for (final row in visible) {
        entries.add(_ResourceItemEntry(row));
      }
    } else {
      for (final group in _groupOrder) {
        final rows = visible
            .where((row) => row.protection.group == group)
            .toList();
        if (rows.isEmpty) continue;
        final collapsedGroup = !filtering && isGroupCollapsed(group);
        entries.add(
          _GroupHeaderEntry(
            group: group,
            count: rows.length,
            incompleteCount: rows
                .where((row) => row.protection.incomplete)
                .length,
            isCollapsed: collapsedGroup,
          ),
        );
        if (!collapsedGroup) {
          for (final row in rows) {
            entries.add(_ResourceItemEntry(row));
          }
        }
      }
    }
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
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                  itemCount: entries.length,
                  itemBuilder: (context, index) => switch (entries[index]) {
                    _GroupHeaderEntry(
                      :final group,
                      :final count,
                      :final incompleteCount,
                      :final isCollapsed,
                    ) =>
                      ListTile(
                        dense: true,
                        minTileHeight: 40,
                        leading: Icon(
                          isCollapsed ? Icons.chevron_right : Icons.expand_more,
                        ),
                        title: Text(group.label),
                        subtitle: incompleteCount > 0
                            ? Text('$count 项 · $incompleteCount 项待核实')
                            : Text('$count 项'),
                        onTap: filtering ? null : () => toggleGroup(group),
                      ),
                    _ResourceItemEntry(:final row) => _tile(
                      context,
                      row,
                      selected,
                    ),
                  },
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
            final narrow = constraints.maxWidth < kWideDetailBreakpoint;
            final detail = selected == null
                ? const Center(child: Text('选择资源以查看详情'))
                : _ResourceBrowserScope(
                    isNarrow: narrow,
                    child: KeyedSubtree(
                      key: ValueKey(selected.id),
                      child: widget.detail(selected, closeDetail),
                    ),
                  );
            if (narrow) {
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

  Widget _tile(BuildContext context, ResourceRow row, ResourceRow? selected) {
    final isSelected = selected?.id == row.id;
    return DecoratedBox(
      key: ValueKey(row.id),
      decoration: isSelected
          ? BoxDecoration(
              border: Border(
                left: BorderSide(
                  color: Theme.of(context).colorScheme.primary,
                  width: 3,
                ),
              ),
            )
          : const BoxDecoration(),
      child: ListTile(
        selected: isSelected,
        selectedTileColor: GcmColors.selectedRowSurface(context),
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
      ),
    );
  }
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

class _ResourceBrowserScope extends InheritedWidget {
  const _ResourceBrowserScope({required this.isNarrow, required super.child});

  final bool isNarrow;

  static bool isNarrowOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_ResourceBrowserScope>()
          ?.isNarrow ??
      true;

  @override
  bool updateShouldNotify(_ResourceBrowserScope oldWidget) =>
      isNarrow != oldWidget.isNarrow;
}

sealed class _BrowserListEntry {
  const _BrowserListEntry();
}

final class _GroupHeaderEntry extends _BrowserListEntry {
  const _GroupHeaderEntry({
    required this.group,
    required this.count,
    required this.incompleteCount,
    required this.isCollapsed,
  });

  final ResourceProtectionGroup group;
  final int count;
  final int incompleteCount;
  final bool isCollapsed;
}

final class _ResourceItemEntry extends _BrowserListEntry {
  const _ResourceItemEntry(this.row);
  final ResourceRow row;
}

class ResourceDetailTabs extends StatelessWidget {
  const ResourceDetailTabs({
    super.key,
    required this.onBack,
    required this.backLabel,
    required this.tabs,
    this.showBack,
  });
  final VoidCallback onBack;
  final String backLabel;
  final Map<String, Widget> tabs;
  final bool? showBack;

  @override
  Widget build(BuildContext context) {
    final visibleBack = showBack ?? _ResourceBrowserScope.isNarrowOf(context);
    return DefaultTabController(
      length: tabs.length,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (visibleBack)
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
}

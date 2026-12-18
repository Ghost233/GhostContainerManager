import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/resource_protection.dart';
import '../ui/colors.dart';
import '../ui/components.dart';
import '../ui/desktop_layout.dart';
import '../ui/text.dart' as ui_text;
import 'projects/directory_cleanup_preview_dialog.dart' show cleanupReasonLabel;

/// Shared responsive breakpoint (px) switching between single-pane and
/// side-by-side list + detail across all resource pages.
const double kWideDetailBreakpoint = 720;

/// Formats a byte count for display, returning `'未知'` when [bytes] is null.
///
/// Non-null values delegate to `lib/ui/text.dart`'s `formatBytes` (`0 B`,
/// `KB`, `MB`, `GB`, `TB`).
String formatBytes(int? bytes) =>
    bytes == null ? '未知' : ui_text.formatBytes(bytes);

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
  late final _searchFocus = FocusNode(onKeyEvent: _handleSearchKeyEvent);
  final _detailFocus = FocusNode(canRequestFocus: false, skipTraversal: true);
  final _listScroll = ScrollController();
  final _collapsed = <String>{ResourceProtectionGroup.builtin.name};
  final _expandedOverrides = <String>{};
  List<ResourceRow> _selectableRows = const [];
  List<int> _selectableEntryIndices = const [];
  bool _narrowDetailOpen = false;
  String _query = '';
  String? _directory, _type, _selected;
  bool _raw = false;

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    _detailFocus.dispose();
    _listScroll.dispose();
    super.dispose();
  }

  KeyEventResult _handleSearchKeyEvent(FocusNode _, KeyEvent event) =>
      _handleArrowNavigation(event);

  KeyEventResult _handleArrowNavigation(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final composing = _search.value.composing;
    if (composing.isValid && !composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.arrowDown &&
        key != LogicalKeyboardKey.arrowUp) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isAltPressed ||
        keyboard.isControlPressed ||
        keyboard.isMetaPressed ||
        keyboard.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    if (_narrowDetailOpen || _detailFocus.hasFocus || _selectableRows.isEmpty) {
      return KeyEventResult.ignored;
    }
    final rows = _selectableRows;
    final currentIndex = rows.indexWhere((row) => row.id == _selected);
    final int nextIndex;
    if (currentIndex < 0) {
      nextIndex = key == LogicalKeyboardKey.arrowDown ? 0 : rows.length - 1;
    } else if (key == LogicalKeyboardKey.arrowDown) {
      nextIndex = (currentIndex + 1).clamp(0, rows.length - 1);
    } else {
      nextIndex = (currentIndex - 1).clamp(0, rows.length - 1);
    }
    final nextId = rows[nextIndex].id;
    if (nextId != _selected) {
      final entryIndex = _selectableEntryIndices[nextIndex];
      setState(() => _selected = nextId);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_listScroll.hasClients) return;
        const estimatedExtent = 56.0;
        final maxExtent = _listScroll.position.maxScrollExtent;
        if (nextIndex == 0) {
          _listScroll.jumpTo(0);
          return;
        }
        if (nextIndex == rows.length - 1) {
          _listScroll.jumpTo(maxExtent);
          return;
        }
        final top = entryIndex * estimatedExtent;
        final bottom = top + estimatedExtent;
        final viewport = _listScroll.position.viewportDimension;
        final offset = _listScroll.offset;
        if (top < offset) {
          _listScroll.jumpTo(top.clamp(0.0, maxExtent));
        } else if (bottom > offset + viewport) {
          _listScroll.jumpTo((bottom - viewport).clamp(0.0, maxExtent));
        }
      });
    }
    return KeyEventResult.handled;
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
    final selectableRows = <ResourceRow>[];
    final selectableIndices = <int>[];
    for (var i = 0; i < entries.length; i++) {
      if (entries[i] case _ResourceItemEntry(:final row)) {
        selectableRows.add(row);
        selectableIndices.add(i);
      }
    }
    _selectableRows = selectableRows;
    _selectableEntryIndices = selectableIndices;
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
                  controller: _listScroll,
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
        onKeyEvent: (_, event) => _handleArrowNavigation(event),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final narrow = constraints.maxWidth < kWideDetailBreakpoint;
            _narrowDetailOpen = narrow && selected != null;
            final detail = selected == null
                ? const Center(child: Text('选择资源以查看详情'))
                : Focus(
                    focusNode: _detailFocus,
                    canRequestFocus: false,
                    skipTraversal: true,
                    child: _ResourceBrowserScope(
                      isNarrow: narrow,
                      child: KeyedSubtree(
                        key: ValueKey(selected.id),
                        child: widget.detail(selected, closeDetail),
                      ),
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
                  child: FocusTraversalGroup(child: list),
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
                Expanded(child: FocusTraversalGroup(child: detail)),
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

/// Reusable two-column key/value row with selectable, optionally copyable and
/// monospaced value that stacks cleanly instead of overflowing.
class KeyValueRow extends StatelessWidget {
  const KeyValueRow({
    super.key,
    required this.label,
    required this.value,
    this.display,
    this.copyable = false,
    this.mono = false,
    this.selectable = true,
    this.labelWidth = 110,
    this.stacked,
    this.valueWidget,
    this.padding = const EdgeInsets.symmetric(vertical: 4),
    this.valueColor,
  });

  final String label;
  final String value;
  final String? display;
  final bool copyable;
  final bool mono;
  final bool selectable;
  final double labelWidth;
  final bool? stacked;
  final Widget? valueWidget;
  final EdgeInsetsGeometry padding;
  final Color? valueColor;

  Future<void> _copy(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(content: Text('已复制'), duration: Duration(seconds: 1)),
      );
  }

  Widget _buildValue(BuildContext context) {
    if (valueWidget != null) return valueWidget!;
    if (copyable && value.isNotEmpty && display != null) {
      return Tooltip(
        message: value,
        child: CopyValue(value: value, display: display),
      );
    }
    final theme = Theme.of(context);
    final baseStyle = mono
        ? ui_text.monoTextStyle(context)
        : theme.textTheme.bodyMedium;
    final style = valueColor == null
        ? baseStyle
        : baseStyle?.copyWith(color: valueColor);
    final shown = display ?? (value.isEmpty ? '—' : value);
    final text = selectable
        ? SelectableText(shown, style: style)
        : Text(shown, style: style, softWrap: true);
    if (!copyable || value.isEmpty) return text;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: text),
        const SizedBox(width: 4),
        Tooltip(
          message: '复制',
          child: InkWell(
            key: Key('copy-value-$value'),
            onTap: () => _copy(context),
            borderRadius: BorderRadius.circular(4),
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(
                Icons.copy,
                size: 14,
                color: GcmColors.textSecondary(context),
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final labelWidget = Text(
      label,
      style: theme.textTheme.bodySmall?.copyWith(
        color: GcmColors.textSecondary(context),
      ),
    );
    final valueChild = _buildValue(context);
    final useStacked =
        stacked ??
        (MediaQuery.textScalerOf(context).scale(1) >= 1.5 ||
            MediaQuery.sizeOf(context).width < labelWidth + 180);
    return Padding(
      padding: padding,
      child: useStacked
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [labelWidget, const SizedBox(height: 2), valueChild],
            )
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(width: labelWidth, child: labelWidget),
                const SizedBox(width: 8),
                Expanded(child: valueChild),
              ],
            ),
    );
  }
}

/// A single tab entry rendered by [DetailTabScaffold].
class DetailTab {
  const DetailTab({
    required this.label,
    required this.child,
    this.icon,
    this.badge,
  });

  final String label;
  final Widget child;
  final IconData? icon;
  final int? badge;
}

/// Unified OrbStack-style detail scaffold with a compact header, optional back
/// button, action controls, segmented [TabBar], and lazily-mounted indexed body.
class DetailTabScaffold extends StatefulWidget {
  const DetailTabScaffold({
    super.key,
    required this.title,
    required this.tabs,
    this.subtitle,
    this.leading,
    this.actions = const [],
    this.headerBottom,
    this.onBack,
    this.backLabel = '返回列表',
    this.showBack,
    this.initialIndex = 0,
    this.selectedIndex,
    this.onTabChanged,
    this.controller,
    this.keepAlive = true,
  });

  final String title;
  final String? subtitle;
  final Widget? leading;
  final List<Widget> actions;
  final Widget? headerBottom;
  final List<DetailTab> tabs;
  final VoidCallback? onBack;
  final String backLabel;
  final bool? showBack;
  final int initialIndex;
  final int? selectedIndex;
  final ValueChanged<int>? onTabChanged;
  final TabController? controller;
  final bool keepAlive;

  @override
  State<DetailTabScaffold> createState() => _DetailTabScaffoldState();
}

class _DetailTabScaffoldState extends State<DetailTabScaffold>
    with TickerProviderStateMixin {
  TabController? _ownedController;
  late int _index;
  final Set<int> _visited = {};

  TabController get _controller => widget.controller ?? _ownedController!;

  int _clamped(int candidate, int length) =>
      length == 0 ? 0 : candidate.clamp(0, length - 1);

  void _initController(int initial) {
    _ownedController?.removeListener(_handleControllerTick);
    _ownedController?.dispose();
    _ownedController = null;
    if (widget.controller case final external?) {
      _index = _clamped(external.index, widget.tabs.length);
      external.addListener(_handleControllerTick);
    } else if (widget.tabs.isNotEmpty) {
      _index = _clamped(initial, widget.tabs.length);
      _ownedController = TabController(
        length: widget.tabs.length,
        vsync: this,
        initialIndex: _index,
      )..addListener(_handleControllerTick);
    } else {
      _index = 0;
    }
    _visited
      ..clear()
      ..add(_index);
  }

  void _handleControllerTick() {
    if (widget.tabs.isEmpty) return;
    final next = _clamped(_controller.index, widget.tabs.length);
    if (next == _index) return;
    setState(() {
      _index = next;
      _visited.add(next);
    });
    widget.onTabChanged?.call(next);
  }

  void _selectIndex(int index) {
    final next = _clamped(index, widget.tabs.length);
    if (next != _index) {
      setState(() {
        _index = next;
        _visited.add(next);
      });
      widget.onTabChanged?.call(next);
    }
    if (widget.tabs.isNotEmpty && _controller.index != next) {
      _controller.animateTo(next);
    }
  }

  bool _labelsChanged(List<DetailTab> a, List<DetailTab> b) {
    if (a.length != b.length) return true;
    for (var i = 0; i < a.length; i++) {
      if (a[i].label != b[i].label) return true;
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    _initController(widget.selectedIndex ?? widget.initialIndex);
  }

  @override
  void didUpdateWidget(covariant DetailTabScaffold oldWidget) {
    super.didUpdateWidget(oldWidget);
    final controllerSwapped = oldWidget.controller != widget.controller;
    final labelsChanged = _labelsChanged(oldWidget.tabs, widget.tabs);
    if (controllerSwapped) {
      oldWidget.controller?.removeListener(_handleControllerTick);
    }
    if (controllerSwapped ||
        (widget.controller == null &&
            oldWidget.tabs.length != widget.tabs.length)) {
      final previousLabel = _index < oldWidget.tabs.length
          ? oldWidget.tabs[_index].label
          : null;
      var target = widget.selectedIndex ?? _index;
      if (widget.selectedIndex == null && previousLabel != null) {
        final matched = widget.tabs.indexWhere(
          (tab) => tab.label == previousLabel,
        );
        target = matched >= 0 ? matched : widget.initialIndex;
      }
      _initController(target);
      return;
    }
    if (labelsChanged) {
      _visited
        ..clear()
        ..add(_index);
    }
    if (widget.selectedIndex case final requested?
        when requested != oldWidget.selectedIndex && requested != _index) {
      final next = _clamped(requested, widget.tabs.length);
      _index = next;
      _visited.add(next);
      if (widget.tabs.isNotEmpty && _controller.index != next) {
        _controller.animateTo(next);
      }
    }
  }

  @override
  void dispose() {
    widget.controller?.removeListener(_handleControllerTick);
    _ownedController?.removeListener(_handleControllerTick);
    _ownedController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    final visibleBack =
        widget.onBack != null &&
        (widget.showBack ?? _ResourceBrowserScope.isNarrowOf(context));
    final tabHeight = MediaQuery.textScalerOf(context).scale(14) * 1.45 + 12;

    Widget buildTitleBlock() => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.subtitle case final subtitle?) ...[
          Text(
            subtitle,
            style: theme.textTheme.bodySmall?.copyWith(
              color: GcmColors.textSecondary(context),
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 2),
        ],
        Tooltip(
          message: widget.title,
          child: SelectableText(
            widget.title,
            style: theme.textTheme.titleMedium,
            maxLines: 2,
          ),
        ),
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final stackActions =
                  constraints.maxWidth < 500 || textScale >= 1.5;
              final actionWrap = Wrap(
                spacing: 6,
                runSpacing: 4,
                alignment: stackActions
                    ? WrapAlignment.start
                    : WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: widget.actions,
              );
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (visibleBack)
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton.icon(
                        onPressed: widget.onBack,
                        icon: const Icon(Icons.arrow_back, size: 18),
                        label: Text(widget.backLabel),
                      ),
                    ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      if (widget.leading case final leading?) ...[
                        leading,
                        const SizedBox(width: 8),
                      ],
                      Expanded(child: buildTitleBlock()),
                      if (!stackActions && widget.actions.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: constraints.maxWidth * 0.55,
                          ),
                          child: actionWrap,
                        ),
                      ],
                    ],
                  ),
                  if (stackActions && widget.actions.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    actionWrap,
                  ],
                  if (widget.headerBottom case final extra?) ...[
                    const SizedBox(height: 8),
                    extra,
                  ],
                ],
              );
            },
          ),
        ),
        if (widget.tabs.length > 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Material(
                color: theme.colorScheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(8),
                child: TabBar(
                  controller: _controller,
                  isScrollable: true,
                  tabAlignment: TabAlignment.start,
                  labelPadding: const EdgeInsets.symmetric(horizontal: 11),
                  dividerHeight: 0,
                  padding: const EdgeInsets.all(2),
                  indicatorSize: TabBarIndicatorSize.tab,
                  indicator: BoxDecoration(
                    color: theme.colorScheme.primary,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  labelStyle: theme.textTheme.bodyMedium,
                  labelColor: theme.colorScheme.onPrimary,
                  unselectedLabelColor: theme.colorScheme.onSurfaceVariant,
                  onTap: _selectIndex,
                  tabs: [
                    for (final tab in widget.tabs)
                      Tab(
                        height: tabHeight,
                        child: tab.icon == null && (tab.badge ?? 0) == 0
                            ? Text(tab.label)
                            : Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (tab.icon case final icon?) ...[
                                    Icon(icon, size: 15),
                                    const SizedBox(width: 4),
                                  ],
                                  Text(tab.label),
                                  if (tab.badge case final count?
                                      when count > 0) ...[
                                    const SizedBox(width: 4),
                                    CountBadge(count: count),
                                  ],
                                ],
                              ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        const Divider(height: 1),
        Expanded(
          child: widget.tabs.isEmpty
              ? const SizedBox.shrink()
              : widget.keepAlive
              ? IndexedStack(
                  index: _index,
                  children: [
                    for (var i = 0; i < widget.tabs.length; i++)
                      _visited.contains(i)
                          ? TickerMode(
                              enabled: i == _index,
                              child: widget.tabs[i].child,
                            )
                          : const SizedBox.shrink(),
                  ],
                )
              : widget.tabs[_index].child,
        ),
      ],
    );
  }
}

/// 轻量级快速跳转面板（`Cmd+K`）：支持键盘上下选择、回车跳转与 Esc 关闭，
/// 检索所有导航页、已登记管理目录与运行中容器（目录与容器在打开时惰性拉取）。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/container_models.dart';
import '../ui/colors.dart';
import '../ui/components.dart';
import '../ui/text.dart';

/// 快速跳转面板的静态页面条目。
class QuickJumpPageEntry {
  const QuickJumpPageEntry({
    required this.id,
    required this.label,
    required this.icon,
    this.keywords = const <String>[],
  });

  final String id;
  final String label;
  final IconData icon;
  final List<String> keywords;
}

/// 快速跳转面板的选中目标。
sealed class QuickJumpTarget {
  const QuickJumpTarget();
}

final class QuickJumpRouteTarget extends QuickJumpTarget {
  const QuickJumpRouteTarget(this.routeId);

  final String routeId;
}

final class QuickJumpDirectoryTarget extends QuickJumpTarget {
  const QuickJumpDirectoryTarget(this.path);

  final String path;
}

final class QuickJumpContainerTarget extends QuickJumpTarget {
  const QuickJumpContainerTarget(this.id);

  final String id;
}

/// 打开快速跳转对话框并返回选中目标；取消时返回 `null`。
Future<QuickJumpTarget?> showQuickJumpPalette(
  BuildContext context, {
  required List<QuickJumpPageEntry> pages,
  String? currentPageId,
  List<ContainerSnapshotInfo> initialContainers =
      const <ContainerSnapshotInfo>[],
  Future<List<String>> Function()? loadDirectories,
  Future<List<ContainerSnapshotInfo>> Function()? loadContainers,
}) {
  return showDialog<QuickJumpTarget>(
    context: context,
    barrierDismissible: true,
    builder: (context) => QuickJumpPalette(
      pages: pages,
      currentPageId: currentPageId,
      initialContainers: initialContainers,
      loadDirectories: loadDirectories,
      loadContainers: loadContainers,
    ),
  );
}

class QuickJumpPalette extends StatefulWidget {
  const QuickJumpPalette({
    super.key,
    required this.pages,
    this.currentPageId,
    this.initialContainers = const <ContainerSnapshotInfo>[],
    this.loadDirectories,
    this.loadContainers,
  });

  final List<QuickJumpPageEntry> pages;
  final String? currentPageId;
  final List<ContainerSnapshotInfo> initialContainers;
  final Future<List<String>> Function()? loadDirectories;
  final Future<List<ContainerSnapshotInfo>> Function()? loadContainers;

  @override
  State<QuickJumpPalette> createState() => _QuickJumpPaletteState();
}

class _QuickJumpPaletteState extends State<QuickJumpPalette> {
  final _controller = TextEditingController();
  final _scrollController = ScrollController();
  late final _focusNode = FocusNode(onKeyEvent: _handleKeyEvent);

  String _query = '';
  int _activeIndex = 0;
  bool _closed = false;

  List<String> _directories = const <String>[];
  bool _loadingDirectories = false;
  bool _directoriesFailed = false;

  late List<ContainerSnapshotInfo> _containers = _onlyRunning(
    widget.initialContainers,
  );
  bool _loadingContainers = false;
  bool _containersFailed = false;

  List<_PaletteItem> _items = const <_PaletteItem>[];
  List<_PaletteRow> _rows = const <_PaletteRow>[];
  List<int> _itemRowIndices = const <int>[];

  static List<ContainerSnapshotInfo> _onlyRunning(
    Iterable<ContainerSnapshotInfo> source,
  ) {
    final running = source
        .where((container) => container.state == ContainerState.running)
        .toList();
    running.sort((a, b) => a.id.compareTo(b.id));
    return List<ContainerSnapshotInfo>.unmodifiable(running);
  }

  @override
  void initState() {
    super.initState();
    _rebuildEntries(resetSelection: true);
    if (widget.loadDirectories case final load?) {
      _loadingDirectories = true;
      unawaited(_fetchDirectories(load));
    }
    if (widget.loadContainers case final load?) {
      _loadingContainers = true;
      unawaited(_fetchContainers(load));
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    _scrollController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _fetchDirectories(Future<List<String>> Function() load) async {
    try {
      final paths = await load();
      if (!mounted) return;
      final sorted = paths.toSet().toList()..sort();
      setState(() {
        _directories = List<String>.unmodifiable(sorted);
        _loadingDirectories = false;
        _directoriesFailed = false;
        _rebuildEntries(resetSelection: false);
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loadingDirectories = false;
        _directoriesFailed = true;
      });
    }
  }

  Future<void> _fetchContainers(
    Future<List<ContainerSnapshotInfo>> Function() load,
  ) async {
    try {
      final list = await load();
      if (!mounted) return;
      setState(() {
        _containers = _onlyRunning(list);
        _loadingContainers = false;
        _containersFailed = false;
        _rebuildEntries(resetSelection: false);
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loadingContainers = false;
        _containersFailed = true;
      });
    }
  }

  static bool _matches(List<String> terms, List<String> fields) {
    if (terms.isEmpty) return true;
    final lower = fields.map((field) => field.toLowerCase()).toList();
    for (final term in terms) {
      if (!lower.any((field) => field.contains(term))) return false;
    }
    return true;
  }

  static bool _startsWith(List<String> terms, List<String> fields) {
    if (terms.isEmpty) return false;
    final first = terms.first;
    return fields.any((field) => field.toLowerCase().startsWith(first));
  }

  static String _directoryTitle(String path) {
    final trimmed = path.endsWith('/') && path.length > 1
        ? path.substring(0, path.length - 1)
        : path;
    final slash = trimmed.lastIndexOf('/');
    if (slash < 0 || slash == trimmed.length - 1) return trimmed;
    return trimmed.substring(slash + 1);
  }

  void _rebuildEntries({required bool resetSelection}) {
    final terms = _query
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((term) => term.isNotEmpty)
        .toList();

    List<T> rank<T>(List<T> source, List<String> Function(T) fieldsOf) {
      final matched = <T>[];
      for (final entry in source) {
        if (_matches(terms, fieldsOf(entry))) matched.add(entry);
      }
      if (terms.isNotEmpty && matched.length > 1) {
        matched.sort((a, b) {
          final aPrefix = _startsWith(terms, fieldsOf(a)) ? 0 : 1;
          final bPrefix = _startsWith(terms, fieldsOf(b)) ? 0 : 1;
          return aPrefix.compareTo(bPrefix);
        });
      }
      return matched;
    }

    final matchedPages = rank(
      widget.pages,
      (page) => <String>[page.label, page.id, ...page.keywords],
    );
    final matchedContainers = rank(
      _containers,
      (container) => <String>[
        container.id,
        container.image,
        ?container.dockerId,
        ...container.labels.values,
      ],
    );
    final matchedDirectories = rank(
      _directories,
      (path) => <String>[_directoryTitle(path), path],
    );

    final items = <_PaletteItem>[];
    final rows = <_PaletteRow>[];
    final itemRowIndices = <int>[];

    void addGroup(String title, List<_PaletteItem> groupItems) {
      if (groupItems.isEmpty) return;
      rows.add(_PaletteHeaderRow(title));
      for (final item in groupItems) {
        itemRowIndices.add(rows.length);
        rows.add(_PaletteItemRow(items.length, item));
        items.add(item);
      }
    }

    addGroup('页面', [
      for (final page in matchedPages)
        _PaletteItem(
          key: Key('quick-jump-item-route-${page.id}'),
          title: page.label,
          trailing: page.id == widget.currentPageId ? '当前' : null,
          icon: page.icon,
          target: QuickJumpRouteTarget(page.id),
        ),
    ]);
    addGroup('运行中容器', [
      for (final container in matchedContainers)
        _PaletteItem(
          key: Key('quick-jump-item-container-${container.id}'),
          title: container.id,
          subtitle: container.image.isEmpty ? null : container.image,
          monoSubtitle: true,
          stateDot: 'running',
          target: QuickJumpContainerTarget(container.id),
        ),
    ]);
    addGroup('管理目录', [
      for (final path in matchedDirectories)
        _PaletteItem(
          key: Key('quick-jump-item-directory-$path'),
          title: _directoryTitle(path),
          subtitle: compactPathDisplay(path, peers: _directories),
          tooltip: path,
          monoSubtitle: true,
          icon: Icons.folder_outlined,
          target: QuickJumpDirectoryTarget(path),
        ),
    ]);

    _items = items;
    _rows = rows;
    _itemRowIndices = itemRowIndices;
    if (items.isEmpty) {
      _activeIndex = 0;
    } else if (resetSelection) {
      _activeIndex = 0;
    } else {
      _activeIndex = _activeIndex.clamp(0, items.length - 1);
    }
  }

  void _dismiss() {
    if (_closed || !mounted) return;
    _closed = true;
    Navigator.of(context).pop();
  }

  void _submit(QuickJumpTarget target) {
    if (_closed || !mounted) return;
    _closed = true;
    Navigator.of(context).pop(target);
  }

  void _moveSelection(int delta) {
    if (_items.isEmpty) return;
    final next = (_activeIndex + delta + _items.length) % _items.length;
    setState(() => _activeIndex = next);
    _scrollToActive();
  }

  void _scrollToActive() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients || _items.isEmpty) return;
      final rowIndex = _itemRowIndices[_activeIndex];
      final maxExtent = _scrollController.position.maxScrollExtent;
      if (_activeIndex == 0) {
        _scrollController.jumpTo(0);
        return;
      }
      if (_activeIndex == _items.length - 1) {
        _scrollController.jumpTo(maxExtent);
        return;
      }
      var top = 0.0;
      for (var i = 0; i < rowIndex; i++) {
        top += switch (_rows[i]) {
          _PaletteHeaderRow() => 26.0,
          _PaletteItemRow(:final item) => item.subtitle == null ? 38.0 : 50.0,
        };
      }
      final extent = _items[_activeIndex].subtitle == null ? 38.0 : 50.0;
      final bottom = top + extent;
      final viewport = _scrollController.position.viewportDimension;
      final offset = _scrollController.offset;
      if (top < offset) {
        _scrollController.jumpTo(top.clamp(0.0, maxExtent));
      } else if (bottom > offset + viewport) {
        _scrollController.jumpTo((bottom - viewport).clamp(0.0, maxExtent));
      }
    });
  }

  KeyEventResult _handleKeyEvent(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final composing = _controller.value.composing;
    if (composing.isValid && !composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      _dismiss();
      return KeyEventResult.handled;
    }
    final keyboard = HardwareKeyboard.instance;
    if (key == LogicalKeyboardKey.keyK && keyboard.isMetaPressed) {
      _dismiss();
      return KeyEventResult.handled;
    }
    if (keyboard.isAltPressed ||
        keyboard.isControlPressed ||
        keyboard.isMetaPressed ||
        keyboard.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      _moveSelection(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _moveSelection(-1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      if (_items.isNotEmpty) _submit(_items[_activeIndex].target);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String? _statusMessage() {
    if (_loadingDirectories || _loadingContainers) {
      return '正在加载目录与运行中容器…';
    }
    if (_directoriesFailed && _containersFailed) {
      return '目录与运行中容器未能加载，仅显示页面';
    }
    if (_directoriesFailed) return '部分管理目录未能加载';
    if (_containersFailed) return '运行中容器刷新失败';
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final size = MediaQuery.sizeOf(context);
    final maxWidth = math.min(520.0, math.max(260.0, size.width - 32.0));
    final maxHeight = math.min(460.0, math.max(220.0, size.height - 48.0));
    final status = _statusMessage();
    final hasFooter = status != null || maxWidth >= 320;

    return Dialog(
      key: const Key('quick-jump-dialog'),
      alignment: size.height >= 580
          ? const Alignment(0, -0.35)
          : Alignment.center,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
              child: TextField(
                key: const Key('quick-jump-input'),
                controller: _controller,
                focusNode: _focusNode,
                autofocus: true,
                textInputAction: TextInputAction.go,
                decoration: InputDecoration(
                  hintText: '跳转到页面、管理目录或运行中容器…',
                  prefixIcon: const Icon(Icons.search, size: 16),
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 8,
                  ),
                  suffixIcon: _query.isEmpty
                      ? null
                      : Focus(
                          canRequestFocus: false,
                          descendantsAreFocusable: false,
                          skipTraversal: true,
                          child: IconButton(
                            tooltip: '清除',
                            icon: const Icon(Icons.close, size: 15),
                            onPressed: () {
                              _controller.clear();
                              setState(() {
                                _query = '';
                                _rebuildEntries(resetSelection: true);
                              });
                              _focusNode.requestFocus();
                            },
                          ),
                        ),
                ),
                onChanged: (value) => setState(() {
                  _query = value;
                  _rebuildEntries(resetSelection: true);
                }),
                onSubmitted: (_) {
                  if (_items.isNotEmpty) _submit(_items[_activeIndex].target);
                },
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: _items.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 28,
                      ),
                      child: Text(
                        _loadingDirectories || _loadingContainers
                            ? '正在搜索…'
                            : '没有匹配的跳转项',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: GcmColors.textSecondary(context),
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _scrollController,
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 6,
                      ),
                      itemCount: _rows.length,
                      itemBuilder: (context, index) => switch (_rows[index]) {
                        _PaletteHeaderRow(:final title) => Padding(
                          padding: const EdgeInsets.fromLTRB(10, 8, 10, 3),
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: GcmColors.textSecondary(context),
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0.4,
                            ),
                          ),
                        ),
                        _PaletteItemRow(:final itemIndex, :final item) =>
                          _PaletteTile(
                            item: item,
                            selected: itemIndex == _activeIndex,
                            onHover: () {
                              if (_activeIndex != itemIndex) {
                                setState(() => _activeIndex = itemIndex);
                              }
                            },
                            onTap: () => _submit(item.target),
                          ),
                      },
                    ),
            ),
            if (hasFooter) ...[
              const Divider(height: 1),
              Container(
                color: GcmColors.surfaceSidebar(context),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                child: Wrap(
                  spacing: 12,
                  runSpacing: 4,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (maxWidth >= 320)
                      Text(
                        '↑↓ 选择 · ↵ 跳转 · Esc 关闭',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: GcmColors.textSecondary(context),
                        ),
                      ),
                    if (status != null)
                      Text(
                        status,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: (_directoriesFailed || _containersFailed)
                              ? scheme.error
                              : GcmColors.textSecondary(context),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PaletteTile extends StatelessWidget {
  const _PaletteTile({
    required this.item,
    required this.selected,
    required this.onHover,
    required this.onTap,
  });

  final _PaletteItem item;
  final bool selected;
  final VoidCallback onHover;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final leading = item.stateDot != null
        ? SizedBox(
            width: 18,
            child: Center(child: StateDot(state: item.stateDot!, size: 8)),
          )
        : Icon(
            item.icon ?? Icons.arrow_forward,
            size: 16,
            color: selected ? scheme.primary : scheme.onSurfaceVariant,
          );
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      child: Row(
        children: [
          leading,
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: scheme.onSurface,
                  ),
                ),
                if (item.subtitle case final subtitle?)
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        (item.monoSubtitle
                                ? monoTextStyle(context)
                                : theme.textTheme.bodySmall)
                            ?.copyWith(color: GcmColors.textSecondary(context)),
                  ),
              ],
            ),
          ),
          if (item.trailing case final trailing?) ...[
            const SizedBox(width: 8),
            Text(
              trailing,
              style: theme.textTheme.labelSmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
          ],
        ],
      ),
    );
    final tile = Semantics(
      selected: selected,
      button: true,
      child: Material(
        key: item.key,
        type: selected ? MaterialType.canvas : MaterialType.transparency,
        color: selected ? GcmColors.sidebarSelectedSurface(context) : null,
        borderRadius: BorderRadius.circular(7),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onHover: (hovered) {
            if (hovered) onHover();
          },
          canRequestFocus: false,
          child: content,
        ),
      ),
    );
    if (item.tooltip case final tooltip?) {
      return Tooltip(message: tooltip, child: tile);
    }
    return tile;
  }
}

sealed class _PaletteRow {
  const _PaletteRow();
}

final class _PaletteHeaderRow extends _PaletteRow {
  const _PaletteHeaderRow(this.title);
  final String title;
}

final class _PaletteItemRow extends _PaletteRow {
  const _PaletteItemRow(this.itemIndex, this.item);
  final int itemIndex;
  final _PaletteItem item;
}

class _PaletteItem {
  const _PaletteItem({
    required this.key,
    required this.title,
    required this.target,
    this.subtitle,
    this.tooltip,
    this.trailing,
    this.monoSubtitle = false,
    this.icon,
    this.stateDot,
  });

  final Key key;
  final String title;
  final QuickJumpTarget target;
  final String? subtitle;
  final String? tooltip;
  final String? trailing;
  final bool monoSubtitle;
  final IconData? icon;
  final String? stateDot;
}

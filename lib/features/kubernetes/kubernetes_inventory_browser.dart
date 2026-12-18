import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/container_models.dart';
import '../../services/kubernetes_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/desktop_layout.dart';
import '../../ui/text.dart' hide formatBytes;
import '../resource_browser.dart';
import 'kubernetes_inventory_container.dart';
import 'kubernetes_resource_detail.dart';

enum _ResourceView {
  tree,
  pods,
  services,
  all,
  containers,
  configMaps,
  secrets,
  persistentVolumeClaims,
  ingresses,
  statefulSets,
  daemonSets,
  cronJobs,
  horizontalPodAutoscalers;

  String get label => switch (this) {
    tree => '分层浏览',
    pods => 'Pods',
    services => 'Services',
    statefulSets => 'StatefulSet',
    daemonSets => 'DaemonSet',
    cronJobs => 'CronJob',
    configMaps => 'ConfigMap',
    secrets => 'Secret',
    persistentVolumeClaims => 'PersistentVolumeClaim',
    ingresses => 'Ingress',
    horizontalPodAutoscalers => 'HorizontalPodAutoscaler',
    all => '全部资源',
    containers => '原始容器',
  };

  KubernetesKind? get singleKind => switch (this) {
    pods => KubernetesKind.pod,
    services => KubernetesKind.service,
    statefulSets => KubernetesKind.statefulSet,
    daemonSets => KubernetesKind.daemonSet,
    cronJobs => KubernetesKind.cronJob,
    configMaps => KubernetesKind.configMap,
    secrets => KubernetesKind.secret,
    persistentVolumeClaims => KubernetesKind.persistentVolumeClaim,
    ingresses => KubernetesKind.ingress,
    horizontalPodAutoscalers => KubernetesKind.horizontalPodAutoscaler,
    tree || all || containers => null,
  };

  bool get isExtendedKind => _extendedKindViews.contains(this);
}

const _primaryViews = <_ResourceView>[
  _ResourceView.tree,
  _ResourceView.pods,
  _ResourceView.services,
  _ResourceView.all,
  _ResourceView.containers,
];

const _extendedKindViews = <_ResourceView>[
  _ResourceView.configMaps,
  _ResourceView.secrets,
  _ResourceView.persistentVolumeClaims,
  _ResourceView.ingresses,
  _ResourceView.statefulSets,
  _ResourceView.daemonSets,
  _ResourceView.cronJobs,
  _ResourceView.horizontalPodAutoscalers,
];

/// Inventory grouped by the verified namespace identity with tabbed inspection.
class KubernetesInventoryBrowser extends StatefulWidget {
  const KubernetesInventoryBrowser({
    super.key,
    required this.namespaces,
    required this.resources,
    required this.pending,
    required this.errors,
    required this.selectedNamespace,
    required this.onSelectNamespace,
    this.layout,
    this.targetId,
    this.service,
    this.runtime = const [],
    this.runtimeError,
    this.onOpenTestRecord,
    this.onOpenContainer,
    this.onRefresh,
  });

  final List<KubernetesNamespace> namespaces;
  final Map<String, List<KubernetesResource>> resources;
  final Set<String> pending;
  final Map<String, String> errors;
  final KubernetesNamespace? selectedNamespace;
  final ValueChanged<KubernetesNamespace?> onSelectNamespace;
  final DesktopLayout? layout;
  final String? targetId;
  final KubernetesService? service;
  final List<ContainerSnapshotInfo> runtime;
  final String? runtimeError;
  final void Function(String workspace, String runId)? onOpenTestRecord;
  final void Function(String containerId)? onOpenContainer;
  final Future<void> Function()? onRefresh;

  @override
  State<KubernetesInventoryBrowser> createState() =>
      _KubernetesInventoryBrowserState();
}

typedef _InventoryRow = ({
  KubernetesNamespace? namespace,
  KubernetesResource? resource,
  KubernetesInventoryContainer? container,
  int depth,
  bool? expanded,
  int problems,
});

Object _identity(_InventoryRow row) =>
    (row.namespace?.uid, row.resource?.uid, row.container?.key);

class _ResourceBranch {
  _ResourceBranch(this.resource, this.containers);

  final KubernetesResource resource;
  final List<KubernetesInventoryContainer> containers;
  final children = <_ResourceBranch>[];

  late final int problems = _problemCount(
    children.fold(
      containers.where((entry) => entry.abnormal && !entry.historical).length,
      (count, child) => count + child.problems,
    ),
    _problem(resource),
  );
}

int _problemCount(int descendants, bool own) =>
    descendants == 0 && own ? 1 : descendants;

bool _problem(KubernetesResource item) =>
    !item.terminating &&
    (item.phase == 'Failed' ||
        item.phase == 'Unknown' ||
        item.phase == 'Running' && item.ready == false ||
        item.kind == KubernetesKind.deployment && item.ready == false ||
        item.phase != 'Succeeded' &&
            item.reason != null &&
            item.reason != 'ContainerCreating' &&
            item.reason != 'PodInitializing');

class _KubernetesInventoryBrowserState
    extends State<KubernetesInventoryBrowser> {
  _ResourceView _view = _ResourceView.tree;
  String _query = '';
  final Set<String> _disclosure = {};
  final Set<String> _collapsedSearchResults = {};
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  Object? _selected;
  bool _showNamespaceDetails = false;

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  String get _scope => widget.targetId ?? '';

  Set<String> get _savedDisclosure =>
      widget.layout?.kubernetesDisclosure(_scope) ?? _disclosure;

  bool _expanded(String key, {bool initially = true}) => _query.isEmpty
      ? initially != _savedDisclosure.contains(key)
      : !_collapsedSearchResults.contains(key);

  void _toggle(String key) {
    final states = _query.isEmpty
        ? {..._savedDisclosure}
        : _collapsedSearchResults;
    if (!states.add(key)) states.remove(key);
    if (_query.isNotEmpty) return;
    _disclosure
      ..clear()
      ..addAll(states);
    widget.layout?.setKubernetesDisclosure(_scope, states);
  }

  String _resourceKey(
    KubernetesNamespace namespace,
    KubernetesResource resource,
  ) => 'resource/${namespace.uid}/${resource.uid}';

  bool _visible(KubernetesResource resource) => switch (_view) {
    _ResourceView.tree =>
      resource.kind == KubernetesKind.deployment ||
          resource.kind == KubernetesKind.replicaSet ||
          resource.kind == KubernetesKind.job ||
          resource.kind == KubernetesKind.pod ||
          resource.kind == KubernetesKind.statefulSet ||
          resource.kind == KubernetesKind.daemonSet ||
          resource.kind == KubernetesKind.cronJob,
    _ResourceView.all => true,
    _ResourceView.containers => resource.kind == KubernetesKind.pod,
    final view => resource.kind == view.singleKind,
  };

  List<_ResourceBranch> _hierarchy(
    KubernetesNamespace namespace,
    List<KubernetesResource> resources,
    Map<String, List<ContainerSnapshotInfo>> runtimeByUid,
  ) {
    final nodes = <String, _ResourceBranch>{};
    for (final item in resources.where(_visible)) {
      nodes.putIfAbsent(
        item.uid,
        () => _ResourceBranch(
          item,
          item.kind != KubernetesKind.pod
              ? const []
              : podInventoryContainers(item, [
                  for (final instance in runtimeByUid[item.uid] ?? const [])
                    if (matchesKubernetesPod(instance, namespace, item))
                      instance,
                ]),
        ),
      );
    }
    if (_view != _ResourceView.tree) {
      return nodes.values.toList();
    }
    final parents = <String, String>{};
    final roots = <_ResourceBranch>[];
    for (final node in nodes.values) {
      final item = node.resource;
      final controller = item.owners
          .where((owner) => owner.controller)
          .singleOrNull;
      final candidate = nodes[controller?.uid]?.resource;
      final owner =
          controller != null &&
              candidate != null &&
              controller.apiVersion ==
                  candidate.kind.apiPath.split('/').skip(2).join('/') &&
              controller.name == candidate.name &&
              controller.kind == candidate.kind.label
          ? controller
          : null;
      var ancestor = owner?.uid;
      while (ancestor != null && ancestor != item.uid) {
        ancestor = parents[ancestor];
      }
      if (owner == null || ancestor != null) {
        roots.add(node);
      } else {
        parents[item.uid] = owner.uid;
        nodes[owner.uid]!.children.add(node);
      }
    }
    return roots;
  }

  List<_InventoryRow> _rows() {
    final rows = <_InventoryRow>[];
    final runtimeByUid = <String, List<ContainerSnapshotInfo>>{};
    final unmatched = <String, ContainerSnapshotInfo>{};
    for (final instance in widget.runtime.where(
      (item) => item.kubernetesManaged,
    )) {
      unmatched[instance.dockerId ?? instance.id] = instance;
      if (instance.labels['io.kubernetes.pod.uid'] case final uid?) {
        runtimeByUid.putIfAbsent(uid, () => []).add(instance);
      }
    }
    bool matches(String value) => value.toLowerCase().contains(_query);
    bool containerMatches(KubernetesInventoryContainer item) =>
        matches(item.name) ||
        matches(item.kind) ||
        matches(item.id ?? '') ||
        matches(item.status);

    for (final namespace in widget.namespaces) {
      final roots = _hierarchy(
        namespace,
        widget.resources[namespace.uid] ?? const [],
        runtimeByUid,
      );
      List<_InventoryRow> collect(
        _ResourceBranch node,
        int depth,
        bool inherited,
      ) {
        final item = node.resource;
        final own =
            inherited ||
            matches(item.name) ||
            matches(item.kind.label) ||
            matches(item.uid);
        final containers = <_InventoryRow>[];
        for (final entry in node.containers) {
          if (entry.runtime case final runtime?) {
            unmatched.remove(runtime.dockerId ?? runtime.id);
          }
          if (!own && !containerMatches(entry)) continue;
          containers.add((
            namespace: namespace,
            resource: item,
            container: entry,
            depth: _view == _ResourceView.containers ? 0 : depth + 1,
            expanded: null,
            problems: 0,
          ));
        }
        if (_view == _ResourceView.containers) return containers;
        final children = [
          for (final child in node.children) ...collect(child, depth + 1, own),
          ...containers,
        ];
        if (!own && children.isEmpty) return const [];
        final expanded = node.children.isEmpty && node.containers.isEmpty
            ? null
            : _expanded(
                _resourceKey(namespace, item),
                initially: item.kind != KubernetesKind.pod,
              );
        return [
          (
            namespace: namespace,
            resource: item,
            container: null,
            depth: depth,
            expanded: expanded,
            problems: node.problems,
          ),
          if (expanded != false) ...children,
        ];
      }

      final own = matches(namespace.name);
      final children = [for (final node in roots) ...collect(node, 0, own)];
      if (_view == _ResourceView.containers) {
        rows.addAll(children);
        continue;
      }
      final error = widget.errors.containsKey(namespace.uid);
      if (!own &&
          children.isEmpty &&
          !error &&
          !widget.pending.contains(namespace.uid)) {
        continue;
      }
      final expanded = _expanded(namespace.uid);
      rows.add((
        namespace: namespace,
        resource: null,
        container: null,
        depth: 0,
        expanded: expanded,
        problems: roots.fold(
          error ? 1 : 0,
          (count, node) => count + node.problems,
        ),
      ));
      if (expanded) rows.addAll(children);
    }

    if (_view == _ResourceView.containers) {
      for (final instance in unmatched.values) {
        final KubernetesInventoryContainer entry = (
          native: null,
          runtime: instance,
          historical: false,
        );
        if (containerMatches(entry) ||
            matches(instance.labels['io.kubernetes.pod.namespace'] ?? '') ||
            matches(instance.labels['io.kubernetes.pod.name'] ?? '')) {
          rows.add((
            namespace: null,
            resource: null,
            container: entry,
            depth: 0,
            expanded: null,
            problems: 0,
          ));
        }
      }
    }
    return rows;
  }

  void _select(_InventoryRow row) {
    widget.onSelectNamespace(row.namespace);
    setState(() {
      _selected = _identity(row);
      _showNamespaceDetails = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final layout = widget.layout;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
            _searchFocus.requestFocus,
        const SingleActivator(LogicalKeyboardKey.keyF, control: true):
            _searchFocus.requestFocus,
      },
      child: Focus(
        autofocus: true,
        child: FocusTraversalGroup(
          child: layout == null
              ? _buildBrowser(context)
              : ListenableBuilder(
                  listenable: layout,
                  builder: (context, _) => _buildBrowser(context),
                ),
        ),
      ),
    );
  }

  Widget _buildBrowser(BuildContext context) {
    final theme = Theme.of(context);
    final rows = _rows();
    final selected = rows
        .where((row) => _identity(row) == _selected)
        .firstOrNull;
    final all = widget.resources.values
        .expand((items) => items)
        .where(_visible);
    final pods = all.where((item) => item.kind == KubernetesKind.pod);
    final running = pods
        .where((item) => item.phase == 'Running' && !item.terminating)
        .length;
    final summary = switch (_view) {
      _ResourceView.tree ||
      _ResourceView.pods => '$running 个运行中 · ${pods.length} 个 Pod',
      _ResourceView.all => '${all.length} 个 Kubernetes 资源',
      _ResourceView.containers => '${rows.length} 个容器实例',
      final view => '${all.length} 个 ${view.singleKind!.label}',
    };
    Widget list({required bool narrow}) => CustomScrollView(
      key: const ValueKey('kubernetes-inventory-list'),
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 12),
              LayoutBuilder(
                builder: (context, constraints) {
                  void select(_ResourceView view) => setState(() {
                    _view = view;
                    _selected = null;
                    _showNamespaceDetails = false;
                  });
                  if (MediaQuery.textScalerOf(context).scale(1) >= 1.5 ||
                      constraints.maxWidth < 320) {
                    return DropdownButton<_ResourceView>(
                      key: const Key('kubernetes-view-picker'),
                      isExpanded: true,
                      value: _view,
                      onChanged: (view) {
                        if (view != null) select(view);
                      },
                      items: [
                        for (final view in _ResourceView.values)
                          DropdownMenuItem(
                            value: view,
                            child: Text(
                              view.label,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                    );
                  }
                  final extendedSelected = _view.isExtendedKind;
                  return Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      for (final view in _primaryViews)
                        ChoiceChip(
                          label: Text(view.label),
                          selected: _view == view,
                          onSelected: (_) => select(view),
                        ),
                      PopupMenuButton<_ResourceView>(
                        key: const Key('kubernetes-kind-picker'),
                        tooltip: '按更多资源类型筛选',
                        onSelected: select,
                        itemBuilder: (_) => [
                          for (final view in _extendedKindViews)
                            CheckedPopupMenuItem(
                              value: view,
                              checked: _view == view,
                              child: Text(view.label),
                            ),
                        ],
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: extendedSelected
                                ? theme.colorScheme.secondaryContainer
                                : theme.colorScheme.surfaceContainerLow,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: extendedSelected
                                  ? theme.colorScheme.primary
                                  : theme.colorScheme.outlineVariant,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                extendedSelected ? _view.label : '更多类型',
                                style: theme.textTheme.bodySmall,
                              ),
                              const SizedBox(width: 2),
                              const Icon(Icons.arrow_drop_down, size: 16),
                            ],
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 8),
              Text(
                widget.pending.isEmpty ? summary : '$summary · 正在读取…',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: GcmColors.textSecondary(context),
                ),
              ),
              if (_view == _ResourceView.containers) ...[
                if (widget.runtimeError case final error?)
                  Text(error, style: TextStyle(color: theme.colorScheme.error)),
                for (final namespace in widget.namespaces)
                  if (widget.errors[namespace.uid] case final error?)
                    Text(
                      '${namespace.name} · $error',
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
              ],
              const SizedBox(height: 8),
              TextField(
                controller: _searchController,
                focusNode: _searchFocus,
                onChanged: (value) {
                  final query = value.trim().toLowerCase();
                  if (query == _query) return;
                  setState(() {
                    _query = query;
                    _collapsedSearchResults.clear();
                  });
                },
                decoration: InputDecoration(
                  labelText: '搜索名称或命名空间',
                  prefixIcon: const Icon(Icons.search),
                  suffixIcon: _query.isEmpty
                      ? null
                      : Focus(
                          canRequestFocus: false,
                          descendantsAreFocusable: false,
                          child: IconButton(
                            tooltip: '清空搜索',
                            icon: const Icon(Icons.close, size: 16),
                            onPressed: () {
                              _searchController.clear();
                              setState(() {
                                _query = '';
                                _collapsedSearchResults.clear();
                              });
                            },
                          ),
                        ),
                  isDense: true,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
        if (rows.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Text(
                widget.pending.isNotEmpty
                    ? '正在读取…'
                    : widget.errors.isNotEmpty || widget.runtimeError != null
                    ? '资源读取不完整'
                    : _query.isNotEmpty
                    ? '没有匹配的资源'
                    : '暂无资源',
              ),
            ),
          )
        else
          SliverList.builder(
            itemCount: rows.length,
            itemBuilder: (context, index) =>
                _buildRow(context, rows[index], narrow: narrow),
          ),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide =
            constraints.maxWidth >= kWideDetailBreakpoint &&
            MediaQuery.textScalerOf(context).scale(1) < 1.5;
        final selectedNs = selected?.namespace;
        final selectedResource = selected?.resource;
        final podContainers =
            selectedNs != null &&
                selectedResource != null &&
                selectedResource.kind == KubernetesKind.pod
            ? podInventoryContainers(selectedResource, [
                for (final instance in widget.runtime)
                  if (instance.kubernetesManaged &&
                      matchesKubernetesPod(
                        instance,
                        selectedNs,
                        selectedResource,
                      ))
                    instance,
              ])
            : const <KubernetesInventoryContainer>[];
        final detail = selected == null
            ? const Center(child: Text('选择一个资源查看详情'))
            : KubernetesResourceDetail(
                key: ValueKey(_identity(selected)),
                namespace: selectedNs,
                resource: selectedResource,
                container: selected.container,
                namespaceResources: selectedNs == null
                    ? const []
                    : widget.resources[selectedNs.uid] ?? const [],
                podContainers: podContainers,
                runtimeError: widget.runtimeError,
                hasSandbox: podContainers.any((entry) => entry.sandbox),
                service: widget.service,
                targetId: widget.targetId,
                onOpenTestRecord: widget.onOpenTestRecord,
                onOpenContainer: widget.onOpenContainer,
                onRefresh: widget.onRefresh,
                onSelectResource: (target) {
                  if (selectedNs == null) return;
                  widget.onSelectNamespace(selectedNs);
                  setState(() {
                    if (!_expanded(selectedNs.uid)) {
                      _toggle(selectedNs.uid);
                    }
                    final targetIdentity = (selectedNs.uid, target.uid, null);
                    if (!_visible(target) ||
                        !rows.any((row) => _identity(row) == targetIdentity)) {
                      _view = _ResourceView.all;
                    }
                    _selected = targetIdentity;
                    _showNamespaceDetails = false;
                  });
                },
                onBack: wide
                    ? null
                    : () {
                        setState(() {
                          _selected = null;
                          _showNamespaceDetails = false;
                        });
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted) _searchFocus.requestFocus();
                        });
                      },
              );
        if (!wide) {
          return selected != null &&
                  (selected.resource != null ||
                      selected.container != null ||
                      _showNamespaceDetails)
              ? detail
              : list(narrow: true);
        }
        final width = (widget.layout?.listWidth('kubernetes') ?? 380).clamp(
          280.0,
          constraints.maxWidth - 340,
        );
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: width,
              child: FocusTraversalGroup(child: list(narrow: false)),
            ),
            if (widget.layout case final layout?)
              PaneDivider(
                label: '调整 Kubernetes 列表宽度',
                onResize: (delta) =>
                    layout.setListWidth('kubernetes', width + delta),
              )
            else
              const VerticalDivider(width: 1),
            Expanded(child: FocusTraversalGroup(child: detail)),
          ],
        );
      },
    );
  }

  Widget _buildRow(
    BuildContext context,
    _InventoryRow row, {
    required bool narrow,
  }) {
    final theme = Theme.of(context);
    final namespace = row.namespace;
    if (row.container case final container?) {
      return ListTile(
        key: ValueKey(('container', _identity(row))),
        contentPadding: EdgeInsetsDirectional.only(
          start: 16 + row.depth.clamp(0, 4) * 12.0,
          end: 8,
        ),
        selected: _identity(row) == _selected,
        selectedTileColor: theme.colorScheme.secondaryContainer,
        leading: Icon(
          container.sandbox
              ? Icons.shield_outlined
              : Icons.inventory_2_outlined,
        ),
        title: Tooltip(
          message: container.name,
          child: Text(
            container.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: monoTextStyle(context),
          ),
        ),
        subtitle: Text(
          [
            container.kind,
            container.status,
            if (_view == _ResourceView.containers)
              namespace == null
                  ? '归属未核实'
                  : '${namespace.name} / ${row.resource?.name}',
          ].join(' · '),
          style: theme.textTheme.bodySmall?.copyWith(
            color: container.abnormal
                ? theme.colorScheme.error
                : theme.colorScheme.onSurfaceVariant,
          ),
        ),
        onTap: () => _select(row),
      );
    }
    if (row.resource case final item?) {
      return _ResourceTile(
        resource: item,
        depth: row.depth,
        expanded: row.expanded,
        problems: row.problems,
        selected: _identity(row) == _selected,
        onToggle: () => setState(() => _toggle(_resourceKey(namespace!, item))),
        onTap: () => _select(row),
      );
    }
    final ns = namespace!;
    final expanded = row.expanded!;
    final error = widget.errors[ns.uid];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        MergeSemantics(
          child: Semantics(
            expanded: expanded,
            child: ListTile(
              key: ValueKey('namespace-${ns.uid}'),
              dense: true,
              selected:
                  widget.selectedNamespace?.uid == ns.uid &&
                  (_selected == null || _selected == _identity(row)),
              selectedTileColor: theme.colorScheme.secondaryContainer,
              contentPadding: const EdgeInsets.symmetric(horizontal: 8),
              leading: Icon(
                expanded ? Icons.expand_more : Icons.chevron_right,
                semanticLabel: expanded ? '已展开' : '已收起',
              ),
              title: Tooltip(
                message: ns.name,
                child: Text(
                  ns.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall,
                ),
              ),
              subtitle: Tooltip(
                message: kubernetesOwnershipLabel(ns.ownership),
                child: Text(
                  kubernetesOwnershipLabel(ns.ownership),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              trailing: _ProblemBadge(count: row.problems),
              onTap: () {
                _select(row);
                setState(() => _toggle(ns.uid));
              },
            ),
          ),
        ),
        if (narrow && _selected == _identity(row))
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              onPressed: () => setState(() => _showNamespaceDetails = true),
              child: const Text('命名空间详情'),
            ),
          ),
        if (expanded && error != null)
          Padding(
            padding: const EdgeInsets.only(left: 40, bottom: 8),
            child: Text(
              error,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ),
        if (expanded && widget.pending.contains(ns.uid))
          const Padding(
            padding: EdgeInsets.only(left: 40, bottom: 8),
            child: Text('正在读取…'),
          ),
      ],
    );
  }
}

IconData _kindIcon(KubernetesKind kind) => switch (kind) {
  KubernetesKind.service => Icons.language,
  KubernetesKind.pod => Icons.widgets_outlined,
  KubernetesKind.job || KubernetesKind.cronJob => Icons.schedule_outlined,
  KubernetesKind.configMap => Icons.description_outlined,
  KubernetesKind.secret => Icons.lock_outline,
  KubernetesKind.persistentVolumeClaim => Icons.storage_outlined,
  KubernetesKind.ingress => Icons.alt_route_outlined,
  KubernetesKind.horizontalPodAutoscaler => Icons.auto_graph_outlined,
  KubernetesKind.deployment ||
  KubernetesKind.replicaSet ||
  KubernetesKind.statefulSet ||
  KubernetesKind.daemonSet => Icons.hub_outlined,
};

class _ResourceTile extends StatelessWidget {
  const _ResourceTile({
    required this.resource,
    required this.depth,
    required this.expanded,
    required this.problems,
    required this.onToggle,
    required this.selected,
    required this.onTap,
  });
  final KubernetesResource resource;
  final int depth;
  final bool? expanded;
  final int problems;
  final VoidCallback onToggle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.primary;
    final status = kubernetesResourceStatus(resource);
    final subtitle = status.isEmpty
        ? resource.kind.label
        : '${resource.kind.label} · $status';
    return Semantics(
      expanded: expanded,
      child: ListTile(
        key: ValueKey("resource-${resource.uid}"),
        contentPadding: EdgeInsetsDirectional.only(
          start: 16 + depth.clamp(0, 3) * 16.0,
          end: 8,
        ),
        selected: selected,
        selectedTileColor: theme.colorScheme.secondaryContainer,
        leading: CircleAvatar(
          radius: 18,
          backgroundColor: color.withValues(alpha: 0.12),
          child: Icon(_kindIcon(resource.kind), size: 19, color: color),
        ),
        title: Tooltip(
          message: resource.name,
          child: Text(
            resource.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: monoTextStyle(context),
          ),
        ),
        subtitle: Row(
          children: [
            if (status.isNotEmpty) ...[
              StateDot(state: kubernetesResourceStatusTone(resource), size: 8),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: Text(
                subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
        trailing: expanded == null && problems == 0
            ? null
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _ProblemBadge(count: problems),
                  if (expanded != null)
                    IconButton(
                      tooltip: '${expanded! ? '收起' : '展开'} ${resource.name}',
                      onPressed: onToggle,
                      icon: Icon(
                        expanded! ? Icons.expand_more : Icons.chevron_right,
                      ),
                    ),
                ],
              ),
        onTap: onTap,
      ),
    );
  }
}

class _ProblemBadge extends StatelessWidget {
  const _ProblemBadge({required this.count});
  final int count;

  @override
  Widget build(BuildContext context) {
    if (count == 0) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Text(
      '$count 个异常',
      style: theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.error,
      ),
    );
  }
}

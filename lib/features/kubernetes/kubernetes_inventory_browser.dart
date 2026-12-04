import 'package:flutter/material.dart';

import '../../services/kubernetes_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/text.dart';

enum _ResourceView { pods, services, all }

/// Read-only inventory grouped by the verified namespace identity.
class KubernetesInventoryBrowser extends StatefulWidget {
  const KubernetesInventoryBrowser({
    super.key,
    required this.namespaces,
    required this.resources,
    required this.pending,
    required this.errors,
    required this.selectedNamespace,
    required this.onSelectNamespace,
  });

  final List<KubernetesNamespace> namespaces;
  final Map<String, List<KubernetesResource>> resources;
  final Set<String> pending;
  final Map<String, String> errors;
  final KubernetesNamespace? selectedNamespace;
  final ValueChanged<KubernetesNamespace> onSelectNamespace;

  @override
  State<KubernetesInventoryBrowser> createState() =>
      _KubernetesInventoryBrowserState();
}

typedef _InventoryRow = ({
  KubernetesNamespace namespace,
  KubernetesResource? resource,
  int depth,
});

class _KubernetesInventoryBrowserState
    extends State<KubernetesInventoryBrowser> {
  _ResourceView _view = _ResourceView.pods;
  String _query = '';
  final Set<String> _collapsed = {};
  final Set<String> _collapsedSearchResults = {};
  String? _selectedNamespaceUid;
  String? _selectedResourceUid;

  Set<String> get _collapsedNamespaces =>
      _query.isEmpty ? _collapsed : _collapsedSearchResults;

  bool _visible(KubernetesResource resource) => switch (_view) {
    _ResourceView.pods => resource.kind == KubernetesKind.pod,
    _ResourceView.services => resource.kind == KubernetesKind.service,
    _ResourceView.all => true,
  };

  List<(KubernetesResource, int)> _hierarchy(
    List<KubernetesResource> resources,
  ) {
    if (_view != _ResourceView.all) {
      return [for (final item in resources.where(_visible)) (item, 0)];
    }
    final byUid = {for (final item in resources) item.uid: item};
    final children = <String, List<KubernetesResource>>{};
    final roots = <KubernetesResource>[];
    for (final item in resources) {
      final parent = item.owners.where((owner) {
        final candidate = byUid[owner.uid];
        return owner.controller &&
            candidate != null &&
            candidate.name == owner.name &&
            candidate.kind.label == owner.kind;
      }).firstOrNull;
      if (parent == null) {
        roots.add(item);
      } else {
        children.putIfAbsent(parent.uid, () => []).add(item);
      }
    }
    final ordered = <(KubernetesResource, int)>[];
    final visited = <String>{};
    void append(KubernetesResource item, int depth) {
      if (!visited.add(item.uid)) return;
      ordered.add((item, depth));
      for (final child in children[item.uid] ?? const <KubernetesResource>[]) {
        append(child, depth + 1);
      }
    }

    for (final item in [...roots, ...resources]) {
      append(item, 0);
    }
    return ordered;
  }

  List<_InventoryRow> _rows() {
    final query = _query;
    final rows = <_InventoryRow>[];
    for (final namespace in widget.namespaces) {
      final matchesNamespace = namespace.name.toLowerCase().contains(query);
      final matches = _hierarchy(widget.resources[namespace.uid] ?? const [])
          .where(
            (row) =>
                matchesNamespace ||
                row.$1.name.toLowerCase().contains(query) ||
                row.$1.kind.label.toLowerCase().contains(query),
          )
          .toList();
      if (query.isNotEmpty &&
          !matchesNamespace &&
          matches.isEmpty &&
          !widget.pending.contains(namespace.uid)) {
        continue;
      }
      rows.add((namespace: namespace, resource: null, depth: 0));
      if (!_collapsedNamespaces.contains(namespace.uid)) {
        for (final (resource, depth) in matches) {
          rows.add((namespace: namespace, resource: resource, depth: depth));
        }
      }
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final all = widget.resources.values
        .expand((items) => items)
        .where(_visible)
        .toList();
    final running = all
        .where((item) => item.phase == 'Running' && !item.terminating)
        .length;
    final summary = switch (_view) {
      _ResourceView.pods => '$running 个运行中 · ${all.length} 个 Pod',
      _ResourceView.services => '${all.length} 个 Service',
      _ResourceView.all => '${all.length} 个资源',
    };
    final rows = _rows();
    final selectedNamespace = widget.namespaces
        .where((item) => item.uid == _selectedNamespaceUid)
        .firstOrNull;
    final selected =
        (widget.resources[_selectedNamespaceUid] ??
                const <KubernetesResource>[])
            .where((item) => item.uid == _selectedResourceUid)
            .firstOrNull;
    final wide =
        MediaQuery.sizeOf(context).width >= 1100 &&
        MediaQuery.textScalerOf(context).scale(1) < 1.5;
    Widget details({required bool inline}) => _ResourceDetails(
      namespace: selectedNamespace,
      resource: selected,
      onBack: inline
          ? null
          : () => setState(() {
              _selectedNamespaceUid = null;
              _selectedResourceUid = null;
            }),
    );
    final browser = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 16),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final (view, label) in [
              (_ResourceView.pods, 'Pods'),
              (_ResourceView.services, 'Services'),
              (_ResourceView.all, '全部资源'),
            ])
              ChoiceChip(
                label: Text(label),
                selected: _view == view,
                onSelected: (_) => setState(() {
                  _view = view;
                  _selectedResourceUid = null;
                  _selectedNamespaceUid = null;
                }),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          widget.pending.isEmpty ? summary : '$summary · 正在读取…',
          style: theme.textTheme.bodySmall?.copyWith(
            color: GcmColors.textSecondary(context),
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          onChanged: (value) {
            final query = value.trim().toLowerCase();
            if (query == _query) return;
            setState(() {
              _query = query;
              _collapsedSearchResults.clear();
            });
          },
          decoration: const InputDecoration(
            labelText: '搜索名称或命名空间',
            prefixIcon: Icon(Icons.search),
            isDense: true,
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final showDetails = wide && constraints.maxWidth >= 700;
              if (!showDetails && selected != null) {
                return details(inline: false);
              }
              final list = rows.isEmpty
                  ? const Center(child: Text('没有匹配的资源'))
                  : ListView.builder(
                      key: const ValueKey('kubernetes-inventory-list'),
                      itemCount: rows.length,
                      itemBuilder: (context, index) {
                        final row = rows[index];
                        final namespace = row.namespace;
                        final item = row.resource;
                        if (item == null) {
                          final collapsed = _collapsedNamespaces.contains(
                            namespace.uid,
                          );
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              MergeSemantics(
                                child: Semantics(
                                  expanded: !collapsed,
                                  child: ListTile(
                                    key: ValueKey("namespace-${namespace.uid}"),
                                    dense: true,
                                    selected:
                                        widget.selectedNamespace?.uid ==
                                            namespace.uid &&
                                        _selectedResourceUid == null,
                                    selectedTileColor:
                                        theme.colorScheme.secondaryContainer,
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                    leading: Icon(
                                      collapsed
                                          ? Icons.chevron_right
                                          : Icons.expand_more,
                                      semanticLabel: collapsed ? '已收起' : '已展开',
                                    ),
                                    title: Tooltip(
                                      message: namespace.name,
                                      child: Text(
                                        namespace.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.titleSmall,
                                      ),
                                    ),
                                    subtitle: Tooltip(
                                      message: _ownership(namespace.ownership),
                                      child: Text(
                                        _ownership(namespace.ownership),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    onTap: () {
                                      widget.onSelectNamespace(namespace);
                                      setState(() {
                                        _selectedNamespaceUid = null;
                                        _selectedResourceUid = null;
                                        if (!_collapsedNamespaces.add(
                                          namespace.uid,
                                        )) {
                                          _collapsedNamespaces.remove(
                                            namespace.uid,
                                          );
                                        }
                                      });
                                    },
                                  ),
                                ),
                              ),
                              if (!collapsed &&
                                  widget.pending.contains(namespace.uid))
                                const Padding(
                                  padding: EdgeInsets.only(left: 56, bottom: 8),
                                  child: Text('正在读取…'),
                                )
                              else if (!collapsed &&
                                  widget.errors[namespace.uid] != null)
                                Padding(
                                  padding: const EdgeInsets.only(
                                    left: 56,
                                    bottom: 8,
                                  ),
                                  child: Text(
                                    widget.errors[namespace.uid]!,
                                    style: TextStyle(
                                      color: theme.colorScheme.error,
                                    ),
                                  ),
                                ),
                            ],
                          );
                        }
                        return _ResourceTile(
                          resource: item,
                          depth: row.depth,
                          selected:
                              _selectedNamespaceUid == namespace.uid &&
                              _selectedResourceUid == item.uid,
                          onTap: () {
                            widget.onSelectNamespace(namespace);
                            setState(() {
                              _selectedNamespaceUid = namespace.uid;
                              _selectedResourceUid = item.uid;
                            });
                          },
                        );
                      },
                    );
              if (!showDetails) return list;
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(flex: 6, child: list),
                  const VerticalDivider(width: 1),
                  Expanded(flex: 5, child: details(inline: true)),
                ],
              );
            },
          ),
        ),
      ],
    );
    return FocusTraversalGroup(child: browser);
  }
}

String _ownership(KubernetesOwnership ownership) => switch (ownership.kind) {
  KubernetesOwnershipKind.workspace => '工作区 · ${ownership.workspacePath}',
  KubernetesOwnershipKind.system => '系统',
  KubernetesOwnershipKind.public => '公共区',
  KubernetesOwnershipKind.unassociated => '未关联',
};

String _status(KubernetesResource item) {
  final readiness = switch (item.ready) {
    true => '就绪',
    false => '未就绪',
    null => null,
  };
  return [
    if (item.kind == KubernetesKind.pod && item.phase == null) '状态未知',
    if (item.kind == KubernetesKind.deployment && item.ready == null) '状态未知',
    ?item.phase,
    if (item.terminating) '正在终止',
    ?readiness,
    ?item.reason,
    if (item.testRecordState == KubernetesTestRecordState.pendingIdentification)
      '历史 Pod · 待识别',
  ].join(' · ');
}

String _statusTone(KubernetesResource item) => switch (item) {
  KubernetesResource(phase: 'Failed') => 'failed',
  KubernetesResource(terminating: true) => 'stopping',
  KubernetesResource(phase: 'Succeeded') => 'stopped',
  KubernetesResource(phase: 'Pending') => 'starting',
  KubernetesResource(kind: KubernetesKind.pod, phase: null || 'Unknown') =>
    'unknown',
  KubernetesResource(ready: false) => 'starting',
  KubernetesResource(phase: 'Running') ||
  KubernetesResource(ready: true) => 'running',
  _ => 'unknown',
};

class _ResourceTile extends StatelessWidget {
  const _ResourceTile({
    required this.resource,
    required this.depth,
    required this.selected,
    required this.onTap,
  });
  final KubernetesResource resource;
  final int depth;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.primary;
    final status = _status(resource);
    final subtitle = status.isEmpty
        ? resource.kind.label
        : '${resource.kind.label} · $status';
    return ListTile(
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
        child: Icon(
          resource.kind == KubernetesKind.service
              ? Icons.language
              : Icons.hub_outlined,
          size: 19,
          color: color,
        ),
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
            StateDot(state: _statusTone(resource), size: 8),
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
      onTap: onTap,
    );
  }
}

class _ResourceDetails extends StatelessWidget {
  const _ResourceDetails({
    required this.namespace,
    required this.resource,
    required this.onBack,
  });
  final KubernetesNamespace? namespace;
  final KubernetesResource? resource;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    final item = resource;
    final ns = namespace;
    if (item == null || ns == null) {
      return const Center(child: Text('选择一个资源查看详情'));
    }
    final theme = Theme.of(context);
    final status = _status(item);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (onBack != null)
            TextButton.icon(
              onPressed: onBack,
              icon: const Icon(Icons.arrow_back),
              label: const Text('返回资源列表'),
            ),
          Text(item.kind.label, style: theme.textTheme.titleSmall),
          const SizedBox(height: 8),
          SelectableText(item.name, style: theme.textTheme.titleMedium),
          const SizedBox(height: 16),
          _DetailField(label: '命名空间', value: ns.name),
          _DetailField(label: '归属', value: _ownership(ns.ownership)),
          _DetailField(label: '状态', value: status.isEmpty ? '未报告' : status),
          _DetailField(label: 'UID', value: item.uid),
          for (final owner in item.owners)
            _DetailField(
              label: owner.controller ? '控制器' : '所有者',
              value: '${owner.kind} ${owner.name}',
            ),
        ],
      ),
    );
  }
}

class _DetailField extends StatelessWidget {
  const _DetailField({required this.label, required this.value});
  final String label;
  final String value;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: GcmColors.textSecondary(context)),
        ),
        const SizedBox(height: 4),
        SelectableText(value, style: monoTextStyle(context)),
      ],
    ),
  );
}

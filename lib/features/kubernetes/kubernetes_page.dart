import 'package:flutter/material.dart';

import '../../services/errors.dart';
import '../../services/kubernetes_service.dart';
import '../../ui/colors.dart';
import '../../ui/text.dart';

class KubernetesPage extends StatefulWidget {
  const KubernetesPage({super.key, required this.service});
  final KubernetesService service;

  @override
  State<KubernetesPage> createState() => _KubernetesPageState();
}

class _KubernetesPageState extends State<KubernetesPage> {
  KubernetesTarget? _target;
  List<KubernetesNamespace> _namespaces = [];
  KubernetesNamespace? _selected;
  List<KubernetesResource> _resources = [];
  var _revision = 0;
  var _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final revision = ++_revision;
    final previousTarget = _target?.id;
    final previousNamespace = _selected?.uid;
    setState(() {
      _loading = true;
      _error = null;
      _target = null;
      _namespaces = [];
      _selected = null;
      _resources = [];
    });
    try {
      final snapshot = await widget.service.listNamespaces();
      if (!mounted || revision != _revision) return;
      setState(() {
        _target = snapshot.target;
        _namespaces = snapshot.namespaces;
        _loading = false;
      });
      if (snapshot.target.id == previousTarget) {
        for (final namespace in snapshot.namespaces) {
          if (namespace.uid == previousNamespace) {
            await _select(namespace);
            break;
          }
        }
      }
    } catch (error) {
      _showError(revision, error);
    }
  }

  Future<void> _select(KubernetesNamespace namespace) async {
    final revision = ++_revision;
    setState(() {
      _selected = namespace;
      _loading = true;
      _error = null;
      _resources = [];
    });
    try {
      final snapshot = await widget.service.listResources(
        namespace.name,
        expectedTargetId: _target!.id,
        expectedNamespaceUid: namespace.uid,
      );
      if (!mounted || revision != _revision) return;
      setState(() {
        _resources = snapshot.resources;
        _loading = false;
      });
    } catch (error) {
      _showError(revision, error);
    }
  }

  void _showError(int revision, Object error) {
    if (!mounted || revision != _revision) return;
    setState(() {
      _loading = false;
      _error = error is GcmException
          ? [error.message, ?error.hint].join('\n')
          : '读取本机 Kubernetes 资源失败，请刷新重试。';
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final target = _target;
    final selected = _selected;
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('Kubernetes 资源', style: theme.textTheme.titleLarge),
              ),
              IconButton(
                tooltip: '刷新',
                onPressed: _loading ? null : _refresh,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          if (target != null)
            SelectableText(
              '${target.context} · ${target.server}',
              style: monoTextStyle(context),
            ),
          if (_loading) const LinearProgressIndicator(),
          if (_error case final error?)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                error,
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          if (target != null && _namespaces.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('暂无命名空间'),
            ),
          if (_namespaces.isNotEmpty)
            Expanded(
              child: ListView(
                children: [
                  const SizedBox(height: 16),
                  Text('命名空间', style: theme.textTheme.titleSmall),
                  for (final namespace in _namespaces)
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                      selected: selected?.uid == namespace.uid,
                      selectedTileColor: theme.colorScheme.secondaryContainer,
                      title: Text(
                        namespace.name,
                        style: monoTextStyle(context),
                      ),
                      subtitle: Text(_ownership(namespace.ownership)),
                      onTap: () => _select(namespace),
                    ),
                  if (selected != null) ...[
                    const SizedBox(height: 24),
                    Text(
                      '${selected.name} 的资源',
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    if (!_loading && _error == null && _resources.isEmpty)
                      const Text('该命名空间暂无 Deployment、ReplicaSet、Job 或 Pod'),
                    for (final (resource, depth) in _hierarchy())
                      _ResourceRow(resource: resource, depth: depth),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }

  List<(KubernetesResource, int)> _hierarchy() {
    final byUid = {for (final resource in _resources) resource.uid: resource};
    final children = <String, List<KubernetesResource>>{};
    final roots = <KubernetesResource>[];
    for (final resource in _resources) {
      final parent = resource.owners.where((owner) {
        final candidate = byUid[owner.uid];
        return owner.controller &&
            candidate != null &&
            candidate.name == owner.name &&
            candidate.kind.label == owner.kind;
      }).firstOrNull;
      if (parent == null) {
        roots.add(resource);
      } else {
        children.putIfAbsent(parent.uid, () => []).add(resource);
      }
    }
    final rows = <(KubernetesResource, int)>[];
    final visited = <String>{};
    void append(KubernetesResource resource, int depth) {
      if (!visited.add(resource.uid)) return;
      rows.add((resource, depth));
      for (final child in children[resource.uid] ?? const []) {
        append(child, depth + 1);
      }
    }

    for (final resource in [...roots, ..._resources]) {
      append(resource, 0);
    }
    return rows;
  }

  String _ownership(KubernetesOwnership ownership) => switch (ownership.kind) {
    KubernetesOwnershipKind.workspace => '工作区 · ${ownership.workspacePath}',
    KubernetesOwnershipKind.system => '系统',
    KubernetesOwnershipKind.public => '公共区',
    KubernetesOwnershipKind.unassociated => '未关联',
  };
}

class _ResourceRow extends StatelessWidget {
  const _ResourceRow({required this.resource, required this.depth});
  final KubernetesResource resource;
  final int depth;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pod = resource.kind == KubernetesKind.pod;
    final status = [
      resource.phase ?? '状态未知',
      if (resource.terminating) '正在终止',
      if (resource.ready case final ready?) ready ? '就绪' : '未就绪',
      ?resource.reason,
    ].join(' · ');
    final statusColor = switch (resource.phase) {
      'Failed' => theme.colorScheme.error,
      'Running' when resource.ready == true => GcmColors.stateRunning,
      'Pending' => GcmColors.stateTransition,
      _ => GcmColors.textSecondary(context),
    };
    return Padding(
      padding: EdgeInsetsDirectional.fromSTEB(
        8 + depth.clamp(0, 3) * 16.0,
        8,
        8,
        8,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(
            '${resource.kind.label} ${resource.name}',
            style: monoTextStyle(context),
          ),
          if (pod)
            Text(
              status,
              style: theme.textTheme.bodySmall?.copyWith(color: statusColor),
            ),
          for (final owner in resource.owners)
            Text(
              '${owner.controller ? '控制器' : '所有者'} · ${owner.kind} ${owner.name}',
              style: theme.textTheme.bodySmall,
            ),
        ],
      ),
    );
  }
}

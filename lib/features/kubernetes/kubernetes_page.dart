import 'package:flutter/material.dart';

import '../../services/errors.dart';
import '../../services/kubernetes_service.dart';
import '../../ui/colors.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart';
import 'kubernetes_joint_test_dialog.dart';
import 'kubernetes_test_dialog.dart';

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

  Future<void> _refresh({
    ({String targetId, String namespaceUid})? select,
  }) async {
    final revision = ++_revision;
    final targetId = select?.targetId ?? _target?.id;
    final namespaceUid = select?.namespaceUid ?? _selected?.uid;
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
      if (snapshot.target.id == targetId) {
        for (final namespace in snapshot.namespaces) {
          if (namespace.uid == namespaceUid) {
            await _select(namespace);
            break;
          }
        }
      }
    } catch (error) {
      _showError(revision, error);
    }
  }

  Future<void> _startWorkspaceServices(KubernetesTarget target) async {
    final observed = {for (final item in _namespaces) item.name: item.uid};
    final selection =
        await showDialog<({String targetId, String namespaceUid})>(
          context: context,
          builder: (_) => _StartWorkspaceServicesDialog(
            service: widget.service,
            target: target,
            observedNamespaceUids: observed,
          ),
        );
    if (!mounted || selection == null) return;
    await _refresh(select: selection);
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
          LayoutBuilder(
            builder: (context, constraints) {
              final compact =
                  constraints.maxWidth <
                  MediaQuery.textScalerOf(context).scale(310);
              final canWrite =
                  target != null && widget.service.canStartWorkspaceServices;
              void openTests() => showDialog<void>(
                context: context,
                builder: (_) => KubernetesTestDialog(
                  service: widget.service,
                  target: target!,
                  workspace: selected?.ownership.workspacePath,
                  observedNamespaceUids: {
                    for (final namespace in _namespaces)
                      namespace.name: namespace.uid,
                  },
                ),
              );
              return Row(
                children: [
                  Expanded(
                    child: Text(
                      'Kubernetes 资源',
                      style: theme.textTheme.titleLarge,
                    ),
                  ),
                  if (canWrite)
                    FilledButton(
                      onPressed: _loading
                          ? null
                          : () => _startWorkspaceServices(target),
                      child: const Text('启动工作区服务'),
                    ),
                  if (canWrite)
                    if (compact)
                      IconButton(
                        tooltip: '运行工作区测试',
                        onPressed: _loading ? null : openTests,
                        icon: const Icon(Icons.science_outlined),
                      )
                    else
                      Padding(
                        padding: const EdgeInsets.only(left: 8),
                        child: OutlinedButton(
                          onPressed: _loading ? null : openTests,
                          child: const Text('运行工作区测试'),
                        ),
                      ),
                  IconButton(
                    tooltip: '联测组',
                    onPressed:
                        !_loading && widget.service.canStartWorkspaceServices
                        ? () => showDialog<void>(
                            context: context,
                            builder: (_) => KubernetesJointTestDialog(
                              service: widget.service,
                              target: target,
                              namespaces: _namespaces,
                              workspace: selected?.ownership.workspacePath,
                            ),
                          )
                        : null,
                    icon: const Icon(Icons.group_work_outlined),
                  ),
                  IconButton(
                    tooltip: '刷新',
                    onPressed: _loading ? null : _refresh,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              );
            },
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
                      const Text(
                        '该命名空间暂无 Deployment、Service、ReplicaSet、Job 或 Pod',
                      ),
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

class _StartWorkspaceServicesDialog extends StatefulWidget {
  const _StartWorkspaceServicesDialog({
    required this.service,
    required this.target,
    required this.observedNamespaceUids,
  });

  final KubernetesService service;
  final KubernetesTarget target;
  final Map<String, String> observedNamespaceUids;

  @override
  State<_StartWorkspaceServicesDialog> createState() =>
      _StartWorkspaceServicesDialogState();
}

class _StartWorkspaceServicesDialogState
    extends State<_StartWorkspaceServicesDialog> {
  final _form = GlobalKey<FormState>();
  final _directory = TextEditingController();
  final _files = TextEditingController();
  var _busy = false;
  String? _error;

  @override
  void dispose() {
    _directory.dispose();
    _files.dispose();
    super.dispose();
  }

  List<String> get _projectFiles => _files.text
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();

  Future<void> _submit() async {
    if (_busy || !_form.currentState!.validate()) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final deployment = await widget.service.startWorkspaceServices(
        directory: _directory.text.trim(),
        files: _projectFiles,
        expectedTargetId: widget.target.id,
        observedNamespaceUids: widget.observedNamespaceUids,
      );
      if (!mounted) return;
      Navigator.of(context).pop((
        targetId: deployment.target.id,
        namespaceUid: deployment.namespace.uid,
      ));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = error is GcmException
            ? [error.message, ?error.hint].join('\n')
            : '启动工作区服务失败，请重试。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        constraints: const BoxConstraints(maxWidth: 480),
        insetPadding: const EdgeInsets.all(24),
        scrollable: true,
        title: const Text('启动工作区服务'),
        content: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextFormField(
                controller: _directory,
                autofocus: true,
                readOnly: _busy,
                style: monoTextStyle(context),
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: '管理目录',
                  hintText: '/path/to/project',
                  errorMaxLines: 2,
                ),
                validator: (value) =>
                    value!.trim().startsWith('/') ? null : '请输入管理目录的绝对路径',
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _files,
                readOnly: _busy,
                style: monoTextStyle(context),
                minLines: 2,
                maxLines: 4,
                decoration: const InputDecoration(
                  labelText: '项目文件',
                  helperText: '每行填写一个绝对路径',
                  helperMaxLines: 2,
                  errorMaxLines: 2,
                ),
                validator: (_) {
                  final paths = _projectFiles;
                  if (paths.isEmpty) return '请填写至少一个项目文件';
                  if (paths.any((path) => !path.startsWith('/'))) {
                    return '请输入项目文件的绝对路径';
                  }
                  return null;
                },
              ),
              if (_error case final error?) ...[
                const SizedBox(height: 12),
                Semantics(
                  liveRegion: true,
                  child: SelectableText(
                    error,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: _busy
                ? const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      GcmInlineSpinner(),
                      SizedBox(width: 8),
                      Text('正在启动…'),
                    ],
                  )
                : const Text('启动'),
          ),
        ],
      ),
    );
  }
}

class _ResourceRow extends StatelessWidget {
  const _ResourceRow({required this.resource, required this.depth});
  final KubernetesResource resource;
  final int depth;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final readiness = switch (resource.ready) {
      true => '就绪',
      false => '未就绪',
      null => null,
    };
    final status = switch (resource.kind) {
      KubernetesKind.pod => [
        resource.phase ?? '状态未知',
        if (resource.terminating) '正在终止',
        ?readiness,
        ?resource.reason,
      ].join(' · '),
      KubernetesKind.deployment => readiness ?? '状态未知',
      _ => null,
    };
    final statusColor = switch ((
      resource.kind,
      resource.phase,
      resource.ready,
    )) {
      (KubernetesKind.pod, 'Failed', _) => theme.colorScheme.error,
      (KubernetesKind.pod, 'Running', true) ||
      (KubernetesKind.deployment, _, true) => GcmColors.stateRunning,
      (KubernetesKind.pod, 'Pending', _) => GcmColors.stateTransition,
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
          if (status != null)
            Text(
              status,
              style: theme.textTheme.bodySmall?.copyWith(color: statusColor),
            ),
          if (resource.testRecordState ==
              KubernetesTestRecordState.pendingIdentification)
            Text('历史 Pod · 待识别', style: theme.textTheme.bodySmall),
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

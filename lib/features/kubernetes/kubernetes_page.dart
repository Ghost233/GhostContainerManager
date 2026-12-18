import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/refresh_scope.dart';
import '../../services/container_models.dart';
import '../../services/container_service.dart';
import '../../services/errors.dart';
import '../../services/kubernetes_service.dart';
import '../../services/resource_events.dart';
import '../../ui/colors.dart';
import '../../ui/desktop_layout.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart';
import 'kubernetes_inventory_browser.dart';
import 'kubernetes_joint_test_dialog.dart';
import 'kubernetes_test_dialog.dart';

class KubernetesPage extends StatefulWidget {
  const KubernetesPage({
    super.key,
    required this.service,
    this.containers,
    this.layout,
    this.onOpenContainer,
  });
  final KubernetesService service;
  final ContainerService? containers;
  final DesktopLayout? layout;
  final void Function(String containerId)? onOpenContainer;

  @override
  State<KubernetesPage> createState() => _KubernetesPageState();
}

class _KubernetesPageState extends State<KubernetesPage>
    with AppRefreshSubscriber<KubernetesPage> {
  KubernetesTarget? _target;
  List<KubernetesNamespace> _namespaces = [];
  KubernetesNamespace? _selected;
  final Map<String, List<KubernetesResource>> _resources = {};
  final Map<String, String> _namespaceErrors = {};
  final Set<String> _pendingNamespaces = {};
  List<ContainerSnapshotInfo> _runtime = const [];
  String? _runtimeError;
  var _revision = 0;
  var _loading = true;
  var _updatingPublic = false;
  String? _error;

  @override
  Set<ResourceDomain> get refreshDomains => const {
    ResourceDomain.kubernetes,
    ResourceDomain.projects,
  };

  @override
  void onAppRefresh(Set<ResourceDomain> domains) {
    if (_loading || _updatingPublic) return;
    unawaited(_refresh());
  }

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
    });
    try {
      final snapshot = await widget.service.listNamespaces();
      if (!mounted || revision != _revision) return;
      setState(() {
        _target = snapshot.target;
        _namespaces = snapshot.namespaces;
        _selected = null;
        _resources.clear();
        _namespaceErrors.clear();
        _runtime = const [];
        _runtimeError = null;
        _pendingNamespaces.clear();
        _pendingNamespaces.addAll(snapshot.namespaces.map((item) => item.uid));
        if (snapshot.target.id == targetId) {
          _selected = snapshot.namespaces
              .where((item) => item.uid == namespaceUid)
              .firstOrNull;
        }
        _loading = false;
      });
      await Future.wait([
        _loadResources(snapshot.target, snapshot.namespaces, revision),
        _loadRuntime(revision),
      ]);
    } catch (error) {
      _showError(revision, error);
    }
  }

  Future<void> _startWorkspaceServices(KubernetesTarget target) async {
    final observed = {for (final item in _namespaces) item.name: item.uid};
    final selection =
        await showDialog<
          ({
            String targetId,
            String namespaceUid,
            Map<String, Object?>? previewRollout,
          })
        >(
          context: context,
          builder: (_) => _StartWorkspaceServicesDialog(
            service: widget.service,
            target: target,
            observedNamespaceUids: observed,
          ),
        );
    if (!mounted || selection == null) return;
    await _refresh(
      select: (
        targetId: selection.targetId,
        namespaceUid: selection.namespaceUid,
      ),
    );
    final rollout = selection.previewRollout;
    if (!mounted || rollout == null) return;
    final message = switch (rollout['status']) {
      'verified' => '新版本已接管，旧端点已排空。',
      'recovered' => '新版本接管未通过，已核实旧镜像恢复服务。',
      _ => '接管或恢复状态待核实，旧镜像已保留。',
    };
    final rawHistory = rollout['imageHistory'];
    final history = rawHistory is List
        ? rawHistory.whereType<Map<Object?, Object?>>().toList(growable: false)
        : const <Map<Object?, Object?>>[];
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        constraints: const BoxConstraints(maxWidth: 480),
        title: Text('Preview · ${rollout['deployment']}'),
        content: SelectableText(
          [
            message,
            '${rollout['reason']}',
            for (final item in history)
              '${item['reference'] ?? item['id']} · ${item['result']} · ${item['reason']}',
          ].join('\n'),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('完成'),
          ),
        ],
      ),
    );
  }

  Future<void> _updatePublicNamespace(
    KubernetesTarget target,
    KubernetesNamespace namespace,
  ) async {
    final unregister =
        namespace.ownership.kind == KubernetesOwnershipKind.public;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(unregister ? '解除公共区登记' : '登记为公共区'),
        content: Text(
          unregister
              ? '解除 ${target.context} 上的 ${namespace.name} 的公共区登记？'
                    '该命名空间将失去公共区保护，原生对象和联测绑定会保留。'
              : '将 ${target.context} 上的 ${namespace.name} 登记为公共区？'
                    '工作区可使用其共享服务，GCM 会保护该命名空间免受工作区写入与回收。',
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: unregister
                ? FilledButton.styleFrom(
                    backgroundColor: GcmColors.destructive(dialogContext),
                    foregroundColor: Theme.of(dialogContext)
                        .colorScheme
                        .onError,
                  )
                : null,
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(unregister ? '确认解除' : '确认登记'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() {
      _updatingPublic = true;
      _error = null;
    });
    try {
      final update = unregister
          ? widget.service.unregisterPublicNamespace
          : widget.service.registerPublicNamespace;
      await update(
        targetId: target.id,
        namespace: namespace.name,
        namespaceUid: namespace.uid,
      );
      if (!mounted) return;
      await _refresh(
        select: (targetId: target.id, namespaceUid: namespace.uid),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error is GcmException
            ? [error.message, ?error.hint].join('\n')
            : '更新公共区登记失败，请刷新重试。';
      });
    } finally {
      if (mounted) setState(() => _updatingPublic = false);
    }
  }

  Future<void> _loadResources(
    KubernetesTarget target,
    List<KubernetesNamespace> namespaces,
    int revision,
  ) async {
    for (var start = 0; start < namespaces.length; start += 4) {
      if (!mounted || revision != _revision) return;
      await Future.wait(
        namespaces
            .skip(start)
            .take(4)
            .map((namespace) => _loadNamespace(target, namespace, revision)),
      );
    }
  }

  Future<void> _loadRuntime(int revision) async {
    final service = widget.containers;
    if (service == null) return;
    try {
      final runtime = await service.readRuntimeContainers();
      if (!mounted || revision != _revision) return;
      setState(
        () =>
            _runtime = runtime.where((item) => item.kubernetesManaged).toList(),
      );
    } catch (_) {
      if (!mounted || revision != _revision) return;
      setState(() => _runtimeError = '读取运行时容器失败，原生 Kubernetes 清单仍可用。');
    }
  }

  Future<void> _loadNamespace(
    KubernetesTarget target,
    KubernetesNamespace namespace,
    int revision,
  ) async {
    try {
      final snapshot = await widget.service.listResources(
        namespace.name,
        expectedTargetId: target.id,
        expectedNamespaceUid: namespace.uid,
      );
      if (!mounted || revision != _revision) return;
      setState(() {
        _resources[namespace.uid] = snapshot.resources;
        _pendingNamespaces.remove(namespace.uid);
      });
    } catch (error) {
      if (!mounted || revision != _revision) return;
      setState(() {
        _pendingNamespaces.remove(namespace.uid);
        _namespaceErrors[namespace.uid] = error is GcmException
            ? [error.message, ?error.hint].join('\n')
            : '读取资源失败，请刷新重试。';
      });
    }
  }

  void _showError(int revision, Object error) {
    if (!mounted || revision != _revision) return;
    setState(() {
      _loading = false;
      _target = null;
      _namespaces = [];
      _selected = null;
      _resources.clear();
      _namespaceErrors.clear();
      _pendingNamespaces.clear();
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
    final canWrite = target != null && widget.service.canStartWorkspaceServices;
    final busy = _loading || _updatingPublic;
    final isPublic = selected?.ownership.kind == KubernetesOwnershipKind.public;
    void openTests({
      String? workspace,
      String? runId,
      bool recordsOnly = false,
    }) => showDialog<void>(
      context: context,
      builder: (_) => KubernetesTestDialog(
        service: widget.service,
        target: target!,
        workspace: workspace ?? selected?.ownership.workspacePath,
        initialRunId: runId,
        recordsOnly: recordsOnly,
        observedNamespaceUids: {
          for (final namespace in _namespaces) namespace.name: namespace.uid,
        },
      ),
    );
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
                tooltip: '联测组',
                onPressed: !busy && canWrite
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
                icon: const Icon(
                  Icons.group_work_outlined,
                  semanticLabel: '联测组',
                ),
              ),
              if (canWrite)
                IconButton(
                  tooltip: '测试记录',
                  onPressed: busy ? null : () => openTests(recordsOnly: true),
                  icon: const Icon(Icons.history),
                ),
              IconButton(
                tooltip: '刷新',
                onPressed: busy ? null : _refresh,
                icon: const Icon(Icons.refresh, semanticLabel: '刷新'),
              ),
            ],
          ),
          if (target != null)
            SelectableText(
              '${target.context} · ${target.server}',
              style: monoTextStyle(context),
            ),
          if (canWrite) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  onPressed: busy
                      ? null
                      : () => _startWorkspaceServices(target),
                  child: const Text('启动工作区服务'),
                ),
                Tooltip(
                  message: '运行工作区测试',
                  child: OutlinedButton(
                    onPressed: busy ? null : openTests,
                    child: const Text('运行工作区测试'),
                  ),
                ),
                if (selected != null &&
                    (isPublic ||
                        selected.phase == 'Active' &&
                            selected.ownership.kind ==
                                KubernetesOwnershipKind.unassociated))
                  OutlinedButton(
                    onPressed: busy
                        ? null
                        : () => _updatePublicNamespace(target, selected),
                    child: Text(isPublic ? '解除公共区登记' : '登记为公共区'),
                  ),
              ],
            ),
          ],
          if (busy) const LinearProgressIndicator(),
          if (_error case final error?)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      error,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: busy ? null : _refresh,
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          if (target != null && _namespaces.isEmpty && !_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('暂无命名空间'),
            ),
          if (target != null &&
              (_namespaces.isNotEmpty ||
                  _runtime.isNotEmpty ||
                  _runtimeError != null))
            Expanded(
              child: KubernetesInventoryBrowser(
                key: ValueKey(target.id),
                namespaces: _namespaces,
                layout: widget.layout,
                targetId: target.id,
                service: widget.service,
                runtime: _runtime,
                runtimeError: _runtimeError,
                onOpenTestRecord: (workspace, runId) => openTests(
                  workspace: workspace,
                  runId: runId,
                  recordsOnly: true,
                ),
                onOpenContainer: widget.onOpenContainer,
                onRefresh: _refresh,
                resources: _resources,
                pending: _pendingNamespaces,
                errors: _namespaceErrors,
                selectedNamespace: selected,
                onSelectNamespace: (namespace) =>
                    setState(() => _selected = namespace),
              ),
            ),
        ],
      ),
    );
  }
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
        previewRollout: deployment.previewRollout,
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

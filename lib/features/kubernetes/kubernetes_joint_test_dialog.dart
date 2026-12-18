import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/errors.dart';
import '../../services/kubernetes_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/text.dart';

class KubernetesJointTestDialog extends StatefulWidget {
  const KubernetesJointTestDialog({
    super.key,
    required this.service,
    required this.target,
    required this.namespaces,
    this.workspace,
  });

  final KubernetesService service;
  final KubernetesTarget? target;
  final List<KubernetesNamespace> namespaces;
  final String? workspace;

  @override
  State<KubernetesJointTestDialog> createState() =>
      _KubernetesJointTestDialogState();
}

class _KubernetesJointTestDialogState extends State<KubernetesJointTestDialog> {
  Timer? _timer;
  String? _selected;
  List<String>? _groups;
  JointTestStatus? _status;
  String? _error;
  bool _loading = false;
  bool _binding = false;
  bool _mutating = false;

  bool get _busy => _loading || _binding || _mutating;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (_selected != null && !_binding && !_mutating) unawaited(_refresh());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh({String? select}) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      if (select != null && select != _selected) {
        _selected = select;
        _status = null;
      }
    });
    try {
      final groups = await widget.service.listJointTestGroups();
      if (!mounted) return;
      final name = groups.contains(_selected) ? _selected : groups.firstOrNull;
      if (name != _selected) {
        _status = null;
      }
      setState(() {
        _groups = groups;
        _selected = name;
      });
      final status = name == null
          ? null
          : await widget.service.jointTestStatus(name);
      if (mounted) {
        setState(() {
          _status = status;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _status = null;
          _error = _message(error);
        });
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _bind(KubernetesTarget target) async {
    setState(() => _binding = true);
    try {
      final group = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (context) => _BindMemberDialog(
          service: widget.service,
          target: target,
          namespaces: widget.namespaces,
          group: _selected,
          workspace: widget.workspace,
        ),
      );
      if (mounted && group != null) await _refresh(select: group);
    } finally {
      if (mounted) setState(() => _binding = false);
    }
  }

  Future<void> _deleteGroup(String group) async {
    if (_busy) return;
    setState(() => _mutating = true);
    var deleted = false;
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          scrollable: true,
          constraints: const BoxConstraints(maxWidth: 480),
          title: const Text('删除联测组'),
          content: Text('确认删除联测组「$group」？此操作仅删除联测绑定记录，不会删除 Kubernetes 资源。'),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: GcmColors.destructive(dialogContext),
                foregroundColor: Theme.of(dialogContext).colorScheme.onError,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('确认删除'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
      setState(() => _error = null);
      await widget.service.deleteJointTest(group);
      deleted = true;
      if (!mounted) return;
      setState(() {
        _selected = null;
        _status = null;
      });
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _mutating = false);
    }
    if (mounted && deleted) await _refresh();
  }

  Future<void> _unbindMember(String group, String directory) async {
    if (_busy) return;
    setState(() => _mutating = true);
    var unbound = false;
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          scrollable: true,
          constraints: const BoxConstraints(maxWidth: 480),
          title: const Text('解绑联测成员'),
          content: Text(
            '确认从联测组「$group」解绑工作区目录 $directory？\n'
            '若该工作区绑定了多个 Service，将一并解绑；若为最后一个成员，联测组将被移除。',
          ),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: GcmColors.destructive(dialogContext),
                foregroundColor: Theme.of(dialogContext).colorScheme.onError,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('确认解绑'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
      setState(() => _error = null);
      await widget.service.unbindJointTest(group: group, directory: directory);
      unbound = true;
      if (!mounted) return;
      setState(() => _status = null);
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _mutating = false);
    }
    if (mounted && unbound) await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final groups = _groups;
    final status = _status;
    final target = widget.target;
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_mutating,
      child: AlertDialog(
        constraints: const BoxConstraints(maxWidth: 480),
        insetPadding: const EdgeInsets.all(24),
        scrollable: true,
        title: const Text('Kubernetes 联测组'),
        content: SizedBox(
          width: 432,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (groups != null && groups.isEmpty) const Text('暂无联测组'),
              if (groups != null && groups.isNotEmpty)
                Row(
                  children: [
                    Expanded(
                      child: DropdownButton<String>(
                        isExpanded: true,
                        value: groups.contains(_selected) ? _selected : null,
                        items: [
                          for (final name in groups)
                            DropdownMenuItem(
                              value: name,
                              child: Tooltip(
                                message: name,
                                child: Text(
                                  name,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                        ],
                        onChanged: _busy
                            ? null
                            : (name) => _refresh(select: name),
                      ),
                    ),
                    if (_selected case final selected?
                        when groups.contains(selected)) ...[
                      const SizedBox(width: 8),
                      Tooltip(
                        message: '删除联测组',
                        child: TextButton(
                          style: TextButton.styleFrom(
                            foregroundColor: GcmColors.destructive(context),
                          ),
                          onPressed: _busy
                              ? null
                              : () => _deleteGroup(selected),
                          child: const Text('删除'),
                        ),
                      ),
                    ],
                  ],
                ),
              if ((_loading || _mutating) && status == null)
                const LinearProgressIndicator(),
              if (_error case final error?)
                SelectableText(
                  error,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              if (status != null) ...[
                const SizedBox(height: 12),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    status.ready ? '联测组就绪' : '联测组等待',
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                for (final entry in status.members)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SelectableText(
                          '${entry.member.namespace}/${entry.member.service}',
                          style: monoTextStyle(context),
                        ),
                        if (entry.member.directory case final directory?)
                          SelectableText(
                            directory,
                            style: monoTextStyle(context),
                          )
                        else
                          Text(
                            entry.member.ownership == JointTestOwnership.public
                                ? '共享依赖 · 公共区'
                                : '共享依赖 · 未关联',
                          ),
                        Row(
                          children: [
                            StateDot(
                              state: switch (entry.reason) {
                                JointTestReason.ready => 'ready',
                                JointTestReason.observationUnavailable =>
                                  'unknown',
                                _ => 'starting',
                              },
                            ),
                            const SizedBox(width: 8),
                            Expanded(child: Text(_reasonLabel(entry.reason))),
                            if (entry.member.directory case final directory?)
                              TextButton(
                                style: TextButton.styleFrom(
                                  foregroundColor: GcmColors.destructive(
                                    context,
                                  ),
                                ),
                                onPressed: _busy
                                    ? null
                                    : () => _unbindMember(
                                        status.group.name,
                                        directory,
                                      ),
                                child: const Text('解绑'),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _mutating ? null : () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
          IconButton(
            onPressed: _busy ? null : _refresh,
            tooltip: '刷新联测状态',
            icon: const Icon(Icons.refresh),
          ),
          if (target != null)
            FilledButton(
              onPressed: _busy ? null : () => _bind(target),
              child: const Text('绑定成员'),
            ),
        ],
      ),
    );
  }
}

class _BindMemberDialog extends StatefulWidget {
  const _BindMemberDialog({
    required this.service,
    required this.target,
    required this.namespaces,
    this.group,
    this.workspace,
  });

  final KubernetesService service;
  final KubernetesTarget target;
  final List<KubernetesNamespace> namespaces;
  final String? group;
  final String? workspace;

  @override
  State<_BindMemberDialog> createState() => _BindMemberDialogState();
}

class _BindMemberDialogState extends State<_BindMemberDialog> {
  late final _group = TextEditingController(text: widget.group);
  final _service = TextEditingController();
  late final _directory = TextEditingController(text: widget.workspace);
  final _manifest = TextEditingController();
  KubernetesNamespace? _namespace;
  bool _shared = false;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _group.dispose();
    _service.dispose();
    _directory.dispose();
    _manifest.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final group = await widget.service.bindJointTestMember(
        group: _group.text.trim(),
        targetId: widget.target.id,
        service: _service.text.trim(),
        directory: _shared ? null : _directory.text.trim(),
        manifest: _shared ? null : _manifest.text.trim(),
        namespace: _shared ? _namespace?.name : null,
        namespaceUid: _shared ? _namespace?.uid : null,
      );
      if (mounted) Navigator.of(context).pop(group.name);
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = _message(error);
          _saving = false;
        });
      }
    }
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    bool last = false,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      controller: controller,
      enabled: !_saving,
      autofocus: controller == _group,
      textInputAction: last ? TextInputAction.done : TextInputAction.next,
      onSubmitted: last ? (_) => _save() : null,
      decoration: InputDecoration(labelText: label),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final sharedNamespaces = widget.namespaces.where(
      (ns) =>
          ns.phase == 'Active' &&
          (ns.ownership.kind == KubernetesOwnershipKind.public ||
              ns.ownership.kind == KubernetesOwnershipKind.unassociated),
    );
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        constraints: const BoxConstraints(maxWidth: 480),
        insetPadding: const EdgeInsets.all(24),
        scrollable: true,
        title: const Text('绑定联测成员'),
        content: SizedBox(
          width: 432,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              _field(_group, '联测组名称'),
              _field(_service, 'Service 名称'),
              if (sharedNamespaces.isNotEmpty)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('绑定既有共享依赖'),
                  value: _shared,
                  onChanged: _saving
                      ? null
                      : (value) => setState(() => _shared = value!),
                ),
              if (_shared)
                DropdownButtonFormField<KubernetesNamespace>(
                  initialValue: _namespace,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: '命名空间'),
                  items: [
                    for (final ns in sharedNamespaces)
                      DropdownMenuItem(
                        value: ns,
                        child: Text(ns.name, overflow: TextOverflow.ellipsis),
                      ),
                  ],
                  onChanged: _saving
                      ? null
                      : (ns) => setState(() => _namespace = ns),
                )
              else ...[
                _field(_directory, '工作区管理目录'),
                _field(_manifest, '项目清单绝对路径', last: true),
              ],
              if (_saving) const LinearProgressIndicator(),
              if (_error case final error?)
                SelectableText(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _saving || (_shared && _namespace == null)
                ? null
                : _save,
            child: const Text('绑定'),
          ),
        ],
      ),
    );
  }
}

String _message(Object error) => error is GcmException
    ? [error.message, ?error.hint].join('\n')
    : '读取或保存 Kubernetes 联测记录失败。';

String _reasonLabel(JointTestReason reason) => switch (reason) {
  JointTestReason.ready => '端点就绪',
  JointTestReason.targetChanged => '当前 Kubernetes 目标已变更',
  JointTestReason.namespaceNotStarted => '等待所属工作区启动',
  JointTestReason.namespaceChanged => '原命名空间已变更或不存在',
  JointTestReason.namespaceTerminating => '命名空间尚未生效或正在删除',
  JointTestReason.ownershipChanged => '命名空间归属已变更',
  JointTestReason.serviceNotStarted => '等待 Service 启动',
  JointTestReason.serviceChanged => '原 Service 已变更或不存在',
  JointTestReason.serviceTerminating => 'Service 正在删除',
  JointTestReason.noReadyEndpoints => '暂无就绪端点',
  JointTestReason.observationUnavailable => '暂无法核实端点状态',
};

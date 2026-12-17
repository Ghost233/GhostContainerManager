import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/errors.dart';
import '../../services/kubernetes_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/text.dart' hide formatBytes;
import '../resource_browser.dart';
import 'kubernetes_inventory_container.dart';

const _failedPodReasons = <String>{
  'CrashLoopBackOff',
  'ImagePullBackOff',
  'ErrImagePull',
  'ErrImageNeverPull',
  'OOMKilled',
  'CreateContainerConfigError',
  'Evicted',
};

/// Returns whether [kind] owns child workload/Pod instances and shows `实例`.
bool kubernetesSupportsInstancesTab(KubernetesKind kind) => switch (kind) {
  KubernetesKind.deployment ||
  KubernetesKind.replicaSet ||
  KubernetesKind.job ||
  KubernetesKind.statefulSet ||
  KubernetesKind.daemonSet ||
  KubernetesKind.cronJob => true,
  _ => false,
};

/// Returns whether [kind] supports `scaleWorkload`.
bool kubernetesSupportsScale(KubernetesKind kind) =>
    kind == KubernetesKind.deployment || kind == KubernetesKind.statefulSet;

/// Returns whether [kind] supports `rolloutRestartWorkload`.
bool kubernetesSupportsRestart(KubernetesKind kind) =>
    kind == KubernetesKind.deployment ||
    kind == KubernetesKind.statefulSet ||
    kind == KubernetesKind.daemonSet;

/// Extracts a Docker runtime container ID from a Kubernetes container entry.
String? kubernetesDockerContainerId(KubernetesInventoryContainer instance) {
  final runtime = instance.runtime;
  if (runtime != null) return runtime.dockerId ?? runtime.id;
  final id = instance.native?.id;
  const prefix = 'docker://';
  if (id != null && id.startsWith(prefix) && id.length > prefix.length) {
    return id.substring(prefix.length);
  }
  return null;
}

String kubernetesOwnershipLabel(KubernetesOwnership ownership) =>
    switch (ownership.kind) {
      KubernetesOwnershipKind.workspace => '工作区 · ${ownership.workspacePath}',
      KubernetesOwnershipKind.system => '系统',
      KubernetesOwnershipKind.public => '公共区',
      KubernetesOwnershipKind.unassociated => '未关联',
    };

String kubernetesProtectionLabel(KubernetesOwnership ownership) =>
    switch (ownership.kind) {
      KubernetesOwnershipKind.system => '系统命名空间，受系统保护。',
      KubernetesOwnershipKind.public => '已登记为公共区，受工作区写入及回收保护。',
      KubernetesOwnershipKind.workspace => '按原生命名空间 UID 关联工作区，工作区操作仍需通过现有审批。',
      KubernetesOwnershipKind.unassociated => '没有已核实的工作区登记，不能作为工作区资源回收。',
    };

String kubernetesResourceStatus(KubernetesResource item) {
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

String kubernetesResourceStatusTone(KubernetesResource item) => switch (item) {
  KubernetesResource(phase: 'Failed') => 'failed',
  KubernetesResource(reason: final reason?)
      when _failedPodReasons.contains(reason) =>
    'failed',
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

/// Formats decoded Kubernetes JSON maps/lists into readable YAML without
/// pulling in an extra serialization dependency.
String formatKubernetesYaml(Object? value, [int indent = 0]) {
  final pad = '  ' * indent;
  if (value == null) return 'null';
  if (value is bool || value is num) return '$value';
  if (value is String) return _yamlString(value, indent);
  if (value is List) {
    if (value.isEmpty) return '[]';
    final buffer = StringBuffer();
    for (var i = 0; i < value.length; i++) {
      if (i > 0) buffer.writeln();
      final item = value[i];
      if (item is Map && item.isNotEmpty) {
        final entries = item.entries.toList();
        final first = entries.first;
        buffer.write('$pad- ${_yamlKey(first.key.toString())}:');
        _writeYamlValue(buffer, first.value, indent + 2);
        for (final entry in entries.skip(1)) {
          buffer.writeln();
          buffer.write('$pad  ${_yamlKey(entry.key.toString())}:');
          _writeYamlValue(buffer, entry.value, indent + 2);
        }
      } else if (item is List && item.isNotEmpty) {
        buffer.writeln('$pad-');
        buffer.write(formatKubernetesYaml(item, indent + 1));
      } else {
        buffer.write('$pad- ${formatKubernetesYaml(item, indent + 1)}');
      }
    }
    return buffer.toString();
  }
  if (value is Map) {
    if (value.isEmpty) return '{}';
    final buffer = StringBuffer();
    var first = true;
    for (final entry in value.entries) {
      if (!first) buffer.writeln();
      first = false;
      buffer.write('$pad${_yamlKey(entry.key.toString())}:');
      _writeYamlValue(buffer, entry.value, indent + 1);
    }
    return buffer.toString();
  }
  return _yamlString(value.toString(), indent);
}

void _writeYamlValue(StringBuffer buffer, Object? value, int indent) {
  if ((value is Map && value.isNotEmpty) ||
      (value is List && value.isNotEmpty)) {
    buffer.writeln();
    buffer.write(formatKubernetesYaml(value, indent));
    return;
  }
  buffer.write(' ${formatKubernetesYaml(value, indent)}');
}

String _yamlKey(String key) =>
    RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(key) ? key : jsonEncode(key);

String _yamlString(String value, int indent) {
  if (value.isEmpty) return '""';
  if (value.contains('\n')) {
    final pad = '  ' * indent;
    final lines = value.split('\n');
    return '|\n${lines.map((line) => '$pad$line').join('\n')}';
  }
  const reserved = {'null', 'true', 'false', 'yes', 'no', 'on', 'off', '~'};
  final needsQuotes =
      reserved.contains(value.toLowerCase()) ||
      value != value.trim() ||
      RegExp(
        r'^[-?:,\[\]{}#&*!|>'
        "'"
        '"%@`]',
      ).hasMatch(value) ||
      value.contains(': ') ||
      value.contains(' #') ||
      num.tryParse(value) != null;
  return needsQuotes ? jsonEncode(value) : value;
}

String _k8sErrorMessage(Object error, String fallback) =>
    error is GcmException ? [error.message, ?error.hint].join('\n') : fallback;

/// Tabbed inspector and quick-action panel for a selected Kubernetes namespace,
/// resource, or container.
class KubernetesResourceDetail extends StatefulWidget {
  const KubernetesResourceDetail({
    super.key,
    required this.namespace,
    required this.resource,
    required this.container,
    required this.namespaceResources,
    required this.podContainers,
    required this.runtimeError,
    required this.hasSandbox,
    this.service,
    this.targetId,
    this.onOpenTestRecord,
    this.onOpenContainer,
    this.onSelectResource,
    this.onRefresh,
    this.onBack,
  });

  final KubernetesNamespace? namespace;
  final KubernetesResource? resource;
  final KubernetesInventoryContainer? container;
  final List<KubernetesResource> namespaceResources;
  final List<KubernetesInventoryContainer> podContainers;
  final String? runtimeError;
  final bool hasSandbox;
  final KubernetesService? service;
  final String? targetId;
  final void Function(String workspace, String runId)? onOpenTestRecord;
  final void Function(String containerId)? onOpenContainer;
  final ValueChanged<KubernetesResource>? onSelectResource;
  final Future<void> Function()? onRefresh;
  final VoidCallback? onBack;

  @override
  State<KubernetesResourceDetail> createState() =>
      _KubernetesResourceDetailState();
}

class _KubernetesResourceDetailState extends State<KubernetesResourceDetail> {
  bool _actionBusy = false;
  bool _promptOpen = false;

  bool get _controlsDisabled => _actionBusy || _promptOpen;

  Future<T?> _showPrompt<T>(Future<T?> Function() open) async {
    if (!mounted) return null;
    setState(() {
      _actionBusy = false;
      _promptOpen = true;
    });
    try {
      return await open();
    } finally {
      if (mounted) setState(() => _promptOpen = false);
    }
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  List<KubernetesResource> _descendants(KubernetesResource root) {
    final byUid = {
      for (final item in widget.namespaceResources) item.uid: item,
    };
    final childrenByParent = <String, List<KubernetesResource>>{};
    for (final item in widget.namespaceResources) {
      final controller = item.owners
          .where((owner) => owner.controller)
          .singleOrNull;
      final candidate = byUid[controller?.uid];
      if (controller != null &&
          candidate != null &&
          controller.apiVersion ==
              candidate.kind.apiPath.split('/').skip(2).join('/') &&
          controller.name == candidate.name &&
          controller.kind == candidate.kind.label) {
        childrenByParent.putIfAbsent(candidate.uid, () => []).add(item);
      }
    }
    final result = <KubernetesResource>[];
    final visited = <String>{root.uid};
    final queue = <String>[root.uid];
    while (queue.isNotEmpty) {
      final current = queue.removeAt(0);
      for (final child in childrenByParent[current] ?? const []) {
        if (!visited.add(child.uid)) continue;
        result.add(child);
        queue.add(child.uid);
      }
    }
    result.sort((a, b) {
      final aPod = a.kind == KubernetesKind.pod ? 0 : 1;
      final bPod = b.kind == KubernetesKind.pod ? 0 : 1;
      if (aPod != bPod) return aPod.compareTo(bPod);
      final kindOrder = a.kind.index.compareTo(b.kind.index);
      return kindOrder != 0 ? kindOrder : a.name.compareTo(b.name);
    });
    return result;
  }

  Future<({String resourceVersion, Map<String, dynamic> raw})?>
  _fetchPrecondition(
    KubernetesService service,
    KubernetesNamespace ns,
    KubernetesResource item,
  ) async {
    final fetched = await service.readResource(
      kind: item.kind,
      namespace: ns.name,
      name: item.name,
      includeSecretData: false,
      expectedTargetId: widget.targetId,
      expectedNamespaceUid: ns.uid,
    );
    final metadata = fetched.resource['metadata'];
    final uid = metadata is Map ? metadata['uid'] : null;
    final rv = metadata is Map ? metadata['resourceVersion'] : null;
    if (uid != item.uid || rv is! String || rv.isEmpty) {
      _showSnack('资源身份已变化或缺少 resourceVersion，请刷新后重试。');
      return null;
    }
    return (resourceVersion: rv, raw: fetched.resource);
  }

  Future<void> _confirmRestart(
    KubernetesService service,
    KubernetesNamespace ns,
    KubernetesResource item,
  ) async {
    if (_controlsDisabled) return;
    setState(() => _actionBusy = true);
    try {
      final precondition = await _fetchPrecondition(service, ns, item);
      if (!mounted || precondition == null) return;
      final confirmed = await _showPrompt(
        () => showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            scrollable: true,
            constraints: const BoxConstraints(maxWidth: 480),
            title: Text('重启 ${item.kind.label}'),
            content: Text(
              '确认对 ${ns.name}/${item.name} 触发滚动重启？\n'
              '此操作会更新 Pod 模板的 restartedAt 注解并重建工作负载实例。',
            ),
            actions: [
              TextButton(
                autofocus: true,
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('确认重启'),
              ),
            ],
          ),
        ),
      );
      if (!mounted || confirmed != true) return;
      setState(() => _actionBusy = true);
      await service.rolloutRestartWorkload(
        kind: item.kind,
        namespace: ns.name,
        name: item.name,
        uid: item.uid,
        resourceVersion: precondition.resourceVersion,
        expectedTargetId: widget.targetId,
        expectedNamespaceUid: ns.uid,
      );
      _showSnack('已触发重启 ${item.name}');
      await widget.onRefresh?.call();
    } catch (error) {
      _showSnack(_k8sErrorMessage(error, '重启资源失败，请刷新重试。'));
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  Future<void> _openScaleDialog(
    KubernetesService service,
    KubernetesNamespace ns,
    KubernetesResource item,
  ) async {
    if (_controlsDisabled) return;
    setState(() => _actionBusy = true);
    try {
      final precondition = await _fetchPrecondition(service, ns, item);
      if (!mounted || precondition == null) return;
      final spec = precondition.raw['spec'];
      final current = spec is Map && spec['replicas'] is int
          ? spec['replicas'] as int
          : 1;
      final next = await _showPrompt(
        () => showDialog<int>(
          context: context,
          builder: (_) => _ScaleWorkloadDialog(
            kind: item.kind.label,
            namespace: ns.name,
            name: item.name,
            initialReplicas: current,
          ),
        ),
      );
      if (!mounted || next == null) return;
      setState(() => _actionBusy = true);
      await service.scaleWorkload(
        kind: item.kind,
        namespace: ns.name,
        name: item.name,
        replicas: next,
        uid: item.uid,
        resourceVersion: precondition.resourceVersion,
        expectedTargetId: widget.targetId,
        expectedNamespaceUid: ns.uid,
      );
      _showSnack('已将 ${item.name} 副本数调整为 $next');
      await widget.onRefresh?.call();
    } catch (error) {
      _showSnack(_k8sErrorMessage(error, '调整副本数失败，请刷新重试。'));
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  Future<void> _confirmDelete(
    KubernetesService service,
    KubernetesNamespace ns,
    KubernetesResource item,
  ) async {
    if (_controlsDisabled ||
        ns.ownership.kind == KubernetesOwnershipKind.system) {
      return;
    }
    setState(() => _actionBusy = true);
    try {
      final precondition = await _fetchPrecondition(service, ns, item);
      if (!mounted || precondition == null) return;
      final confirmed = await _showPrompt(
        () => showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            scrollable: true,
            constraints: const BoxConstraints(maxWidth: 480),
            title: Text('删除 ${item.kind.label}'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('确认删除 ${ns.name}/${item.name}？此操作不可撤销。'),
                const SizedBox(height: 8),
                KeyValueRow(label: 'UID', value: item.uid, mono: true),
                KeyValueRow(
                  label: 'Version',
                  value: precondition.resourceVersion,
                  mono: true,
                ),
              ],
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
                child: const Text('确认删除'),
              ),
            ],
          ),
        ),
      );
      if (!mounted || confirmed != true) return;
      setState(() => _actionBusy = true);
      await service.deleteResource(
        kind: item.kind,
        namespace: ns.name,
        name: item.name,
        uid: item.uid,
        resourceVersion: precondition.resourceVersion,
        expectedTargetId: widget.targetId,
        expectedNamespaceUid: ns.uid,
      );
      _showSnack('已删除 ${item.name}');
      await widget.onRefresh?.call();
    } catch (error) {
      _showSnack(_k8sErrorMessage(error, '删除资源失败，请刷新重试。'));
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  Future<void> _openCleanupTerminalPods(
    KubernetesService service,
    KubernetesNamespace ns,
  ) async {
    if (_controlsDisabled ||
        ns.ownership.kind == KubernetesOwnershipKind.system) {
      return;
    }
    setState(() => _actionBusy = true);
    try {
      final preview = await service.cleanupTerminalPods(
        namespace: ns.name,
        dryRun: true,
        expectedTargetId: widget.targetId,
        expectedNamespaceUid: ns.uid,
      );
      if (!mounted) return;
      final approved = await _showPrompt(
        () => showDialog<List<String>>(
          context: context,
          builder: (_) => _CleanupTerminalPodsDialog(
            namespace: ns.name,
            candidates: preview.candidates,
            skipped: preview.skipped,
          ),
        ),
      );
      if (!mounted || approved == null || approved.isEmpty) return;
      setState(() => _actionBusy = true);
      final result = await service.cleanupTerminalPods(
        namespace: ns.name,
        dryRun: false,
        approvedUids: approved,
        expectedTargetId: widget.targetId,
        expectedNamespaceUid: ns.uid,
      );
      final skippedNote = result.skipped.isEmpty
          ? ''
          : '，跳过 ${result.skipped.length} 个';
      _showSnack('已清理 ${result.deletedUids.length} 个终态 Pod$skippedNote');
      await widget.onRefresh?.call();
    } catch (error) {
      _showSnack(_k8sErrorMessage(error, '清理终态 Pod 失败，请刷新重试。'));
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  List<Widget> _buildActions(BuildContext context) {
    final ns = widget.namespace;
    final item = widget.resource;
    final instance = widget.container;
    final service = widget.service;
    final actions = <Widget>[];
    if (instance != null) {
      final cid = kubernetesDockerContainerId(instance);
      if (widget.onOpenContainer != null && cid != null) {
        actions.add(
          OutlinedButton.icon(
            onPressed: () => widget.onOpenContainer!(cid),
            icon: const Icon(Icons.open_in_new, size: 16),
            label: const Text('在容器中打开'),
          ),
        );
      }
      return actions;
    }
    if (service == null || ns == null) return actions;
    final isSystem = ns.ownership.kind == KubernetesOwnershipKind.system;
    if (item == null) {
      actions.add(
        Tooltip(
          message: isSystem
              ? '系统命名空间受保护，不可清理'
              : '预览并清理 Succeeded / Failed / Evicted Pod',
          child: OutlinedButton(
            onPressed: isSystem || _controlsDisabled
                ? null
                : () => _openCleanupTerminalPods(service, ns),
            child: const Text('清理终态 Pod'),
          ),
        ),
      );
      return actions;
    }
    if (kubernetesSupportsRestart(item.kind)) {
      actions.add(
        Tooltip(
          message: isSystem ? '系统命名空间中的资源受保护，不可重启' : '滚动重启工作负载',
          child: OutlinedButton(
            onPressed: isSystem || _controlsDisabled
                ? null
                : () => _confirmRestart(service, ns, item),
            child: const Text('重启'),
          ),
        ),
      );
    }
    if (kubernetesSupportsScale(item.kind)) {
      actions.add(
        Tooltip(
          message: isSystem ? '系统命名空间中的资源受保护，不可扩缩容' : '调整副本数',
          child: OutlinedButton(
            onPressed: isSystem || _controlsDisabled
                ? null
                : () => _openScaleDialog(service, ns, item),
            child: const Text('扩缩容'),
          ),
        ),
      );
    }
    actions.add(
      Tooltip(
        message: isSystem ? '系统命名空间中的资源受保护，不可删除' : '删除资源',
        child: OutlinedButton(
          style: OutlinedButton.styleFrom(
            foregroundColor: GcmColors.destructive(context),
          ),
          onPressed: isSystem || _controlsDisabled
              ? null
              : () => _confirmDelete(service, ns, item),
          child: const Text('删除'),
        ),
      ),
    );
    return actions;
  }

  Widget _buildOverview(BuildContext context) {
    final ns = widget.namespace;
    final item = widget.resource;
    final instance = widget.container;
    final workspace = ns?.ownership.workspacePath;
    final runId = item?.testRunId;
    final runtimeLabels = instance?.runtime?.labels;

    final children = <Widget>[];
    if (ns != null) {
      if (item != null) {
        children.add(KeyValueRow(label: '命名空间', value: ns.name, mono: true));
      }
      children.add(
        KeyValueRow(label: '归属', value: kubernetesOwnershipLabel(ns.ownership)),
      );
      children.add(
        KeyValueRow(
          label: '保护依据',
          value: kubernetesProtectionLabel(ns.ownership),
        ),
      );
    } else {
      children.add(const KeyValueRow(label: '归属', value: '原生 Pod UID 未核实'));
      if (runtimeLabels?['io.kubernetes.pod.namespace'] case final label?) {
        children.add(KeyValueRow(label: '运行时命名空间标签', value: label, mono: true));
      }
      if (runtimeLabels?['io.kubernetes.pod.uid'] case final uid?) {
        children.add(
          KeyValueRow(
            label: '运行时 Pod UID 标签',
            value: uid,
            mono: true,
            copyable: true,
          ),
        );
      }
    }

    if (instance != null) {
      children.add(
        KeyValueRow(
          label: '状态',
          value: instance.status,
          valueColor: instance.abnormal ? GcmColors.stateFailed(context) : null,
        ),
      );
      if (instance.id case final id?) {
        children.add(
          KeyValueRow(label: '容器 ID', value: id, mono: true, copyable: true),
        );
      }
      if ((instance.native?.image ?? instance.runtime?.image)
          case final image?) {
        children.add(
          KeyValueRow(label: '镜像', value: image, mono: true, copyable: true),
        );
      }
      if (item != null) {
        children.add(
          KeyValueRow(
            label: 'Pod UID',
            value: item.uid,
            mono: true,
            copyable: true,
          ),
        );
      }
      if (instance.sandbox) {
        children.add(
          const KeyValueRow(label: '类型依据', value: 'Docker 的 Kubernetes 沙箱标签'),
        );
      }
    } else if (item != null) {
      final status = kubernetesResourceStatus(item);
      children.add(
        KeyValueRow(label: '状态', value: status.isEmpty ? '未报告' : status),
      );
      children.add(
        KeyValueRow(label: 'UID', value: item.uid, mono: true, copyable: true),
      );
      for (final owner in item.owners) {
        children.add(
          KeyValueRow(
            label: owner.controller ? '控制器' : '所有者',
            value: '${owner.kind} ${owner.name}',
            mono: true,
          ),
        );
      }
      for (final owner in item.owners) {
        children.add(
          KeyValueRow(
            label: '${owner.kind} UID',
            value: owner.uid,
            mono: true,
            copyable: true,
          ),
        );
      }
      if (item.kind == KubernetesKind.secret) {
        children.add(
          const KeyValueRow(label: '敏感数据', value: 'Secret 数据默认已脱敏，不会显示明文。'),
        );
      }
      if (item.kind == KubernetesKind.pod) {
        children.add(
          KeyValueRow(
            label: '沙箱',
            value: widget.hasSandbox
                ? '已核实，可展开 Pod 查看。'
                : widget.runtimeError ?? '不可用 · 运行时未报告有原生归属证据的沙箱。',
          ),
        );
      }
    } else if (ns != null) {
      children.add(KeyValueRow(label: '状态', value: ns.phase ?? '未报告'));
      children.add(
        KeyValueRow(label: 'UID', value: ns.uid, mono: true, copyable: true),
      );
    }

    final podLinks = <Widget>[];
    if (instance == null &&
        item?.kind == KubernetesKind.pod &&
        widget.podContainers.isNotEmpty) {
      for (final entry in widget.podContainers) {
        final cid = kubernetesDockerContainerId(entry);
        podLinks.add(
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              entry.sandbox
                  ? Icons.shield_outlined
                  : Icons.inventory_2_outlined,
              size: 18,
            ),
            title: Text(
              entry.name,
              style: monoTextStyle(context),
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text('${entry.kind} · ${entry.status}'),
            trailing: widget.onOpenContainer != null && cid != null
                ? TextButton.icon(
                    onPressed: () => widget.onOpenContainer!(cid),
                    icon: const Icon(Icons.open_in_new, size: 15),
                    label: const Text('在容器中打开'),
                  )
                : null,
          ),
        );
      }
    }

    final namespaceCounts = <KubernetesKind, int>{};
    if (ns != null && item == null && instance == null) {
      for (final resource in widget.namespaceResources) {
        namespaceCounts.update(
          resource.kind,
          (value) => value + 1,
          ifAbsent: () => 1,
        );
      }
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        SectionCard(
          title: '基本信息',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          ),
        ),
        if (podLinks.isNotEmpty) ...[
          const SizedBox(height: 12),
          SectionCard(
            title: '容器列表',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: podLinks,
            ),
          ),
        ],
        if (namespaceCounts.isNotEmpty) ...[
          const SizedBox(height: 12),
          SectionCard(
            title: '资源统计',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final kind in KubernetesKind.values)
                  if (namespaceCounts[kind] case final count?)
                    KeyValueRow(label: kind.label, value: '$count'),
              ],
            ),
          ),
        ],
        if (workspace != null &&
            runId != null &&
            widget.onOpenTestRecord != null) ...[
          const SizedBox(height: 12),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton(
              onPressed: () => widget.onOpenTestRecord!(workspace, runId),
              child: const Text('查看关联测试记录'),
            ),
          ),
        ],
      ],
    );
  }

  List<String> _containerNamesFor(KubernetesResource pod) {
    final names = <String>{};
    for (final c in pod.containers) {
      if (!c.historical) names.add(c.name);
    }
    for (final c in widget.podContainers) {
      if (!c.sandbox && !c.historical) names.add(c.name);
    }
    for (final c in pod.containers) {
      names.add(c.name);
    }
    return names.toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final ns = widget.namespace;
    final item = widget.resource;
    final instance = widget.container;
    final title = instance?.name ?? item?.name ?? ns!.name;
    final subtitle = instance?.kind ?? item?.kind.label ?? '命名空间';
    final status = item == null ? '' : kubernetesResourceStatus(item);
    final Widget? leading = instance != null
        ? Icon(
            instance.sandbox
                ? Icons.shield_outlined
                : Icons.inventory_2_outlined,
            size: 18,
          )
        : item != null && status.isNotEmpty
        ? StateDot(state: kubernetesResourceStatusTone(item))
        : null;

    final tabs = <DetailTab>[
      DetailTab(label: '概览', child: _buildOverview(context)),
    ];

    if (instance != null && item != null && ns != null) {
      if (!instance.sandbox) {
        tabs.add(
          DetailTab(
            label: '日志',
            child: _KubernetesLogTab(
              service: widget.service,
              targetId: widget.targetId,
              namespace: ns,
              pod: item,
              containerNames: _containerNamesFor(item),
              initialContainer: instance.name,
              initialPrevious: instance.historical,
            ),
          ),
        );
      }
      tabs.add(
        DetailTab(
          label: '事件',
          child: _KubernetesEventsTab(
            service: widget.service,
            targetId: widget.targetId,
            namespace: ns,
            resource: item,
          ),
        ),
      );
    } else if (item != null && ns != null) {
      if (kubernetesSupportsInstancesTab(item.kind)) {
        final descendants = _descendants(item);
        tabs.add(
          DetailTab(
            label: '实例',
            badge: descendants.length,
            child: _KubernetesInstancesTab(
              instances: descendants,
              onSelect: widget.onSelectResource,
            ),
          ),
        );
      }
      if (item.kind == KubernetesKind.pod) {
        tabs.add(
          DetailTab(
            label: '日志',
            child: _KubernetesLogTab(
              service: widget.service,
              targetId: widget.targetId,
              namespace: ns,
              pod: item,
              containerNames: _containerNamesFor(item),
            ),
          ),
        );
      }
      tabs.add(
        DetailTab(
          label: '事件',
          child: _KubernetesEventsTab(
            service: widget.service,
            targetId: widget.targetId,
            namespace: ns,
            resource: item,
          ),
        ),
      );
      tabs.add(
        DetailTab(
          label: 'YAML/详情',
          child: _KubernetesYamlTab(
            service: widget.service,
            targetId: widget.targetId,
            namespace: ns,
            resource: item,
          ),
        ),
      );
    } else if (ns != null) {
      tabs.add(
        DetailTab(
          label: '事件',
          child: _KubernetesEventsTab(
            service: widget.service,
            targetId: widget.targetId,
            namespace: ns,
          ),
        ),
      );
    }

    return DetailTabScaffold(
      title: title,
      subtitle: subtitle,
      leading: leading,
      actions: _buildActions(context),
      headerBottom: _actionBusy ? const LinearProgressIndicator() : null,
      onBack: widget.onBack,
      showBack: widget.onBack != null,
      backLabel: '返回资源列表',
      tabs: tabs,
    );
  }
}

class _KubernetesInstancesTab extends StatelessWidget {
  const _KubernetesInstancesTab({required this.instances, this.onSelect});

  final List<KubernetesResource> instances;
  final ValueChanged<KubernetesResource>? onSelect;

  @override
  Widget build(BuildContext context) {
    if (instances.isEmpty) {
      return const Center(child: Text('暂无关联实例'));
    }
    return ListView.separated(
      padding: const EdgeInsets.all(16),
      itemCount: instances.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final item = instances[index];
        final status = kubernetesResourceStatus(item);
        return ListTile(
          dense: true,
          leading: StateDot(state: kubernetesResourceStatusTone(item)),
          title: Text(
            item.name,
            style: monoTextStyle(context),
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            status.isEmpty ? item.kind.label : '${item.kind.label} · $status',
          ),
          trailing: onSelect == null
              ? null
              : const Icon(Icons.chevron_right, size: 18),
          onTap: onSelect == null ? null : () => onSelect!(item),
        );
      },
    );
  }
}

class _KubernetesLogTab extends StatefulWidget {
  const _KubernetesLogTab({
    required this.service,
    required this.targetId,
    required this.namespace,
    required this.pod,
    required this.containerNames,
    this.initialContainer,
    this.initialPrevious = false,
  });

  final KubernetesService? service;
  final String? targetId;
  final KubernetesNamespace namespace;
  final KubernetesResource pod;
  final List<String> containerNames;
  final String? initialContainer;
  final bool initialPrevious;

  @override
  State<_KubernetesLogTab> createState() => _KubernetesLogTabState();
}

class _KubernetesLogTabState extends State<_KubernetesLogTab> {
  static const _tailOptions = <int?>[50, 100, 200, 500, 1000, null];
  final _searchController = TextEditingController();
  String? _container;
  int? _tail = 200;
  late bool _previous = widget.initialPrevious;
  bool _timestamps = false;
  String _query = '';
  bool _loading = false;
  String? _error;
  String _logs = '';
  int _requestId = 0;

  List<String> get _options {
    final names = <String>[...widget.containerNames];
    if (widget.initialContainer case final initial?
        when initial.isNotEmpty && !names.contains(initial)) {
      names.insert(0, initial);
    }
    return names;
  }

  @override
  void initState() {
    super.initState();
    final options = _options;
    if (widget.initialContainer case final initial?
        when options.contains(initial)) {
      _container = initial;
    } else if (options.isNotEmpty) {
      _container = options.first;
    }
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant _KubernetesLogTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pod.uid != widget.pod.uid ||
        oldWidget.namespace.uid != widget.namespace.uid ||
        oldWidget.initialContainer != widget.initialContainer) {
      final options = _options;
      _container =
          widget.initialContainer != null &&
              options.contains(widget.initialContainer)
          ? widget.initialContainer
          : options.firstOrNull;
      _previous = widget.initialPrevious;
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final service = widget.service;
    if (service == null) return;
    final request = ++_requestId;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final selected = _options.contains(_container) ? _container : null;
      final result = await service.readPodLog(
        namespace: widget.namespace.name,
        pod: widget.pod.name,
        container: selected,
        tailLines: _tail,
        previous: _previous,
        timestamps: _timestamps,
        expectedTargetId: widget.targetId,
        expectedNamespaceUid: widget.namespace.uid,
      );
      if (!mounted || request != _requestId) return;
      setState(() {
        _logs = result.logs;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || request != _requestId) return;
      setState(() {
        _error = _k8sErrorMessage(error, '读取 Pod 日志失败。');
        _loading = false;
      });
    }
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(content: Text('已复制日志'), duration: Duration(seconds: 1)),
      );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.service == null) {
      return const Center(child: Text('当前未连接 Kubernetes 服务，无法读取日志。'));
    }
    final theme = Theme.of(context);
    final options = _options;
    final selectedContainer = options.contains(_container) ? _container : null;
    final lines = _logs.isEmpty ? const <String>[] : _logs.split('\n');
    final filtered = _query.isEmpty
        ? lines
        : lines.where((line) => line.toLowerCase().contains(_query)).toList();
    final displayed = filtered.join('\n');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (options.isNotEmpty)
                DropdownButton<String>(
                  key: const Key('k8s-log-container-picker'),
                  value: selectedContainer,
                  isDense: true,
                  items: [
                    for (final name in options)
                      DropdownMenuItem(value: name, child: Text(name)),
                  ],
                  onChanged: _loading
                      ? null
                      : (value) {
                          if (value == null || value == _container) return;
                          setState(() => _container = value);
                          unawaited(_load());
                        },
                ),
              DropdownButton<int?>(
                key: const Key('k8s-log-tail-picker'),
                value: _tail,
                isDense: true,
                items: [
                  for (final option in _tailOptions)
                    DropdownMenuItem(
                      value: option,
                      child: Text(option == null ? '全部行' : '最近 $option 行'),
                    ),
                ],
                onChanged: _loading
                    ? null
                    : (value) {
                        setState(() => _tail = value);
                        unawaited(_load());
                      },
              ),
              FilterChip(
                label: const Text('上次实例'),
                selected: _previous,
                onSelected: _loading
                    ? null
                    : (value) {
                        setState(() => _previous = value);
                        unawaited(_load());
                      },
              ),
              FilterChip(
                label: const Text('时间戳'),
                selected: _timestamps,
                onSelected: _loading
                    ? null
                    : (value) {
                        setState(() => _timestamps = value);
                        unawaited(_load());
                      },
              ),
              SizedBox(
                width: 200,
                child: TextField(
                  controller: _searchController,
                  decoration: InputDecoration(
                    labelText: '搜索日志',
                    isDense: true,
                    prefixIcon: const Icon(Icons.search, size: 16),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '清空日志搜索',
                            icon: const Icon(Icons.close, size: 16),
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _query = '');
                            },
                          ),
                  ),
                  onChanged: (value) =>
                      setState(() => _query = value.trim().toLowerCase()),
                ),
              ),
              if (_query.isNotEmpty)
                Text(
                  '${filtered.length}/${lines.length}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: GcmColors.textSecondary(context),
                  ),
                ),
              IconButton(
                tooltip: '复制日志',
                onPressed: displayed.isEmpty ? null : () => _copy(displayed),
                icon: const Icon(Icons.copy, size: 18),
              ),
              IconButton(
                tooltip: '刷新日志',
                onPressed: _loading ? null : _load,
                icon: const Icon(Icons.refresh, size: 18),
              ),
            ],
          ),
        ),
        if (_loading) const LinearProgressIndicator(),
        Expanded(
          child: _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SelectableText(
                          _error!,
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                        const SizedBox(height: 8),
                        OutlinedButton(
                          onPressed: _load,
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  ),
                )
              : filtered.isEmpty
              ? Center(
                  child: Text(
                    _loading
                        ? '正在读取日志…'
                        : _query.isNotEmpty
                        ? '没有匹配的日志行'
                        : '当前日志为空',
                  ),
                )
              : SelectionArea(
                  child: ListView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                    itemCount: filtered.length,
                    itemBuilder: (context, index) =>
                        Text(filtered[index], style: monoTextStyle(context)),
                  ),
                ),
        ),
      ],
    );
  }
}

class _KubernetesEventsTab extends StatefulWidget {
  const _KubernetesEventsTab({
    required this.service,
    required this.targetId,
    required this.namespace,
    this.resource,
  });

  final KubernetesService? service;
  final String? targetId;
  final KubernetesNamespace namespace;
  final KubernetesResource? resource;

  @override
  State<_KubernetesEventsTab> createState() => _KubernetesEventsTabState();
}

class _KubernetesEventsTabState extends State<_KubernetesEventsTab> {
  bool _loading = false;
  String? _error;
  List<Map<String, dynamic>> _events = const [];
  int _requestId = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant _KubernetesEventsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.namespace.uid != widget.namespace.uid ||
        oldWidget.resource?.uid != widget.resource?.uid) {
      unawaited(_load());
    }
  }

  String _timestamp(Map<String, dynamic> event) {
    final metadata = event['metadata'];
    return (event['lastTimestamp'] ??
            event['eventTime'] ??
            (metadata is Map ? metadata['creationTimestamp'] : null) ??
            event['firstTimestamp'] ??
            '')
        .toString();
  }

  Future<void> _load() async {
    final service = widget.service;
    if (service == null) return;
    final request = ++_requestId;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await service.listEvents(
        namespace: widget.namespace.name,
        involvedObjectName: widget.resource?.name,
        involvedObjectKind: widget.resource?.kind.label,
        expectedTargetId: widget.targetId,
        expectedNamespaceUid: widget.namespace.uid,
      );
      if (!mounted || request != _requestId) return;
      final objectUid = widget.resource?.uid;
      final filtered = result.events.where((event) {
        if (objectUid == null) return true;
        final involved = event['involvedObject'];
        final uid = involved is Map ? involved['uid'] : null;
        return uid is! String || uid.isEmpty || uid == objectUid;
      }).toList()..sort((a, b) => _timestamp(b).compareTo(_timestamp(a)));
      setState(() {
        _events = filtered;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || request != _requestId) return;
      setState(() {
        _error = _k8sErrorMessage(error, '读取事件失败。');
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.service == null) {
      return const Center(child: Text('当前未连接 Kubernetes 服务，无法读取事件。'));
    }
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Row(
            children: [
              Text(
                '共 ${_events.length} 条事件',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: GcmColors.textSecondary(context),
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: '刷新事件',
                onPressed: _loading ? null : _load,
                icon: const Icon(Icons.refresh, size: 18),
              ),
            ],
          ),
        ),
        if (_loading) const LinearProgressIndicator(),
        Expanded(
          child: _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SelectableText(
                          _error!,
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                        const SizedBox(height: 8),
                        OutlinedButton(
                          onPressed: _load,
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  ),
                )
              : _events.isEmpty
              ? Center(child: Text(_loading ? '正在读取事件…' : '暂无相关事件'))
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                  itemCount: _events.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final event = _events[index];
                    final type = (event['type'] ?? 'Normal').toString();
                    final reason = (event['reason'] ?? '').toString();
                    final message = (event['message'] ?? '').toString();
                    final count = event['count'];
                    final time = _timestamp(event);
                    final involved = event['involvedObject'];
                    final target = widget.resource == null && involved is Map
                        ? '${involved['kind'] ?? ''}/${involved['name'] ?? ''}'
                        : null;
                    final warning = type.toLowerCase() == 'warning';
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              StateDot(
                                state: warning ? 'warning' : 'running',
                                size: 8,
                              ),
                              Text(
                                reason.isEmpty ? type : '$type · $reason',
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                  color: warning
                                      ? GcmColors.stateColorOf(
                                          context,
                                          'warning',
                                        )
                                      : null,
                                ),
                              ),
                              if (count is int && count > 1)
                                CountBadge(count: count),
                              if (target != null && target != '/')
                                Text(target, style: monoTextStyle(context)),
                              if (time.isNotEmpty)
                                Text(
                                  time,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: GcmColors.textSecondary(context),
                                  ),
                                ),
                            ],
                          ),
                          if (message.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            SelectableText(
                              message,
                              style: theme.textTheme.bodySmall,
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _KubernetesYamlTab extends StatefulWidget {
  const _KubernetesYamlTab({
    required this.service,
    required this.targetId,
    required this.namespace,
    required this.resource,
  });

  final KubernetesService? service;
  final String? targetId;
  final KubernetesNamespace namespace;
  final KubernetesResource resource;

  @override
  State<_KubernetesYamlTab> createState() => _KubernetesYamlTabState();
}

class _KubernetesYamlTabState extends State<_KubernetesYamlTab> {
  bool _asJson = false;
  bool _loading = false;
  String? _error;
  Map<String, dynamic>? _raw;
  int _requestId = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant _KubernetesYamlTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.namespace.uid != widget.namespace.uid ||
        oldWidget.resource.uid != widget.resource.uid) {
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final service = widget.service;
    if (service == null) return;
    final request = ++_requestId;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await service.readResource(
        kind: widget.resource.kind,
        namespace: widget.namespace.name,
        name: widget.resource.name,
        includeSecretData: false,
        expectedTargetId: widget.targetId,
        expectedNamespaceUid: widget.namespace.uid,
      );
      if (!mounted || request != _requestId) return;
      setState(() {
        _raw = result.resource;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || request != _requestId) return;
      setState(() {
        _error = _k8sErrorMessage(error, '读取资源详情失败。');
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.service == null) {
      return const Center(child: Text('当前未连接 Kubernetes 服务，无法读取详情。'));
    }
    final theme = Theme.of(context);
    final raw = _raw;
    final formatted = raw == null
        ? ''
        : _asJson
        ? const JsonEncoder.withIndent('  ').convert(raw)
        : formatKubernetesYaml(raw);
    final isSecret = widget.resource.kind == KubernetesKind.secret;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ChoiceChip(
                label: const Text('YAML'),
                selected: !_asJson,
                onSelected: (_) => setState(() => _asJson = false),
              ),
              ChoiceChip(
                label: const Text('JSON'),
                selected: _asJson,
                onSelected: (_) => setState(() => _asJson = true),
              ),
              TextButton.icon(
                onPressed: formatted.isEmpty
                    ? null
                    : () async {
                        await Clipboard.setData(ClipboardData(text: formatted));
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context)
                          ..hideCurrentSnackBar()
                          ..showSnackBar(
                            SnackBar(
                              content: Text('已复制 ${_asJson ? 'JSON' : 'YAML'}'),
                              duration: const Duration(seconds: 1),
                            ),
                          );
                      },
                icon: const Icon(Icons.copy, size: 16),
                label: const Text('复制'),
              ),
              IconButton(
                tooltip: '刷新详情',
                onPressed: _loading ? null : _load,
                icon: const Icon(Icons.refresh, size: 18),
              ),
            ],
          ),
        ),
        if (isSecret)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Material(
              color: theme.colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(8),
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  children: [
                    Icon(Icons.lock_outline, size: 16),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text('Secret 的 data / stringData 字段已脱敏保护，不会显示明文。'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        if (_loading) const LinearProgressIndicator(),
        Expanded(
          child: _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SelectableText(
                          _error!,
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                        const SizedBox(height: 8),
                        OutlinedButton(
                          onPressed: _load,
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  ),
                )
              : raw == null
              ? Center(child: Text(_loading ? '正在读取详情…' : '暂无详情'))
              : SelectionArea(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                    child: Text(formatted, style: monoTextStyle(context)),
                  ),
                ),
        ),
      ],
    );
  }
}

class _ScaleWorkloadDialog extends StatefulWidget {
  const _ScaleWorkloadDialog({
    required this.kind,
    required this.namespace,
    required this.name,
    required this.initialReplicas,
  });

  final String kind;
  final String namespace;
  final String name;
  final int initialReplicas;

  @override
  State<_ScaleWorkloadDialog> createState() => _ScaleWorkloadDialogState();
}

class _ScaleWorkloadDialogState extends State<_ScaleWorkloadDialog> {
  final _form = GlobalKey<FormState>();
  late final _controller = TextEditingController(
    text: '${widget.initialReplicas}',
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _step(int delta) {
    final current = int.tryParse(_controller.text.trim()) ?? 0;
    final next = (current + delta).clamp(0, 10000);
    setState(() => _controller.text = '$next');
  }

  @override
  Widget build(BuildContext context) {
    final parsed = int.tryParse(_controller.text.trim());
    final scaleToZero = parsed == 0;
    return AlertDialog(
      scrollable: true,
      constraints: const BoxConstraints(maxWidth: 480),
      title: Text('扩缩容 ${widget.kind}'),
      content: Form(
        key: _form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${widget.namespace}/${widget.name}'),
            const SizedBox(height: 12),
            Row(
              children: [
                IconButton(
                  tooltip: '减少副本',
                  onPressed: () => _step(-1),
                  icon: const Icon(Icons.remove),
                ),
                Expanded(
                  child: TextFormField(
                    controller: _controller,
                    keyboardType: TextInputType.number,
                    style: monoTextStyle(context),
                    decoration: InputDecoration(
                      labelText: '目标副本数',
                      helperText: '当前副本数：${widget.initialReplicas}',
                    ),
                    onChanged: (_) => setState(() {}),
                    validator: (value) {
                      final count = int.tryParse((value ?? '').trim());
                      if (count == null || count < 0) return '请输入大于等于 0 的整数';
                      return null;
                    },
                  ),
                ),
                IconButton(
                  tooltip: '增加副本',
                  onPressed: () => _step(1),
                  icon: const Icon(Icons.add),
                ),
              ],
            ),
            if (scaleToZero) ...[
              const SizedBox(height: 8),
              Text(
                '缩容至 0 将停止该工作负载的全部 Pod 实例。',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: GcmColors.destructive(context)),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          style: scaleToZero
              ? FilledButton.styleFrom(
                  backgroundColor: GcmColors.destructive(context),
                  foregroundColor: Theme.of(context).colorScheme.onError,
                )
              : null,
          onPressed: () {
            if (!_form.currentState!.validate()) return;
            Navigator.of(context).pop(int.parse(_controller.text.trim()));
          },
          child: const Text('确认调整'),
        ),
      ],
    );
  }
}

class _CleanupTerminalPodsDialog extends StatefulWidget {
  const _CleanupTerminalPodsDialog({
    required this.namespace,
    required this.candidates,
    required this.skipped,
  });

  final String namespace;
  final List<KubernetesResource> candidates;
  final List<Map<String, Object?>> skipped;

  @override
  State<_CleanupTerminalPodsDialog> createState() =>
      _CleanupTerminalPodsDialogState();
}

class _CleanupTerminalPodsDialogState
    extends State<_CleanupTerminalPodsDialog> {
  late final Set<String> _selected = {
    for (final pod in widget.candidates) pod.uid,
  };

  String _skipReason(Object? reason) => switch (reason) {
    'terminating' => '正在终止',
    'protectedTestRun' => '受保留或活动测试轮次保护',
    'missingResourceVersion' => '缺少 resourceVersion',
    final value? => value.toString(),
    null => '已跳过',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      scrollable: true,
      constraints: const BoxConstraints(maxWidth: 480),
      title: Text('清理终态 Pod · ${widget.namespace}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.candidates.isEmpty)
            const Text('没有可清理的终态 Pod。')
          else ...[
            Text('已找到 ${widget.candidates.length} 个可清理的终态 Pod，请核对后确认：'),
            const SizedBox(height: 8),
            for (final pod in widget.candidates)
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                value: _selected.contains(pod.uid),
                onChanged: (checked) => setState(() {
                  if (checked == true) {
                    _selected.add(pod.uid);
                  } else {
                    _selected.remove(pod.uid);
                  }
                }),
                title: Text(
                  pod.name,
                  style: monoTextStyle(context),
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  [?pod.phase, ?pod.reason, pod.uid].join(' · '),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          if (widget.skipped.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              '已跳过（${widget.skipped.length}）',
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            for (final item in widget.skipped)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(
                  '${item['name'] ?? item['uid']} · ${_skipReason(item['reason'])}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: GcmColors.textSecondary(context),
                  ),
                ),
              ),
          ],
        ],
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        if (widget.candidates.isNotEmpty)
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: GcmColors.destructive(context),
              foregroundColor: theme.colorScheme.onError,
            ),
            onPressed: _selected.isEmpty
                ? null
                : () => Navigator.of(context).pop(_selected.toList()),
            child: Text('确认清理（${_selected.length}）'),
          ),
      ],
    );
  }
}

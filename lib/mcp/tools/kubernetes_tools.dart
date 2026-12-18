import '../../services/errors.dart';
import '../../services/kubernetes_service.dart';
import '../tool_catalog.dart';
import '../tool_registrar.dart';
import 'pagination.dart';
import 'system_tools.dart';

const Set<String> _systemNamespaces = <String>{
  'kube-system',
  'kube-public',
  'kube-node-lease',
};

void registerKubernetesTools(
  ToolRegistrar registrar,
  KubernetesService service,
) {
  registerCatalogTool(
    registrar,
    'kubernetes_namespace_list',
    callback: (args, _) => guardToolCall(() async {
      final result = await service.listNamespaces();
      final page = listPageArguments(args);
      final slice = listPageSlice(
        result.namespaces,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'target': result.target.toWire(),
          'namespaces': slice.map((namespace) => namespace.toWire()).toList(),
          ...listPageEnvelope(
            total: result.namespaces.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            '本机 Kubernetes 共 ${result.namespaces.length} 个命名空间，本页 ${slice.length} 个。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_namespace_register_public',
    callback: (args, _) => guardToolCall(() async {
      final result = await service.registerPublicNamespace(
        targetId: args['targetId'] as String,
        namespace: args['namespace'] as String,
        namespaceUid: args['namespaceUid'] as String,
      );
      return (
        data: <String, Object?>{
          'target': result.target.toWire(),
          'namespace': result.namespace.toWire(),
        },
        summary: '命名空间 ${result.namespace.name} 已登记为公共区。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_namespace_unregister_public',
    callback: (args, _) => guardToolCall(() async {
      final name = args['namespace'] as String;
      final uid = args['namespaceUid'] as String;
      final targetId = args['targetId'] as String;
      final target = await service.unregisterPublicNamespace(
        targetId: targetId,
        namespace: name,
        namespaceUid: uid,
        stale: args['stale'] as bool? ?? false,
      );
      return (
        data: <String, Object?>{
          'target': target?.toWire() ?? {'id': targetId},
          'namespace': name,
          'namespaceUid': uid,
        },
        summary: '已解除命名空间 $name 的公共区登记。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_resource_list',
    callback: (args, _) => guardToolCall(() async {
      final result = await service.listResources(
        args['namespace'] as String,
        expectedTargetId: args['targetId'] as String?,
        expectedNamespaceUid: args['namespaceUid'] as String?,
      );
      final page = listPageArguments(args);
      final slice = listPageSlice(
        result.resources,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'target': result.target.toWire(),
          'namespace': result.namespace.toWire(),
          'resources': slice.map((resource) => resource.toWire()).toList(),
          ...listPageEnvelope(
            total: result.resources.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            '命名空间 ${result.namespace.name} 共 ${result.resources.length} 个对象，本页 ${slice.length} 个。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_workspace_services_start',
    callback: (args, _) => guardToolCall(() async {
      final result = await service.startWorkspaceServices(
        directory: args['directory'] as String,
        files: (args['files'] as List).cast<String>(),
        expectedTargetId: args['targetId'] as String?,
        expectedNamespaceUid: args['namespaceUid'] as String?,
      );
      return (
        data: <String, Object?>{
          'target': result.target.toWire(),
          'namespace': result.namespace.toWire(),
          'previewRollout': ?result.previewRollout,
          'resources': result.resources
              .map((resource) => resource.toWire())
              .toList(),
        },
        summary: result.previewRollout == null
            ? '已在命名空间 ${result.namespace.name} 应用 ${result.resources.length} 个工作区服务对象。'
            : '固定 Preview ${result.previewRollout!['deployment']} · ${result.previewRollout!['status']}（${result.previewRollout!['reason']}）',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_joint_test_bind',
    callback: (args, _) => guardToolCall(() async {
      final group = await service.bindJointTestMember(
        group: args['group'] as String,
        targetId: args['targetId'] as String,
        service: args['service'] as String,
        directory: args['directory'] as String?,
        manifest: args['manifest'] as String?,
        namespace: args['namespace'] as String?,
        namespaceUid: args['namespaceUid'] as String?,
      );
      return (
        data: <String, Object?>{'group': group.name, ...group.toJson()},
        summary: '联测组 ${group.name} 已绑定 ${group.members.length} 个成员。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_joint_test_list',
    callback: (args, _) => guardToolCall(() async {
      final result = await service.listJointTestGroups();
      final page = listPageArguments(args);
      final slice = listPageSlice(
        result,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'groups': slice,
          ...listPageEnvelope(
            total: result.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary: '共 ${result.length} 个联测组，本页 ${slice.length} 个。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_joint_test_status',
    callback: (args, _) => guardToolCall(() async {
      final status = await service.jointTestStatus(args['group'] as String);
      return (
        data: status.toWire(),
        summary: '联测组 ${status.group.name} · ${status.ready ? '就绪' : '等待'}。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_workspace_test_start',
    callback: (args, _) => guardToolCall(() async {
      final status = await service.startWorkspaceTest(
        directory: args['directory'] as String,
        file: args['file'] as String,
        keep: args['keep'] as bool? ?? false,
        expectedTargetId: args['targetId'] as String?,
        expectedNamespaceUid: args['namespaceUid'] as String?,
      );
      return (
        data: status.toWire(),
        summary: status.reason ?? '已提交测试轮次 ${status.run.id}。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_workspace_test_status',
    callback: (args, _) => guardToolCall(() async {
      final status = await service.workspaceTestStatus(
        args['directory'] as String,
        runId: args['runId'] as String?,
      );
      return (
        data: status.toWire(),
        summary:
            status.reason ?? '测试轮次 ${status.run.id} · ${status.state.name}',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_workspace_test_cancel',
    callback: (args, _) => guardToolCall(() async {
      final status = await service.cancelWorkspaceTest(
        directory: args['directory'] as String,
        runId: args['runId'] as String,
      );
      return (
        data: status.toWire(),
        summary: status.state == KubernetesTestState.cancelled
            ? '已取消测试轮次 ${status.run.id}。'
            : status.reason ?? '测试轮次 ${status.run.id} · ${status.state.name}',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_workspace_test_logs',
    callback: (args, _) => guardToolCall(() async {
      final result = await service.workspaceTestLogs(
        args['directory'] as String,
        runId: args['runId'] as String,
        podUid: args['podUid'] as String?,
        container: args['container'] as String?,
      );
      return (
        data: <String, Object?>{
          'runId': result.run.id,
          'pod': result.pod.toWire(),
          'logs': result.logs,
        },
        summary: '测试 Pod ${result.pod.name} 的原生日志。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_pod_logs',
    callback: (args, _) => guardToolCall(() async {
      final result = await service.readPodLog(
        namespace: args['namespace'] as String,
        pod: args['pod'] as String,
        container: args['container'] as String?,
        tailLines: args['tailLines'] as int?,
        sinceSeconds: args['sinceSeconds'] as int?,
        previous: args['previous'] == true,
        timestamps: args['timestamps'] == true,
        expectedTargetId: args['targetId'] as String?,
        expectedNamespaceUid: args['namespaceUid'] as String?,
      );
      return (
        data: <String, Object?>{
          'target': result.target.toWire(),
          'namespace': result.namespace,
          'pod': result.pod,
          'container': ?result.container,
          'logs': result.logs,
        },
        summary: '已读取命名空间 ${result.namespace} 中 Pod ${result.pod} 的日志。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_event_list',
    callback: (args, _) => guardToolCall(() async {
      final result = await service.listEvents(
        namespace: args['namespace'] as String,
        involvedObjectName: args['involvedObjectName'] as String?,
        involvedObjectKind: args['involvedObjectKind'] as String?,
        expectedTargetId: args['targetId'] as String?,
        expectedNamespaceUid: args['namespaceUid'] as String?,
      );
      final page = listPageArguments(args);
      final slice = listPageSlice(
        result.events,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'target': result.target.toWire(),
          'namespace': result.namespace.toWire(),
          'events': slice,
          ...listPageEnvelope(
            total: result.events.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            '命名空间 ${result.namespace.name} 共 ${result.events.length} 条事件，本页 ${slice.length} 条。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_resource_get',
    callback: (args, _) => guardToolCall(() async {
      final kind = _parseKubernetesKind(args['kind'] as String);
      final namespace = args['namespace'] as String;
      final name = args['name'] as String;
      final includeSecretData = args['includeSecretData'] == true;
      if (includeSecretData && _systemNamespaces.contains(namespace)) {
        throw GcmException(
          GcmErrorCode.permissionDenied,
          '禁止读取系统命名空间 $namespace 的 Secret 明文数据（includeSecretData=true）。',
          hint: '如需查看系统命名空间 Secret 元数据，请省略 includeSecretData 或设为 false。',
        );
      }
      final result = await service.readResource(
        kind: kind,
        namespace: namespace,
        name: name,
        includeSecretData: includeSecretData,
        expectedTargetId: args['targetId'] as String?,
        expectedNamespaceUid: args['namespaceUid'] as String?,
      );
      final redactedNote = kind == KubernetesKind.secret && !includeSecretData
          ? '（Secret 数据已默认脱敏）'
          : '';
      return (
        data: <String, Object?>{
          'target': result.target.toWire(),
          'namespace': result.namespace.toWire(),
          'resource': result.resource,
        },
        summary: '已读取 $namespace/${kind.label}/$name$redactedNote。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_workload_scale',
    callback: (args, _) => guardToolCall(() async {
      final kind = _parseKubernetesKind(args['kind'] as String);
      final replicas = args['replicas'] as int;
      final updated = await service.scaleWorkload(
        kind: kind,
        namespace: args['namespace'] as String,
        name: args['name'] as String,
        replicas: replicas,
        uid: args['uid'] as String,
        resourceVersion: args['resourceVersion'] as String,
        expectedTargetId: args['targetId'] as String?,
        expectedNamespaceUid: args['namespaceUid'] as String?,
      );
      return (
        data: <String, Object?>{'resource': updated.toWire()},
        summary: '已将 ${updated.kind.label}/${updated.name} 副本数调整为 $replicas。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_workload_restart',
    callback: (args, _) => guardToolCall(() async {
      final kind = _parseKubernetesKind(args['kind'] as String);
      final updated = await service.rolloutRestartWorkload(
        kind: kind,
        namespace: args['namespace'] as String,
        name: args['name'] as String,
        uid: args['uid'] as String,
        resourceVersion: args['resourceVersion'] as String,
        expectedTargetId: args['targetId'] as String?,
        expectedNamespaceUid: args['namespaceUid'] as String?,
      );
      return (
        data: <String, Object?>{'resource': updated.toWire()},
        summary: '已触发 ${updated.kind.label}/${updated.name} 滚动重启。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_resource_delete',
    callback: (args, _) => guardToolCall(() async {
      final kind = _parseKubernetesKind(args['kind'] as String);
      final namespace = args['namespace'] as String;
      final name = args['name'] as String;
      final uid = args['uid'] as String;
      await service.deleteResource(
        kind: kind,
        namespace: namespace,
        name: name,
        uid: uid,
        resourceVersion: args['resourceVersion'] as String,
        propagationPolicy: args['propagationPolicy'] as String? ?? 'Background',
        expectedTargetId: args['targetId'] as String?,
        expectedNamespaceUid: args['namespaceUid'] as String?,
      );
      return (
        data: <String, Object?>{
          'kind': kind.label,
          'namespace': namespace,
          'name': name,
          'uid': uid,
          'deleted': true,
        },
        summary: '已请求删除 $namespace/${kind.label}/$name（uid=$uid）。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_terminal_pods_cleanup',
    callback: (args, _) => guardToolCall(() async {
      final dryRun = args['dryRun'] as bool? ?? true;
      final approvedUids =
          (args['approvedUids'] as List?)?.cast<String>() ?? const <String>[];
      final result = await service.cleanupTerminalPods(
        namespace: args['namespace'] as String,
        dryRun: dryRun,
        approvedUids: approvedUids,
        expectedTargetId: args['targetId'] as String?,
        expectedNamespaceUid: args['namespaceUid'] as String?,
      );
      return (
        data: <String, Object?>{
          'target': result.target.toWire(),
          'namespace': result.namespace.toWire(),
          'dryRun': dryRun,
          'candidates': result.candidates.map((c) => c.toWire()).toList(),
          'deletedUids': result.deletedUids,
          'skipped': result.skipped,
        },
        summary: dryRun
            ? '命名空间 ${result.namespace.name} 终态 Pod 预览：'
                  '${result.candidates.length} 个候选，跳过 ${result.skipped.length} 个。'
            : '命名空间 ${result.namespace.name} 终态 Pod 清理：'
                  '已删除 ${result.deletedUids.length}/${result.candidates.length} 个，'
                  '跳过 ${result.skipped.length} 个。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_joint_test_unbind',
    callback: (args, _) => guardToolCall(() async {
      final group = args['group'] as String;
      final directory = args['directory'] as String;
      final removed = await service.unbindJointTest(
        group: group,
        directory: directory,
      );
      return (
        data: <String, Object?>{
          'group': group,
          'directory': directory,
          'removed': removed,
        },
        summary: removed
            ? '已从联测组 $group 解除目录 $directory 的绑定。'
            : '联测组 $group 中未找到目录 $directory 的绑定。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_joint_test_delete',
    callback: (args, _) => guardToolCall(() async {
      final group = args['group'] as String;
      final removed = await service.deleteJointTest(group);
      return (
        data: <String, Object?>{'group': group, 'removed': removed},
        summary: removed ? '已删除联测组 $group。' : '联测组 $group 不存在。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_workspace_test_abandon',
    callback: (args, _) => guardToolCall(() async {
      final status = await service.abandonTestRun(
        args['directory'] as String,
        args['runId'] as String,
        forceStale: args['forceStale'] == true,
      );
      return (
        data: status.toWire(),
        summary: '已将测试轮次 ${status.run.id} 标记为已结束（${status.state.name}）。',
      );
    }),
  );
  registerCatalogTool(
    registrar,
    'kubernetes_namespace_unregister_stale',
    callback: (args, _) => guardToolCall(() async {
      final directory = args['directory'] as String;
      final targetId = args['targetId'] as String?;
      final namespaceUid = args['namespaceUid'] as String?;
      final removed = await service.unregisterStaleWorkspaceNamespace(
        directory,
        targetId: targetId,
        namespaceUid: namespaceUid,
        verifyCluster: args['verifyCluster'] as bool? ?? true,
      );
      return (
        data: <String, Object?>{
          'directory': directory,
          'targetId': ?targetId,
          'namespaceUid': ?namespaceUid,
          'removed': removed,
        },
        summary: removed
            ? '已注销目录 $directory 的失效 Kubernetes 命名空间登记。'
            : '目录 $directory 没有匹配的失效 Kubernetes 命名空间登记。',
      );
    }),
  );
}

KubernetesKind _parseKubernetesKind(String label) {
  for (final kind in KubernetesKind.values) {
    if (kind.label == label) return kind;
  }
  throw GcmException(
    GcmErrorCode.invalidArgument,
    '不支持的 Kubernetes 资源类型：$label。',
  );
}

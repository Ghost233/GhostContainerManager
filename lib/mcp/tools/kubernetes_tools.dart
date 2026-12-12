import '../../services/kubernetes_service.dart';
import '../tool_catalog.dart';
import '../tool_registrar.dart';
import 'pagination.dart';
import 'system_tools.dart';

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
}

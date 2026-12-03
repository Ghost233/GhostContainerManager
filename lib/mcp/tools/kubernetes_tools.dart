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
}

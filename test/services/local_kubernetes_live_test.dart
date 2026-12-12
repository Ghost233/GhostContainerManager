import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/local_kubernetes.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

void main() {
  final enabled = Platform.environment['GCM_TEST_LOCAL_KUBERNETES'] == '1';
  test(
    'MCP lists verified local namespaces, Pod status and owner references',
    () async {
      final kubernetes = KubernetesService(open: const LocalKubernetes().open);
      addTearDown(kubernetes.dispose);
      final inventory = await kubernetes.readImageReferences();
      expect(inventory.complete, isTrue);
      final bridge = FakeContainerBridge();
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);
      final server = GcmMcpServer(
        systemService: SystemService(bridge: bridge),
        containerService: containers,
        kubernetesService: kubernetes,
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);
      final client = McpClient(
        const Implementation(name: 'local-inventory-test', version: '1'),
        options: McpClientOptions(protocolVersion: '2025-06-18'),
      );
      addTearDown(client.close);
      await client.connect(
        StreamableHttpClientTransport(
          Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
        ),
      );
      Future<Map<String, dynamic>> query(
        String tool,
        Map<String, dynamic> args,
      ) async {
        final result = await client.callTool(
          CallToolRequest(
            name: 'gcm_call',
            arguments: {'tool': tool, 'arguments': args},
          ),
        );
        expect(
          result.isError,
          false,
          reason: result.structuredContent.toString(),
        );
        return result.structuredContent!;
      }

      final snapshot = await query('kubernetes_namespace_list', {'limit': 500});
      final target = snapshot['target'] as Map;
      expect(Uri.parse(target['server'] as String).host, '127.0.0.1');
      final namespaces = (snapshot['namespaces'] as List).cast<Map>();
      final system = namespaces.singleWhere(
        (namespace) => namespace['name'] == 'kube-system',
      );
      expect(system['uid'], target['id']);
      expect(system['ownership']['category'], 'system');
      for (final namespace in namespaces) {
        final name = namespace['name'];
        final resources = <Map>[];
        int? offset = 0;
        do {
          final page = await query('kubernetes_resource_list', {
            'namespace': name,
            'targetId': target['id'],
            'namespaceUid': namespace['uid'],
            'limit': 100,
            'offset': offset,
          });
          resources.addAll((page['resources'] as List).cast<Map>());
          offset = page['nextOffset'] as int?;
        } while (offset != null);
        final counts = {
          for (final kind in KubernetesKind.values)
            kind.label: resources
                .where((resource) => resource['kind'] == kind.label)
                .length,
        };
        final references = resources.expand(
          (resource) => (resource['ownerReferences'] as List).cast<Map>(),
        );
        final controllerCount = references
            .where((owner) => owner['controller'] == true)
            .length;
        final phases = resources
            .where((resource) => resource['kind'] == 'Pod')
            .map((pod) => pod['phase'])
            .toSet();
        final pending = resources.where(
          (resource) => resource['testRecordState'] == 'pendingIdentification',
        );
        expect(
          pending.length,
          resources
              .where(
                (resource) =>
                    resource['kind'] == 'Pod' &&
                    const {'Failed', 'Succeeded'}.contains(resource['phase']),
              )
              .length,
        );
        debugPrint(
          '$name ${namespace['ownership']['category']} $counts podPhases=$phases controllerReferences=$controllerCount pendingIdentification=${pending.length}',
        );
      }
    },
    skip: enabled ? false : 'Set GCM_TEST_LOCAL_KUBERNETES=1 to query the verified local runtime.',
  );
}

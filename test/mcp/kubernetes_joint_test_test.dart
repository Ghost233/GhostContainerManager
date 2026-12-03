import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

import '../support/kubernetes_joint_fixture.dart';

void main() {
  test(
    'HTTP MCP tracks explicitly bound services with verified identities',
    () async {
      final storage = await Directory('.tooling').create(recursive: true);
      final fixture = await storage.createTemp('gcm95-mcp-');
      addTearDown(() => fixture.delete(recursive: true));
      final a = await Directory('${fixture.absolute.path}/a').create();
      final b = await Directory('${fixture.absolute.path}/b').create();
      Future<File> manifest(Directory directory, String namespace) =>
          File('${directory.path}/service.yaml').writeAsString('''
apiVersion: v1
kind: Service
metadata: {name: api, namespace: $namespace}
spec:
  ports: [{port: 80}]
''');
      final fileA = await manifest(a, 'project-a');
      final fileB = await manifest(b, 'project-b');
      final originalA = await fileA.readAsBytes();
      final originalB = await fileB.readAsBytes();
      final cluster = JointTestCluster();
      cluster.namespace('shared', 'public-uid');
      cluster.service('shared', 'public-service');
      cluster.endpoints['shared'] = cluster.slice('shared', 'public-service');
      final bridge = FakeContainerBridge();
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);
      final registry = DirectoryRegistry(File('${fixture.path}/registry.json'));
      final kubernetes = KubernetesService(
        open: () async => cluster,
        directoryRegistry: registry,
        lookupOwnership: (target, uid) async =>
            target == 'verified-cluster' && uid == 'public-uid'
            ? const KubernetesOwnership.public()
            : null,
      );
      addTearDown(kubernetes.dispose);
      final server = GcmMcpServer(
        systemService: SystemService(bridge: bridge),
        containerService: containers,
        composeService: ComposeService(
          directoryRegistry: registry,
          containerService: containers,
          bridge: bridge,
        ),
        kubernetesService: kubernetes,
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);
      final client = McpClient(
        const Implementation(name: 'gcm95', version: '1'),
        options: McpClientOptions(protocolVersion: '2025-06-18'),
      );
      addTearDown(client.close);
      await client.connect(
        StreamableHttpClientTransport(
          Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
        ),
      );
      Future<Map<String, dynamic>> call(
        String tool,
        Map<String, Object?> arguments, {
        bool error = false,
      }) async {
        final result = await client.callTool(
          CallToolRequest(
            name: 'gcm_call',
            arguments: {'tool': 'kubernetes_$tool', 'arguments': arguments},
          ),
        );
        expect(
          result.isError == true,
          error,
          reason: result.structuredContent.toString(),
        );
        return result.structuredContent!;
      }

      const group = {'group': 'joint'};
      Future<Map<String, dynamic>> status() => call('joint_test_status', group);
      Map<String, Object?> binding(File file) => {
        ...group,
        'targetId': 'verified-cluster',
        'service': 'api',
        'directory': file.parent.path,
        'manifest': file.path,
      };
      await call('joint_test_bind', binding(fileA));
      await call('joint_test_bind', binding(fileB));
      await call('joint_test_bind', binding(fileA));
      await call('joint_test_bind', {
        ...group,
        'targetId': 'verified-cluster',
        'service': 'api',
        'namespace': 'shared',
        'namespaceUid': 'public-uid',
      });
      expect((await call('joint_test_list', {}))['groups'], ['joint']);
      await call('joint_test_bind', {
        ...binding(fileA),
        'service': 'other',
      }, error: true);
      await call('joint_test_bind', {
        ...group,
        'targetId': 'verified-cluster',
        'service': 'api',
        'namespace': 'kube-system',
        'namespaceUid': 'system-uid',
      }, error: true);
      expect(cluster.writes, 0);
      expect(
        await registry.kubernetesNamespaceOwner(
          'verified-cluster',
          'public-uid',
        ),
        isNull,
      );
      final waiting = await status();
      expect(waiting['state'], 'waiting');
      expect(waiting['members'].last['ownership'], 'public');
      expect(waiting['members'].map((dynamic item) => item['reason']), [
        'namespaceNotStarted',
        'namespaceNotStarted',
        'ready',
      ]);

      cluster.namespace('project-a', 'unregistered-uid');
      cluster.service('project-a', 'unregistered-service');
      cluster.endpoints['project-a'] = cluster.slice(
        'project-a',
        'unregistered-service',
      );
      expect(
        (await status())['members'].first['reason'],
        'namespaceNotStarted',
      );
      await registry.registerKubernetesNamespace(
        await b.resolveSymbolicLinks(),
        cluster.targetId,
        'unregistered-uid',
        name: 'project-a',
      );
      expect((await status())['members'].first['reason'], 'ownershipChanged');
      cluster.namespaces.remove('project-a');
      cluster.services.remove('project-a');

      for (final file in [fileA, fileB]) {
        await call('workspace_services_start', {
          'directory': file.parent.path,
          'files': [file.path],
        });
      }
      cluster.endpoints['project-a'] = cluster.slice(
        'project-a',
        'old-service',
      );
      cluster.endpoints['project-b'] = cluster.slice(
        'project-b',
        'project-b-service',
        ready: false,
      );
      final writes = cluster.writes;
      expect(
        (await status())['members'].map((dynamic item) => item['reason']),
        ['noReadyEndpoints', 'noReadyEndpoints', 'ready'],
      );
      cluster.endpoints['project-a'] = cluster.slice(
        'project-a',
        'project-a-service',
      );
      cluster.endpoints['project-b'] = cluster.slice(
        'project-b',
        'project-b-service',
      );
      expect((await status())['state'], 'ready');
      await call('joint_test_bind', binding(fileA));
      await call('joint_test_bind', {
        ...group,
        'targetId': 'verified-cluster',
        'service': 'api',
        'namespace': 'project-a',
        'namespaceUid': 'project-a-uid',
      }, error: true);
      cluster.endpoints['project-b']!.remove('endpoints');
      expect((await status())['members'][1]['reason'], 'noReadyEndpoints');

      cluster.targetId = 'other-cluster';
      expect((await status())['members'].first['reason'], 'targetChanged');
      await call('joint_test_bind', {
        ...binding(fileA),
        'targetId': 'other-cluster',
      }, error: true);
      cluster.targetId = 'verified-cluster';
      cluster.namespace('project-a', 'new-namespace');
      await registry.registerKubernetesNamespace(
        await a.resolveSymbolicLinks(),
        cluster.targetId,
        'new-namespace',
        name: 'project-a',
      );
      expect((await status())['members'].first['reason'], 'namespaceChanged');
      cluster.service('shared', 'replacement');
      expect((await status())['members'].last['reason'], 'serviceChanged');
      expect(cluster.writes, writes);
      expect(await fileA.readAsBytes(), originalA);
      expect(await fileB.readAsBytes(), originalB);
    },
  );
}

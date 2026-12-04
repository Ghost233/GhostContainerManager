import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/local_kubernetes.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

void main() {
  final enabled = Platform.environment['GCM_TEST_KUBERNETES_JOINT'] == '1';
  test(
    'OrbStack project Services wait, then reach each peer and an existing shared dependency',
    () async {
      final storage = await Directory('.tooling').create(recursive: true);
      final fixture = await storage.createTemp('gcm95-live-');
      addTearDown(() => fixture.delete(recursive: true));
      final prefix = 'gcm95-${DateTime.now().microsecondsSinceEpoch}';
      final a = '$prefix-a';
      final b = '$prefix-b';
      final shared = '$prefix-shared';
      final registry = DirectoryRegistry(File('${fixture.path}/registry.json'));
      const local = LocalKubernetes();
      final session = await local.open();
      addTearDown(session.close);
      expect(session.target.context, 'orbstack');
      final native = session as KubernetesWriteSession;
      final cleanup = session as KubernetesTestDeleteSession;
      final targetId = session.target.id;
      final bridge = FakeContainerBridge();
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);
      final services = KubernetesService(
        open: local.open,
        directoryRegistry: registry,
      );
      addTearDown(services.dispose);
      final server = GcmMcpServer(
        systemService: SystemService(bridge: bridge),
        containerService: containers,
        kubernetesService: services,
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);
      final client = McpClient(
        const Implementation(name: 'gcm95-live', version: '1'),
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
        Map<String, Object?> args,
      ) async {
        final response = await client.callTool(
          CallToolRequest(
            name: 'gcm_call',
            arguments: {'tool': 'kubernetes_$tool', 'arguments': args},
          ),
        );
        expect(
          response.isError == true,
          isFalse,
          reason: response.structuredContent.toString(),
        );
        return response.structuredContent!;
      }

      Future<String> kubectl(List<String> arguments) async {
        final result = await Process.run('kubectl', [
          '--context',
          session.target.context,
          ...arguments,
        ]);
        expect(result.exitCode, 0, reason: result.stderr.toString());
        return result.stdout.toString();
      }

      Future<String> seedNamespace(String name) async {
        final path = '/api/v1/namespaces/$name';
        await expectLater(
          session.get(path),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.notFound,
            ),
          ),
        );
        final resource = await native.post('/api/v1/namespaces', {
          'apiVersion': 'v1',
          'kind': 'Namespace',
          'metadata': {'name': name},
        });
        final uid = resource['metadata']['uid'] as String;
        debugPrint('Created fixture $name UID=$uid');
        addTearDown(() async {
          expect((await session.get(path))['metadata']['uid'], uid);
          await cleanup.deleteTestObject(path, uid, null);
          final deadline = DateTime.now().add(const Duration(seconds: 60));
          while (true) {
            try {
              expect((await session.get(path))['metadata']['uid'], uid);
            } on GcmException catch (error) {
              if (error.code != GcmErrorCode.notFound) rethrow;
              debugPrint('Verified deleted $name UID=$uid');
              break;
            }
            if (DateTime.now().isAfter(deadline)) {
              fail('Fixture namespace $name with UID $uid is still present');
            }
            await Future<void>.delayed(const Duration(milliseconds: 500));
          }
        });
        return uid;
      }

      String address(String namespace) =>
          'http://api.$namespace.svc.cluster.local:8080/';
      Future<File> writeService(Directory dir, String namespace) =>
          File('${dir.path}/service.yaml').writeAsString('''
apiVersion: v1
kind: Service
metadata: {name: api, namespace: $namespace}
spec:
  selector: {app: gcm95-http}
  ports: [{port: 8080}]
''');
      Future<File> writeDeployment(
        Directory dir,
        String namespace,
        String peer,
      ) => File('${dir.path}/deployment.yaml').writeAsString('''
apiVersion: apps/v1
kind: Deployment
metadata: {name: api, namespace: $namespace}
spec:
  replicas: 1
  selector:
    matchLabels: {app: gcm95-http}
  template:
    metadata:
      labels: {app: gcm95-http}
    spec:
      terminationGracePeriodSeconds: 1
      containers:
        - name: fixture
          image: busybox:1.37.0
          imagePullPolicy: Never
          env:
            - {name: PEER_URL, value: "${address(peer)}"}
            - {name: SHARED_URL, value: "${address(shared)}"}
          command: ["/bin/sh", "-ec", "mkdir -p /tmp/gcm95 && echo $namespace >/tmp/gcm95/index.html && exec httpd -f -p 8080 -h /tmp/gcm95"]
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 1
''');
      final sharedUid = await seedNamespace(shared);
      final sharedService = await writeService(fixture, shared);
      final sharedDeployment = await writeDeployment(fixture, shared, shared);
      await kubectl([
        'apply',
        '-f',
        sharedService.path,
        '-f',
        sharedDeployment.path,
      ]);
      await kubectl([
        '-n',
        shared,
        'rollout',
        'status',
        'deployment/api',
        '--timeout=35s',
      ]);
      final sharedPath = '/api/v1/namespaces/$shared/services/api';
      final publicBefore = await session.get(sharedPath);
      final rows =
          <({String namespace, String peer, File service, File deployment})>[];
      for (final (namespace, peer) in [(a, b), (b, a)]) {
        final workspace = await Directory('${fixture.absolute.path}/$namespace')
            .create();
        rows.add((
          namespace: namespace,
          peer: peer,
          service: await writeService(workspace, namespace),
          deployment: await writeDeployment(workspace, namespace, peer),
        ));
      }
      final files = [
        for (final row in rows) ...[row.service, row.deployment],
        sharedService,
        sharedDeployment,
      ];
      final inputs = await Future.wait(files.map((file) => file.readAsBytes()));
      final query = {'group': prefix};
      Future<Map<String, dynamic>> status() => call('joint_test_status', query);
      List<dynamic> reasons(Map<String, dynamic> snapshot) =>
          (snapshot['members'] as List)
              .map((dynamic m) => m['reason'])
              .toList();
      for (final row in rows) {
        await call('joint_test_bind', {
          ...query,
          'targetId': targetId,
          'service': 'api',
          'directory': row.service.parent.path,
          'manifest': row.service.path,
        });
      }
      await call('joint_test_bind', {
        ...query,
        'targetId': targetId,
        'service': 'api',
        'namespace': shared,
        'namespaceUid': sharedUid,
      });
      final initial = await status();
      expect(initial['state'], 'waiting');
      expect(reasons(initial), [
        'namespaceNotStarted',
        'namespaceNotStarted',
        'ready',
      ]);
      expect(initial['members'].last['ownership'], 'unassociated');
      debugPrint('initial ${jsonEncode(initial)}');
      final publicIdentity = {
        'targetId': targetId,
        'namespace': shared,
        'namespaceUid': sharedUid,
      };
      await call('namespace_register_public', publicIdentity);
      expect((await status())['members'].last['ownership'], 'public');
      final boundUids = <String, String>{};
      Future<Map<String, dynamic>> start(File file, String uid) =>
          call('workspace_services_start', {
            'directory': file.parent.path,
            'files': [file.path],
            'targetId': targetId,
            'namespaceUid': uid,
          });
      for (final row in rows) {
        final uid = await seedNamespace(row.namespace);
        boundUids[row.namespace] = uid;
        expect((await start(row.service, uid))['namespace']['uid'], uid);
      }
      final withoutBackends = await status();
      expect(reasons(withoutBackends), [
        'noReadyEndpoints',
        'noReadyEndpoints',
        'ready',
      ]);
      debugPrint('without endpoints ${jsonEncode(withoutBackends)}');
      for (final row in rows) {
        await start(row.deployment, boundUids[row.namespace]!);
      }
      for (final row in rows) {
        await kubectl([
          '-n',
          row.namespace,
          'rollout',
          'status',
          'deployment/api',
          '--timeout=35s',
        ]);
      }
      Map<String, dynamic> ready;
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      do {
        ready = await status();
        if (ready['state'] == 'ready') break;
        await Future<void>.delayed(const Duration(milliseconds: 300));
      } while (DateTime.now().isBefore(deadline));
      expect(reasons(ready), ['ready', 'ready', 'ready']);
      debugPrint('ready ${jsonEncode(ready)}');
      for (final row in rows) {
        final result = await kubectl([
          '-n',
          row.namespace,
          'exec',
          'deployment/api',
          '--',
          'sh',
          '-ec',
          r'''
            # EndpointSlice readiness can precede local Service routing.
            for url in "$PEER_URL" "$SHARED_URL"; do
              attempt=0
              until wget -T 2 -qO- "$url"; do
                attempt=$((attempt + 1))
                [ "$attempt" -lt 10 ] || exit 1
                sleep 1
              done
            done
          ''',
        ]);
        expect(result.trim().split('\n'), [row.peer, shared]);
        debugPrint('${row.namespace} reached $result');
        final workspace = await registry.canonicalPath(row.service.parent.path);
        expect(
          await registry.kubernetesNamespaceOwner(
            targetId,
            boundUids[row.namespace]!,
          ),
          workspace,
        );
        expect(await registry.kubernetesTestRuns(workspace), isEmpty);
      }
      await call('namespace_unregister_public', publicIdentity);
      final released = await status();
      expect(released['members'].last['ownership'], 'unassociated');
      expect(reasons(released), ['ready', 'ready', 'ready']);
      expect(
        await registry.kubernetesNamespaceOwner(targetId, sharedUid),
        isNull,
      );
      expect(await session.get(sharedPath), publicBefore);
      expect(
        await Future.wait(files.map((file) => file.readAsBytes())),
        inputs,
      );
    },
    skip: enabled
        ? false
        : 'Set GCM_TEST_KUBERNETES_JOINT=1 for the OrbStack fixture.',
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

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
  final image = Platform.environment['GCM_TEST_KUBERNETES_WORKSPACE_IMAGE'];
  test(
    'workspace MCP preserves existing identities and protects its namespace',
    () async {
      final testStorage = await Directory('.tooling').create(recursive: true);
      final root = await testStorage.createTemp('gcm87-');
      addTearDown(() => root.delete(recursive: true));
      final prefix = 'gcm87-${DateTime.now().microsecondsSinceEpoch}';
      final first = '$prefix-first';
      final second = '$prefix-second';
      final shared = '$prefix-shared';
      final parent = await Directory('${root.absolute.path}/parent').create();
      final child = await Directory('${parent.path}/child').create();
      final alias = await Link('${root.absolute.path}/alias')
          .create(parent.path);
      final registry = DirectoryRegistry(File('${root.path}/registry.json'));
      final composeResource = 'a' * 64;
      await registry.registerContainer(parent.path, composeResource);
      final bridge = FakeContainerBridge();
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);
      final local = const LocalKubernetes();
      final session = await local.open();
      addTearDown(session.close);
      final target = session.target;
      Future<ProcessResult> kubectl(List<String> args) =>
          Process.run('kubectl', ['--context', target.context, ...args]);
      Future<Map<String, dynamic>> seed(List<String> args) async {
        final output = await kubectl([...args, '-o', 'json']);
        expect(output.exitCode, 0, reason: output.stderr.toString());
        return jsonDecode(output.stdout as String) as Map<String, dynamic>;
      }

      void cleanOnExit(String namespace, {String? uid}) {
        addTearDown(() async {
          final Map<String, dynamic> current;
          try {
            current = await session.get('/api/v1/namespaces/$namespace');
          } on GcmException catch (error) {
            if (uid == null && error.code == GcmErrorCode.notFound) return;
            rethrow;
          }
          final observedUid = current['metadata']['uid'] as String;
          if (uid != null) expect(observedUid, uid);
          final output = await kubectl([
            'delete',
            'namespace',
            namespace,
            '--timeout=60s',
          ]);
          expect(output.exitCode, 0, reason: output.stderr.toString());
          debugPrint('Cleaned test namespace $namespace (UID $observedUid)');
        });
      }

      final existing = await seed(['create', 'namespace', first]);
      final firstUid = existing['metadata']['uid'] as String;
      cleanOnExit(first, uid: firstUid);
      debugPrint('Seeded test namespace $first (UID $firstUid)');
      final existingService = await seed([
        'create',
        'service',
        'clusterip',
        'web',
        '--tcp=8080:8080',
        '-n',
        first,
      ]);
      final serviceUid = existingService['metadata']['uid'];
      debugPrint('Seeded test Service $first/web (UID $serviceUid)');
      final sharedNamespace = await seed(['create', 'namespace', shared]);
      final sharedUid = sharedNamespace['metadata']['uid'] as String;
      cleanOnExit(shared, uid: sharedUid);
      debugPrint(
        'Seeded synthetic public test namespace $shared (UID $sharedUid)',
      );
      final sharedFile = File('${root.absolute.path}/shared.yaml');
      await sharedFile.writeAsString('''
apiVersion: apps/v1
kind: Deployment
metadata: { name: shared-web, namespace: $shared }
spec:
  replicas: 1
  selector:
    matchLabels: { app: gcm87-shared-web }
  template:
    metadata:
      labels: { app: gcm87-shared-web }
    spec:
      terminationGracePeriodSeconds: 1
      containers:
        - name: fixture
          image: $image
          imagePullPolicy: IfNotPresent
          command: ["/bin/sh", "-c", "mkdir -p /tmp/gcm87 && echo ok >/tmp/gcm87/index.html && exec busybox httpd -f -p 8080 -h /tmp/gcm87"]
---
apiVersion: v1
kind: Service
metadata: { name: shared-web, namespace: $shared }
spec:
  selector: { app: gcm87-shared-web }
  ports:
    - port: 8080
''');
      final fixtureStart = await kubectl(['apply', '-f', sharedFile.path]);
      expect(fixtureStart.exitCode, 0, reason: fixtureStart.stderr.toString());
      final sharedAddress = 'http://shared-web.$shared.svc.cluster.local:8080/';
      final server = GcmMcpServer(
        systemService: SystemService(bridge: bridge),
        containerService: containers,
        kubernetesService: KubernetesService(
          open: local.open,
          directoryRegistry: registry,
          lookupOwnership: (targetId, uid) async =>
              targetId == target.id && uid == sharedUid
              ? const KubernetesOwnership.public()
              : null,
        ),
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);
      final client = McpClient(
        const Implementation(name: 'gcm87-workspace-test', version: '1'),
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
        Map<String, dynamic> args, {
        String? errorCode,
      }) async {
        final result = await client.callTool(
          CallToolRequest(
            name: 'gcm_call',
            arguments: {'tool': tool, 'arguments': args},
          ),
        );
        final data = result.structuredContent!;
        expect(result.isError, errorCode != null, reason: data.toString());
        if (errorCode != null) expect(data['error']['code'], errorCode);
        return data;
      }

      Future<Map<String, dynamic>> start(
        Directory directory,
        String namespace, {
        String name = 'web',
        int replicas = 1,
        String? errorCode,
        String? expectedTargetId,
        String? expectedNamespaceUid,
      }) async {
        final file = File('${directory.path}/services.yaml');
        await file.writeAsString('''
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $name
  namespace: $namespace
spec:
  replicas: $replicas
  selector:
    matchLabels: { app: testrun-$name }
  template:
    metadata:
      labels: { app: testrun-$name }
    spec:
      terminationGracePeriodSeconds: 1
      containers:
        - name: fixture
          image: $image
          imagePullPolicy: IfNotPresent
          command: ["/bin/sh", "-c", "sleep 300"]
          env:
            - name: SHARED_SERVICE_URL
              value: "$sharedAddress"
          readinessProbe:
            exec:
              command:
                - /bin/sh
                - -c
                - >-
                  wget -q -O /dev/null "\$SHARED_SERVICE_URL"
            periodSeconds: 1
---
apiVersion: v1
kind: Service
metadata:
  name: $name-test
  namespace: $namespace
spec:
  selector: { app: testrun-$name }
  ports:
    - port: 8080
''');
        return call('kubernetes_workspace_services_start', {
          'directory': directory.path,
          'files': [file.path],
          'targetId': expectedTargetId ?? target.id,
          'namespaceUid': ?expectedNamespaceUid,
        }, errorCode: errorCode);
      }

      await start(
        parent,
        first,
        expectedTargetId: 'stale',
        errorCode: 'CONFLICT',
      );
      await start(
        parent,
        first,
        expectedNamespaceUid: 'stale',
        errorCode: 'CONFLICT',
      );
      await start(parent, shared, errorCode: 'CONFLICT');
      final initial = await start(parent, first);
      expect(initial['namespace']['uid'], firstUid);
      expect(
        initial['namespace']['ownership']['workspacePath'],
        await parent.resolveSymbolicLinks(),
      );
      final deployment = (initial['resources'] as List).cast<Map>().singleWhere(
        (obj) => obj['kind'] == 'Deployment',
      );
      Future<void> awaitAvailable(String namespace) async {
        final ready = await kubectl([
          'rollout',
          'status',
          'deployment/web',
          '-n',
          namespace,
          '--timeout=40s',
        ]);
        expect(ready.exitCode, 0, reason: ready.stderr.toString());
        debugPrint(
          'Deployment $namespace/web is available through $sharedAddress',
        );
      }

      await awaitAvailable(first);
      final updated = await start(
        Directory(alias.path),
        first,
        replicas: 2,
        expectedNamespaceUid: firstUid,
      );
      expect(
        (updated['resources'] as List).cast<Map>().singleWhere(
          (obj) => obj['kind'] == 'Deployment',
        )['uid'],
        deployment['uid'],
      );
      await start(child, first, replicas: 1, errorCode: 'CONFLICT');
      await start(child, first, name: 'another', errorCode: 'CONFLICT');
      await awaitAvailable(first);
      final live = await session.get(
        '/apis/apps/v1/namespaces/$first/deployments/web',
      );
      expect(live['spec']['replicas'], 2);
      final pods = await session.get(
        '/api/v1/namespaces/$first/pods?labelSelector=app%3Dtestrun-web',
      );
      expect(
        (pods['items'] as List).any(
          (pod) => pod['status']['phase'] == 'Running',
        ),
        isTrue,
      );
      expect(await registry.query(alias.path), ['container:$composeResource']);
      expect(
        await DirectoryRegistry(registry.storage)
            .kubernetesNamespaceOwner(target.id, firstUid),
        await parent.resolveSymbolicLinks(),
      );
      final snapshot = await call('kubernetes_resource_list', {
        'namespace': first,
      });
      final states = (snapshot['resources'] as List).cast<Map>();
      expect(
        states.singleWhere(
          (item) => item['kind'] == 'Deployment' && item['name'] == 'web',
        )['ready'],
        true,
      );
      expect(
        (snapshot['resources'] as List).cast<Map>().singleWhere(
          (obj) => obj['kind'] == 'Service' && obj['name'] == 'web',
        )['uid'],
        serviceUid,
      );
      // This generated namespace is exclusive to the fixture. Register its
      // cleanup before calling MCP so partial failures still clean it up.
      await expectLater(
        session.get('/api/v1/namespaces/$second'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.notFound,
          ),
        ),
      );
      cleanOnExit(second);
      final registered = await start(child, second);
      final secondUid = registered['namespace']['uid'] as String;
      debugPrint('Created test namespace $second via MCP (UID $secondUid)');
      await awaitAvailable(second);
      expect(
        (registered['resources'] as List).cast<Map>().singleWhere(
          (item) => item['kind'] == 'Deployment',
        )['uid'],
        isNot(deployment['uid']),
      );
      expect(
        registered['namespace']['ownership']['workspacePath'],
        await child.resolveSymbolicLinks(),
      );
      final listed = await call('kubernetes_namespace_list', {'limit': 500});
      expect(
        (listed['namespaces'] as List).cast<Map>().singleWhere(
          (ns) => ns['name'] == second,
        )['ownership']['category'],
        'workspace',
      );
    },
    timeout: const Timeout(Duration(minutes: 4)),
    skip: image == null
        ? 'Set GCM_TEST_KUBERNETES_WORKSPACE_IMAGE to a test image with /bin/sh.'
        : false,
  );
}

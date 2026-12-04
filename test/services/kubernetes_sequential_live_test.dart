import 'dart:io';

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
  final enabled = Platform.environment['GCM_TEST_KUBERNETES_SEQUENTIAL'] == '1';
  final expectedTarget = Platform.environment['GCM_TEST_KUBERNETES_TARGET_ID'];
  test(
    'retains and replaces sequential multi-Pod test rounds over MCP',
    () async {
      expect(
        expectedTarget,
        isNotNull,
        reason: 'An explicit local target ID is required.',
      );
      expect(expectedTarget, isNotEmpty);
      final root = await (await Directory('.tooling').create(recursive: true))
          .createTemp('gcm-sequential-');
      addTearDown(() => root.delete(recursive: true));
      final registry = DirectoryRegistry(File('${root.path}/registry.json'));
      final bridge = FakeContainerBridge();
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);
      const local = LocalKubernetes();
      final native = await local.open();
      addTearDown(native.close);
      expect(native.target.id, expectedTarget);
      final writer = native as KubernetesWriteSession;
      final cleanup = native as KubernetesTestDeleteSession;
      final namespace =
          'gcm-sequential-${DateTime.now().microsecondsSinceEpoch}';
      final namespacePath = '/api/v1/namespaces/$namespace';
      await expectLater(
        native.get(namespacePath),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.notFound,
          ),
        ),
      );
      final created = await writer.post('/api/v1/namespaces', {
        'apiVersion': 'v1',
        'kind': 'Namespace',
        'metadata': {'name': namespace},
      });
      final namespaceUid = created['metadata']['uid'] as String;
      // ignore: avoid_print
      print('Created namespace $namespace (UID $namespaceUid)');
      addTearDown(() async {
        final observed = await native.get(namespacePath);
        expect(observed['metadata']['uid'], namespaceUid);
        await cleanup.deleteTestObject(namespacePath, namespaceUid, null);
        final deadline = DateTime.now().add(const Duration(seconds: 90));
        while (true) {
          try {
            final current = await native.get(namespacePath);
            expect(current['metadata']['uid'], namespaceUid);
          } on GcmException catch (error) {
            if (error.code != GcmErrorCode.notFound) rethrow;
            // ignore: avoid_print
            print('Verified deleted namespace $namespace (UID $namespaceUid)');
            break;
          }
          expect(
            DateTime.now().isBefore(deadline),
            isTrue,
            reason: 'Namespace still exists',
          );
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      });
      final server = GcmMcpServer(
        systemService: SystemService(bridge: bridge),
        containerService: containers,
        kubernetesService: KubernetesService(
          open: local.open,
          directoryRegistry: registry,
        ),
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);
      final client = McpClient(
        const Implementation(name: 'gcm-sequential-live', version: '1'),
        options: McpClientOptions(protocolVersion: '2025-06-18'),
      );
      addTearDown(client.close);
      await client.connect(
        StreamableHttpClientTransport(
          Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
        ),
      );
      Future<Map<String, dynamic>> call(
        String name,
        Map<String, Object?> args,
      ) async {
        final result = await client.callTool(
          CallToolRequest(
            name: 'gcm_call',
            arguments: {
              'tool': 'kubernetes_workspace_test_$name',
              'arguments': args,
            },
          ),
        );
        final data = result.structuredContent!;
        expect(result.isError, isFalse, reason: data.toString());
        return data;
      }

      final manifest = File('${root.path}/job.yaml');
      Future<Map<String, dynamic>> start(int completions, int delay) async {
        await manifest.writeAsString('''
apiVersion: batch/v1
kind: Job
metadata: {name: check, namespace: $namespace}
spec:
  completions: $completions
  parallelism: 1
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: check
          image: busybox:1.37.0
          imagePullPolicy: Never
          command: ["/bin/sh", "-c", "echo gcm-sequential-result; sleep $delay"]
''');
        return call('start', {
          'directory': root.absolute.path,
          'file': manifest.absolute.path,
          'targetId': expectedTarget,
          'namespaceUid': namespaceUid,
        });
      }

      Future<Map<String, dynamic>> status(Map<String, dynamic> run) =>
          call('status', {'directory': root.absolute.path, 'runId': run['id']});
      Future<Map<String, dynamic>> succeeded(
        Map<String, dynamic> run, {
        int minimumPods = 0,
      }) async {
        final deadline = DateTime.now().add(const Duration(seconds: 120));
        while (true) {
          final result = await status(run);
          if (result['state'] == 'succeeded' &&
              (result['pods'] as List).length >= minimumPods) {
            return result;
          }
          expect(
            result['state'],
            anyOf('running', 'submissionUnknown', 'succeeded'),
            reason: result.toString(),
          );
          expect(
            DateTime.now().isBefore(deadline),
            isTrue,
            reason: result.toString(),
          );
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }

      Future<void> stillPresent(String path, String uid) async {
        final resource = await native.get(path);
        expect(resource['metadata']['uid'], uid);
      }

      Future<void> waitGone(
        List<(String, String)> objects,
        Map<String, dynamic> current,
      ) async {
        final deadline = DateTime.now().add(const Duration(seconds: 120));
        while (true) {
          await status(current);
          var remaining = 0;
          for (final (path, uid) in objects) {
            try {
              final resource = await native.get(path);
              expect(
                resource['metadata']['uid'],
                uid,
                reason: 'Object identity changed: $path',
              );
              remaining++;
            } on GcmException catch (error) {
              if (error.code != GcmErrorCode.notFound) rethrow;
            }
          }
          if (remaining == 0) return;
          expect(
            DateTime.now().isBefore(deadline),
            isTrue,
            reason: 'Old test objects remain',
          );
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }

      String jobPath(Map<String, dynamic> run) =>
          '/apis/batch/v1/namespaces/$namespace/jobs/${run['jobName']}';
      String podPath(Map<String, dynamic> pod) =>
          '/api/v1/namespaces/$namespace/pods/${pod['name']}';
      final first = await start(1, 1);
      final firstResult = await succeeded(first, minimumPods: 1);
      final firstPods = (firstResult['pods'] as List)
          .cast<Map<String, dynamic>>();
      expect(firstPods, hasLength(1));
      final multi = await start(2, 4);
      await stillPresent(jobPath(first), first['jobUid'] as String);
      await stillPresent(
        podPath(firstPods.single),
        firstPods.single['uid'] as String,
      );
      final multiResult = await succeeded(multi, minimumPods: 2);
      final multiPods = (multiResult['pods'] as List)
          .cast<Map<String, dynamic>>();
      expect(multiPods, hasLength(2));
      expect(multiResult['finalPod'], isNull);
      for (final pod in multiPods) {
        expect(pod['phase'], 'Succeeded');
        final logs = await call('logs', {
          'directory': root.absolute.path,
          'runId': multi['id'],
          'podUid': pod['uid'],
        });
        expect(logs['logs'], contains('gcm-sequential-result'));
      }
      await waitGone([
        (jobPath(first), first['jobUid'] as String),
        (podPath(firstPods.single), firstPods.single['uid'] as String),
      ], multi);
      final last = await start(1, 5);
      await stillPresent(jobPath(multi), multi['jobUid'] as String);
      for (final pod in multiPods) {
        await stillPresent(podPath(pod), pod['uid'] as String);
      }
      await succeeded(last);
      await waitGone([
        (jobPath(multi), multi['jobUid'] as String),
        for (final pod in multiPods) (podPath(pod), pod['uid'] as String),
      ], last);
    },
    skip: enabled
        ? false
        : 'Set GCM_TEST_KUBERNETES_SEQUENTIAL=1 for the local fixture.',
    timeout: const Timeout(Duration(minutes: 6)),
  );
}

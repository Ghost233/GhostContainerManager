import 'dart:convert';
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
  test(
    'retains real Kubernetes results across restart and reclaims the old round after a failed test',
    () async {
      final root = await (await Directory('.tooling').create(recursive: true))
          .createTemp('gcm90-');
      addTearDown(() => root.delete(recursive: true));
      final directory = await root.resolveSymbolicLinks();
      final namespace = 'gcm90-${DateTime.now().microsecondsSinceEpoch}';
      final registryFile = File('$directory/registry.json');
      final manifest = File('$directory/job.yaml');
      final local = const LocalKubernetes();
      final native = await local.open() as KubernetesWriteSession;
      addTearDown(native.close);
      final namespacePath = '/api/v1/namespaces/$namespace';
      final jobPath = '/apis/batch/v1/namespaces/$namespace/jobs';
      final created = await native.post('/api/v1/namespaces', {
        'apiVersion': 'v1',
        'kind': 'Namespace',
        'metadata': {'name': namespace},
      });
      final uid = created['metadata']['uid'] as String;
      final deletion = await File('$directory/delete-namespace.json')
          .writeAsString(
            jsonEncode({
              'apiVersion': 'v1',
              'kind': 'DeleteOptions',
              'preconditions': {'uid': uid},
            }),
          );
      addTearDown(() async {
        final reply = await Process.run('kubectl', [
          '--context',
          native.target.context,
          'delete',
          '--raw',
          namespacePath,
          '-f',
          deletion.path,
        ]);
        expect(reply.exitCode, 0, reason: reply.stderr.toString());
        final wait = await Process.run('kubectl', [
          '--context',
          native.target.context,
          'wait',
          '--for=delete',
          'namespace/$namespace',
          '--timeout=60s',
        ]);
        expect(wait.exitCode, 0, reason: wait.stderr.toString());
        // ignore: avoid_print
        print('Cleaned namespace $namespace (UID $uid)');
      });
      // ignore: avoid_print
      print(
        'Created namespace $namespace (UID $uid), target ${native.target.id}',
      );

      final service = await native.post('$namespacePath/services', {
        'apiVersion': 'v1',
        'kind': 'Service',
        'metadata': {'name': 'protected-service'},
        'spec': {
          'ports': [
            {'port': 80},
          ],
          'selector': {'app': 'protected-service'},
        },
      });
      final volume = await native.post(
        '$namespacePath/persistentvolumeclaims',
        {
          'apiVersion': 'v1',
          'kind': 'PersistentVolumeClaim',
          'metadata': {'name': 'protected-volume'},
          'spec': {
            'storageClassName': '',
            'accessModes': ['ReadWriteOnce'],
            'resources': {
              'requests': {'storage': '1Mi'},
            },
          },
        },
      );
      final bridge = FakeContainerBridge();
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);

      Future<({McpClient client, Future<void> Function() close})> boot() async {
        final kubernetes = KubernetesService(
          open: local.open,
          directoryRegistry: DirectoryRegistry(registryFile),
        );
        final server = GcmMcpServer(
          systemService: SystemService(bridge: bridge),
          containerService: containers,
          kubernetesService: kubernetes,
          port: 0,
          enableJsonResponse: true,
        );
        await server.start();
        final client = McpClient(
          const Implementation(name: 'gcm90-test', version: '1'),
          options: McpClientOptions(protocolVersion: '2025-06-18'),
        );
        var closed = false;
        Future<void> close() async {
          if (closed) return;
          closed = true;
          kubernetes.dispose();
          await client.close();
          await server.stop();
        }

        addTearDown(close);
        await client.connect(
          StreamableHttpClientTransport(
            Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
          ),
        );
        return (client: client, close: close);
      }

      const start = 'kubernetes_workspace_test_start';
      const status = 'kubernetes_workspace_test_status';
      const logs = 'kubernetes_workspace_test_logs';
      var app = await boot();
      Future<Map<String, dynamic>> call(
        String tool,
        Map<String, Object?> args,
      ) async {
        final response = await app.client.callTool(
          CallToolRequest(
            name: 'gcm_call',
            arguments: {
              'tool': tool,
              'arguments': {'directory': directory, ...args},
            },
          ),
        );
        expect(
          response.isError,
          isFalse,
          reason: response.structuredContent.toString(),
        );
        return response.structuredContent!;
      }

      Future<Map<String, dynamic>> run({
        bool keep = false,
        int delay = 0,
        int exit = 0,
      }) async {
        await manifest.writeAsString('''
apiVersion: batch/v1
kind: Job
metadata: {name: check, namespace: $namespace}
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: check
          image: busybox:1.37.0
          imagePullPolicy: IfNotPresent
          command: ["/bin/sh", "-c", "echo gcm90-result; sleep $delay; exit $exit"]
''');
        return call(start, {
          'file': manifest.path,
          'keep': keep,
          'targetId': native.target.id,
          'namespaceUid': uid,
        });
      }

      Map<String, Object?> query(Map<String, dynamic> run) => {
        'runId': run['id'],
      };
      Future<Map<String, dynamic>> finished(Map<String, dynamic> run) async {
        final deadline = DateTime.now().add(const Duration(seconds: 60));
        while (DateTime.now().isBefore(deadline)) {
          final result = await call(status, query(run));
          if (result['finalPod'] != null) return result;
          await Future<void>.delayed(const Duration(milliseconds: 350));
        }
        throw StateError('No final Pod for $run');
      }

      Future<bool> present(String path) async {
        try {
          await native.get(path);
          return true;
        } on GcmException catch (error) {
          if (error.code == GcmErrorCode.notFound) return false;
          rethrow;
        }
      }

      Future<void> reclaimed(Map<String, dynamic> run) async {
        final job = '$jobPath/${run['jobName']}';
        final pod = '$namespacePath/pods/${run['finalPod']['name']}';
        final deadline = DateTime.now().add(const Duration(seconds: 60));
        while ((await present(job) || await present(pod)) &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 350));
        }
        expect(await present(job), isFalse);
        expect(await present(pod), isFalse);
      }

      final kept = await finished(await run(keep: true));
      final first = await finished(await run());
      final firstJob = '$jobPath/${first['jobName']}';
      final firstPod = '$namespacePath/pods/${first['finalPod']['name']}';
      await app.close();
      app = await boot();
      expect(await present(firstJob), isTrue);
      expect(await present(firstPod), isTrue);
      final next = await run(delay: 8, exit: 7);
      expect((await call(status, query(next)))['state'], 'running');
      expect(
        (await call(logs, query(first)))['logs'],
        contains('gcm90-result'),
      );
      await reclaimed(first);
      final failed = await finished(next);
      expect(failed['state'], 'failed');
      expect(failed['executed'], isTrue);
      expect(
        (await call(logs, query(failed)))['logs'],
        contains('gcm90-result'),
      );
      expect(await present('$jobPath/${kept['jobName']}'), isTrue);
      expect(
        await present('$namespacePath/pods/${kept['finalPod']['name']}'),
        isTrue,
      );
      expect(
        (await native.get(
          '$namespacePath/services/protected-service',
        ))['metadata']['uid'],
        service['metadata']['uid'],
      );
      expect(
        (await native.get(
          '$namespacePath/persistentvolumeclaims/protected-volume',
        ))['metadata']['uid'],
        volume['metadata']['uid'],
      );
      expect(
        failed['cleanup'],
        contains(
          allOf(
            containsPair('runId', first['id']),
            containsPair('state', anyOf('accepted', 'deleting', 'gone')),
          ),
        ),
      );
      // ignore: avoid_print
      print(
        'Reclaimed Job ${first['jobUid']} and Pod ${first['finalPod']['uid']}; retained Job/Pod ${failed['jobUid']}/${failed['finalPod']['uid']} and kept Job/Pod ${kept['jobUid']}/${kept['finalPod']['uid']}; Service ${service['metadata']['uid']}; PVC ${volume['metadata']['uid']}',
      );

      final succeeded = await finished(await run());
      expect(succeeded['state'], 'succeeded');
      await reclaimed(failed);
      expect(await present('$jobPath/${succeeded['jobName']}'), isTrue);
      expect(
        await present('$namespacePath/pods/${succeeded['finalPod']['name']}'),
        isTrue,
      );
      // ignore: avoid_print
      print(
        'Reclaimed failed Job/Pod ${failed['jobUid']}/${failed['finalPod']['uid']}; retained successful Job/Pod ${succeeded['jobUid']}/${succeeded['finalPod']['uid']}',
      );
    },
    skip: Platform.environment['GCM_TEST_KUBERNETES_RETENTION'] != '1',
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

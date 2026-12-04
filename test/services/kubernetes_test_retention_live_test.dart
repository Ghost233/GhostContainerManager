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
  final historical =
      Platform.environment['GCM_TEST_KUBERNETES_HISTORICAL'] == '1';
  final persistent = Platform.environment['GCM_TEST_KUBERNETES_PVC'] == '1';
  test(
    persistent
        ? 'preserves bound PVC data and a running Service across test round reclamation'
        : 'retains real Kubernetes results across restart and reclaims the old round after a failed test',
    () async {
      final prefix = persistent ? 'gcm-pvc' : (historical ? 'gcm92' : 'gcm90');
      final root = await (await Directory('.tooling').create(recursive: true))
          .createTemp('$prefix-');
      if (!persistent) addTearDown(() => root.delete(recursive: true));
      final directory = await root.resolveSymbolicLinks();
      final namespace = '$prefix-${DateTime.now().microsecondsSinceEpoch}';
      final registryFile = File('$directory/registry.json');
      final manifest = File('$directory/job.yaml');
      final local = const LocalKubernetes();
      final native = await local.open() as KubernetesWriteSession;
      addTearDown(native.close);
      if (persistent) {
        expect(historical, isFalse, reason: 'Select the PVC scenario alone');
        expect(native.target.context, 'orbstack');
        final targetId = Platform.environment['GCM_TEST_KUBERNETES_TARGET_ID'];
        expect(
          targetId,
          isNotEmpty,
          reason: 'Provide the verified cluster UID',
        );
        expect(native.target.id, targetId);
        final storageClass = await native.get(
          '/apis/storage.k8s.io/v1/storageclasses/local-path',
        );
        expect(storageClass['provisioner'], 'rancher.io/local-path');
        expect(storageClass['volumeBindingMode'], 'WaitForFirstConsumer');
        expect(storageClass['reclaimPolicy'], 'Delete');
      }
      final namespacePath = '/api/v1/namespaces/$namespace';
      final jobPath = '/apis/batch/v1/namespaces/$namespace/jobs';
      final servicePath = '$namespacePath/services/protected-service';
      final claimPath =
          '$namespacePath/persistentvolumeclaims/protected-volume';
      final servicePodPath = '$namespacePath/pods/protected-service';
      final created = await native.post('/api/v1/namespaces', {
        'apiVersion': 'v1',
        'kind': 'Namespace',
        'metadata': {'name': namespace},
      });
      final uid = created['metadata']['uid'] as String;
      var assertionsPassed = false;
      String? pvPath;
      String? pvUid;
      final deletion = await File('$directory/delete-namespace.json')
          .writeAsString(
            jsonEncode({
              'apiVersion': 'v1',
              'kind': 'DeleteOptions',
              'preconditions': {'uid': uid},
            }),
          );
      addTearDown(() async {
        if (persistent) {
          if (!assertionsPassed) {
            // ignore: avoid_print
            print('Preserved namespace $namespace (UID $uid) and $directory');
            return;
          }
          expect((await native.get(namespacePath))['metadata']['uid'], uid);
          expect((await native.get(pvPath!))['metadata']['uid'], pvUid);
          // The local session verifies the OrbStack listener and cluster UID
          // again immediately before sending the UID-preconditioned DELETE.
          await (native as KubernetesTestDeleteSession).deleteTestObject(
            namespacePath,
            uid,
            null,
          );
          await _waitForRemoval(native, namespacePath);
          await _waitForRemoval(native, pvPath!);
          // ignore: avoid_print
          print(
            'Cleaned namespace $namespace (UID $uid); reclaimed $pvPath (UID $pvUid)',
          );
          return;
        }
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
      if (persistent) {
        // ignore: avoid_print
        print('Evidence directory $directory');
      }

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
            'storageClassName': persistent ? 'local-path' : '',
            'accessModes': ['ReadWriteOnce'],
            'resources': {
              'requests': {'storage': '1Mi'},
            },
          },
        },
      );
      final pvcUid = volume['metadata']['uid'] as String;
      Future<ProcessResult> kubectl(List<String> args) =>
          Process.run('kubectl', [
            if (persistent) ...[
              '--kubeconfig',
              '${Platform.environment['HOME']}/.orbstack/k8s/config.yml',
              '--server',
              native.target.server.toString(),
            ],
            '--context',
            native.target.context,
            '--namespace',
            namespace,
            ...args,
          ]);
      final marker = persistent ? 'data-$namespace' : 'gcm92-data';
      const markerFile = '/data/gcm92-marker';
      Future<void> checkData() async {
        final read = await kubectl([
          'exec',
          'protected-service',
          '--',
          'cat',
          markerFile,
        ]);
        expect(read.exitCode, 0, reason: read.stderr.toString());
        expect(read.stdout.toString().trim(), marker);
      }

      String? servicePodUid;
      if (historical || persistent) {
        final servicePod = await native.post('$namespacePath/pods', {
          'apiVersion': 'v1',
          'kind': 'Pod',
          'metadata': {
            'name': 'protected-service',
            'labels': {'app': 'protected-service'},
          },
          'spec': {
            'containers': [
              {
                'name': 'server',
                'image': 'busybox:1.37.0',
                if (persistent) 'imagePullPolicy': 'Never',
                'command': [
                  '/bin/sh',
                  '-c',
                  if (persistent)
                    'exec httpd -f -p 80 -h /data'
                  else
                    'echo gcm92-data > $markerFile; exec httpd -f -p 80 -h /data',
                ],
                if (persistent)
                  'readinessProbe': {
                    'tcpSocket': {'port': 80},
                  },
                'volumeMounts': [
                  {'name': 'data', 'mountPath': '/data'},
                ],
              },
            ],
            'volumes': [
              {
                'name': 'data',
                if (persistent)
                  'persistentVolumeClaim': {'claimName': 'protected-volume'}
                else
                  'emptyDir': <String, Object?>{},
              },
            ],
          },
        });
        servicePodUid = servicePod['metadata']['uid'] as String;
        if (persistent) {
          // ignore: avoid_print
          print(
            'Created PVC UID $pvcUid, service Pod UID $servicePodUid, Service UID ${service['metadata']['uid']}',
          );
        }
        final ready = await kubectl([
          'wait',
          '--for=condition=Ready',
          'pod/protected-service',
          '--timeout=60s',
        ]);
        expect(ready.exitCode, 0, reason: ready.stderr.toString());
        if (persistent) {
          final claim = await native.get(claimPath);
          expect(claim['metadata']['uid'], pvcUid);
          expect(claim['status']['phase'], 'Bound');
          final volumeName = claim['spec']['volumeName'] as String;
          expect(volumeName, 'pvc-$pvcUid');
          pvPath = '/api/v1/persistentvolumes/$volumeName';
          final pv = await native.get(pvPath);
          pvUid = pv['metadata']['uid'] as String;
          // ignore: avoid_print
          print('Bound PVC $pvcUid to $pvPath (UID $pvUid)');
          expect(
            pv['metadata']['annotations']['pv.kubernetes.io/provisioned-by'],
            'rancher.io/local-path',
          );
          expect(pv['spec']['persistentVolumeReclaimPolicy'], 'Delete');
          expect(pv['spec']['storageClassName'], 'local-path');
          expect(pv['spec']['claimRef'], containsPair('namespace', namespace));
          expect(
            pv['spec']['claimRef'],
            containsPair('name', 'protected-volume'),
          );
          expect(pv['spec']['claimRef'], containsPair('uid', pvcUid));
          expect(pv['status']['phase'], 'Bound');
          expect((await native.get(namespacePath))['metadata']['uid'], uid);
          expect(
            (await native.get(servicePodPath))['metadata']['uid'],
            servicePodUid,
          );
          final write = await kubectl([
            'exec',
            'protected-service',
            '--',
            '/bin/sh',
            '-c',
            r'printf "%s\n" "$1" > "$2"',
            'sh',
            marker,
            markerFile,
          ]);
          expect(write.exitCode, 0, reason: write.stderr.toString());
        }
        await checkData();
      }

      Future<void> checkService() async {
        final running = await native.get(servicePodPath);
        expect(running['metadata']['uid'], servicePodUid);
        expect(running['status']['phase'], 'Running');
        if (persistent) {
          final container =
              (running['status']['containerStatuses'] as List).single;
          expect(container['ready'], isTrue);
          expect(container['restartCount'], 0);
          final claim = await native.get(claimPath);
          expect(claim['metadata']['uid'], pvcUid);
          expect(claim['status']['phase'], 'Bound');
          final pv = await native.get(pvPath!);
          expect(pv['metadata']['uid'], pvUid);
          expect(pv['spec']['claimRef'], containsPair('uid', pvcUid));
          expect(pv['status']['phase'], 'Bound');
          final endpoint = await native.get(servicePath);
          expect(endpoint['metadata']['uid'], service['metadata']['uid']);
        }
        await checkData();
        final http = await kubectl([
          'exec',
          'protected-service',
          '--',
          'wget',
          '-T',
          '10',
          '-qO-',
          'http://protected-service/gcm92-marker',
        ]);
        expect(http.exitCode, 0, reason: http.stderr.toString());
        expect(http.stdout.toString().trim(), marker);
        // ignore: avoid_print
        print(
          'Service HTTP endpoint and mounted data returned $marker; Pod $servicePodUid; PVC $pvcUid',
        );
      }

      if (persistent) await checkService();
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
              'arguments': {
                if (tool != 'kubernetes_resource_list') 'directory': directory,
                ...args,
              },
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
          imagePullPolicy: ${persistent ? 'Never' : 'IfNotPresent'}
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
      String? unknownUid;
      String? oldContainerId;
      const unknown = 'legacy-test-pod';
      Future<Map<String, dynamic>> inventory() =>
          call('kubernetes_resource_list', {
            'namespace': namespace,
            'namespaceUid': uid,
            'targetId': native.target.id,
          });
      Map<String, dynamic> podFrom(Map<String, dynamic> listing, String name) =>
          (listing['resources'] as List)
              .cast<Map<String, dynamic>>()
              .singleWhere(
                (resource) =>
                    resource['kind'] == 'Pod' && resource['name'] == name,
              );
      if (historical) {
        final before = await native.get(firstPod);
        oldContainerId =
            ((before['status']['containerStatuses'] as List)
                    .single['containerID'])
                as String;
        final legacy = await native.post('$namespacePath/pods', {
          'apiVersion': 'v1',
          'kind': 'Pod',
          'metadata': {'name': unknown},
          'spec': {
            'restartPolicy': 'Never',
            'containers': [
              {
                'name': 'check',
                'image': 'busybox:1.37.0',
                'command': ['/bin/sh', '-c', 'echo historical-marker; exit 7'],
              },
            ],
          },
        });
        unknownUid = legacy['metadata']['uid'] as String;
        final orphaning = await File('$directory/orphan-job.json')
            .writeAsString(
              jsonEncode({
                'apiVersion': 'v1',
                'kind': 'DeleteOptions',
                'propagationPolicy': 'Orphan',
                'preconditions': {'uid': first['jobUid']},
              }),
            );
        await app.close();
        final orphaned = await Process.run('kubectl', [
          '--context',
          native.target.context,
          'delete',
          '--raw',
          firstJob,
          '-f',
          orphaning.path,
        ]);
        expect(orphaned.exitCode, 0, reason: orphaned.stderr.toString());
        final deadline = DateTime.now().add(const Duration(seconds: 60));
        while ((await present(firstJob) ||
                (await native.get(
                      '$namespacePath/pods/$unknown',
                    ))['status']['phase'] !=
                    'Failed') &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
        expect(await present(firstJob), isFalse);
        final orphan = await native.get(firstPod);
        expect(orphan['metadata']['uid'], first['finalPod']['uid']);
        expect(orphan['metadata']['ownerReferences'], anyOf(isNull, isEmpty));
        // ignore: avoid_print
        print(
          'Orphaned exact Job ${first['jobUid']}; saved Pod ${orphan['metadata']['uid']}; unknown Pod $unknownUid; node ${before['spec']['nodeName']}; runtime $oldContainerId',
        );
      }
      await app.close();
      app = await boot();
      expect(await present(firstJob), !historical);
      expect(await present(firstPod), isTrue);
      if (historical) {
        for (var i = 0; i < 2; i++) {
          final listing = await inventory();
          expect(
            podFrom(
              listing,
              first['finalPod']['name'] as String,
            )['testRecordState'],
            'identified',
          );
          final pending = podFrom(listing, unknown);
          expect(pending['uid'], unknownUid);
          expect(pending['testRecordState'], 'pendingIdentification');
          expect(await present(firstPod), isTrue);
        }
      }
      final next = await run(delay: 8, exit: 7);
      expect((await call(status, query(next)))['state'], 'running');
      if (historical) {
        expect(await present(firstPod), isTrue);
      } else {
        expect(
          (await call(logs, query(first)))['logs'],
          contains('gcm90-result'),
        );
      }
      await reclaimed(first);
      final failed = await finished(next);
      if (historical) {
        final pending = podFrom(await inventory(), unknown);
        expect(pending['uid'], unknownUid);
        expect(pending['testRecordState'], 'pendingIdentification');
        expect(failed['nodeResourceState'], 'unverified');
        final runtime = await Process.run('docker', [
          '--context',
          'orbstack',
          'container',
          'inspect',
          '--format',
          '{{.Id}} {{.State.Status}}',
          oldContainerId!.split('://').last,
        ]);
        // ignore: avoid_print
        print(
          'Pod API record absent; separate runtime inspection exit ${runtime.exitCode}: ${runtime.stdout}${runtime.stderr}',
        );
      }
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
        (await native.get(servicePath))['metadata']['uid'],
        service['metadata']['uid'],
      );
      expect(
        (await native.get(claimPath))['metadata']['uid'],
        volume['metadata']['uid'],
      );
      if (historical || persistent) await checkService();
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
      if (persistent) await checkService();
      assertionsPassed = true;
    },
    skip:
        !historical &&
        !persistent &&
        Platform.environment['GCM_TEST_KUBERNETES_RETENTION'] != '1',
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

Future<void> _waitForRemoval(KubernetesReadSession native, String path) async {
  final deadline = DateTime.now().add(const Duration(seconds: 90));
  while (DateTime.now().isBefore(deadline)) {
    try {
      await native.get(path);
    } on GcmException catch (error) {
      if (error.code == GcmErrorCode.notFound) return;
      rethrow;
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  throw StateError('Resource still present after namespace deletion: $path');
}

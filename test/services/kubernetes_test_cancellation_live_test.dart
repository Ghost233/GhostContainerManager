import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/local_kubernetes.dart';

void main() {
  test(
    'cancels a live Job while retaining the previous native result and isolation',
    () async {
      final root = await (await Directory('.tooling').create(recursive: true))
          .createTemp('gcm94-');
      addTearDown(() => root.delete(recursive: true));
      final directory = await root.resolveSymbolicLinks();
      final manifest = File('$directory/job.yaml');
      const local = LocalKubernetes();
      final native = await local.open() as KubernetesWriteSession;
      addTearDown(native.close);
      expect(native.target.context, 'orbstack');
      expect(native.target.server.host, '127.0.0.1');
      final namespace = 'gcm94-${DateTime.now().microsecondsSinceEpoch}';
      final namespacePath = '/api/v1/namespaces/$namespace';
      final created = await native.post('/api/v1/namespaces', {
        'apiVersion': 'v1',
        'kind': 'Namespace',
        'metadata': {'name': namespace},
      });
      final uid = created['metadata']['uid'] as String;
      final deletion = File('$directory/delete-namespace.json');
      addTearDown(() async {
        await deletion.writeAsString(
          jsonEncode({
            'apiVersion': 'v1',
            'kind': 'DeleteOptions',
            'preconditions': {'uid': uid},
          }),
        );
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
      final service = KubernetesService(
        open: local.open,
        directoryRegistry: DirectoryRegistry(File('$directory/registry.json')),
        testObservationInterval: const Duration(milliseconds: 300),
      );
      addTearDown(service.dispose);

      final servicePath = '$namespacePath/services/gcm94-existing';
      final existingService = await native.post('$namespacePath/services', {
        'apiVersion': 'v1',
        'kind': 'Service',
        'metadata': {'name': 'gcm94-existing'},
        'spec': {
          'ports': [
            {'port': 80},
          ],
        },
      });
      const publicPath = '/api/v1/namespaces/kube-public';
      const otherPath = '/api/v1/namespaces/wallet-trade-k3s-local';
      Future<Object?> identity(String path) async =>
          (await native.get(path))['metadata']['uid'];
      final publicUid = await identity(publicPath);
      final otherUid = await identity(otherPath);
      Future<Map<String, Object?>> identities(String collection) async => {
        for (final item in (await native.get(collection))['items'] as List)
          item['metadata']['name'] as String: item['metadata']['uid'],
      };
      final otherBefore = await identities('$otherPath/services');
      final publicBefore = await identities('$publicPath/configmaps');

      Future<KubernetesTestStatus> start(String command) async {
        await manifest.writeAsString('''
apiVersion: batch/v1
kind: Job
metadata: {name: check, namespace: $namespace}
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      terminationGracePeriodSeconds: 3
      containers:
        - name: check
          image: busybox:1.37.0
          imagePullPolicy: Never
          command: ["/bin/sh", "-c", "$command"]
''');
        return service.startWorkspaceTest(
          directory: directory,
          file: manifest.path,
          expectedTargetId: native.target.id,
          expectedNamespaceUid: uid,
        );
      }

      Future<KubernetesTestStatus> observe(
        String runId,
        bool Function(KubernetesTestStatus) matches,
      ) async {
        final deadline = DateTime.now().add(const Duration(seconds: 50));
        KubernetesTestStatus status;
        do {
          status = await service.workspaceTestStatus(directory, runId: runId);
          if (matches(status)) return status;
          await Future<void>.delayed(const Duration(milliseconds: 300));
        } while (DateTime.now().isBefore(deadline));
        fail('Expected state not reached: ${status.toWire()}');
      }

      final previous = await start('echo gcm94-previous');
      final completed = await observe(
        previous.run.id,
        (status) => status.finalPod != null,
      );
      final current = await start('echo gcm94-current; sleep 90');
      final running = await observe(
        current.run.id,
        (status) => status.pods.any((pod) => pod.phase == 'Running'),
      );
      final activePod = running.pods.single;
      final requested = await service.cancelWorkspaceTest(
        directory: directory,
        runId: current.run.id,
      );
      expect(
        requested.state,
        anyOf(
          KubernetesTestState.cancellationUnconfirmed,
          KubernetesTestState.cancelled,
        ),
        reason: requested.toWire().toString(),
      );
      final cleaned = await observe(
        current.run.id,
        (status) => status.run.cleanup == KubernetesTestCleanup.gone,
      );
      expect(cleaned.state, KubernetesTestState.cancelled);
      final jobs =
          (await native.get(
                '/apis/batch/v1/namespaces/$namespace/jobs',
              ))['items']
              as List;
      final pods = (await native.get('$namespacePath/pods'))['items'] as List;
      expect(jobs.map((item) => item['metadata']['uid']), [
        previous.run.jobUid,
      ]);
      expect(pods.map((item) => item['metadata']['uid']), [
        completed.finalPod!.uid,
      ]);
      final logs = await service.workspaceTestLogs(
        directory,
        runId: previous.run.id,
      );
      expect(logs.logs, contains('gcm94-previous'));
      expect(await identity(servicePath), existingService['metadata']['uid']);
      expect(await identity(otherPath), otherUid);
      expect(await identities('$otherPath/services'), otherBefore);
      expect(await identity(publicPath), publicUid);
      expect(await identities('$publicPath/configmaps'), publicBefore);
      // ignore: avoid_print
      print(
        'Cancelled Job ${current.run.jobName} (${current.run.jobUid}) and Pod ${activePod.name} (${activePod.uid}); API cleanup=${cleaned.run.cleanup?.name}',
      );
      // ignore: avoid_print
      print(
        'Retained previous Job ${previous.run.jobUid}, Pod ${completed.finalPod!.uid}, Service ${await identity(servicePath)}; verified other namespace $otherUid (${otherBefore.length} Service identities), public namespace $publicUid (${publicBefore.length} ConfigMap identities)',
      );
    },
    skip: Platform.environment['GCM_TEST_KUBERNETES_CANCEL'] != '1',
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

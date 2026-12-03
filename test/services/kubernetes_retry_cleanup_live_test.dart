import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/local_kubernetes.dart';

void main() {
  test(
    'cleans a replaced native Pod and keeps the final failure with its logs',
    () async {
      final root = await (await Directory('.tooling').create(recursive: true))
          .createTemp('gcm91-');
      addTearDown(() => root.delete(recursive: true));
      final directory = await root.resolveSymbolicLinks();
      final manifest = File('$directory/job.yaml');
      const local = LocalKubernetes();
      final native = await local.open() as KubernetesWriteSession;
      addTearDown(native.close);
      final namespace = 'gcm91-${DateTime.now().microsecondsSinceEpoch}';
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

      Future<KubernetesTestStatus> start(int backoffLimit) async {
        await manifest.writeAsString('''
apiVersion: batch/v1
kind: Job
metadata: {name: check, namespace: $namespace}
spec:
  backoffLimit: $backoffLimit
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: check
          image: busybox:1.37.0
          imagePullPolicy: IfNotPresent
          command: ["/bin/sh", "-c", "echo gcm91-result; sleep 4; exit 7"]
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
        final deadline = DateTime.now().add(const Duration(seconds: 75));
        KubernetesTestStatus status;
        do {
          status = await service.workspaceTestStatus(directory, runId: runId);
          if (matches(status)) return status;
          await Future<void>.delayed(const Duration(milliseconds: 200));
        } while (DateTime.now().isBefore(deadline));
        fail('Expected state not reached: ${status.toWire()}');
      }

      final retried = await start(1);
      final replacementRunning = await observe(
        retried.run.id,
        (status) =>
            status.state == KubernetesTestState.running &&
            status.pods.any((pod) => pod.phase == 'Failed') &&
            status.pods.any((pod) => pod.phase == 'Running'),
      );
      final old = replacementRunning.pods.singleWhere(
        (pod) => pod.phase == 'Failed',
      );
      expect(
        (await native.get(
          '$namespacePath/pods/${old.name}',
        ))['metadata']['uid'],
        old.uid,
      );
      final failed = await observe(
        retried.run.id,
        (status) =>
            status.retryPodCleanup[old.name] == KubernetesTestCleanup.gone,
      );
      expect(failed.state, KubernetesTestState.failed);
      expect(failed.pods, hasLength(1));
      expect(failed.finalPod?.uid, isNot(old.uid));
      expect(failed.run.jobUid, retried.run.jobUid);
      final retriedLogs = await service.workspaceTestLogs(
        directory,
        runId: retried.run.id,
      );
      expect(retriedLogs.logs, contains('gcm91-result'));
      // ignore: avoid_print
      print(
        'Reclaimed ${old.name} (${old.uid}); retained Job/Pod ${failed.run.jobUid}/${failed.finalPod?.uid}',
      );

      final single = await start(0);
      final finalFailure = await observe(
        single.run.id,
        (status) =>
            status.state == KubernetesTestState.failed &&
            status.finalPod != null,
      );
      expect(finalFailure.pods, hasLength(1));
      expect(finalFailure.retryPodCleanup, isEmpty);
      expect(
        (await native.get(
          '$namespacePath/pods/${finalFailure.finalPod!.name}',
        ))['metadata']['uid'],
        finalFailure.finalPod!.uid,
      );
      final singleLogs = await service.workspaceTestLogs(
        directory,
        runId: single.run.id,
      );
      expect(singleLogs.logs, contains('gcm91-result'));
      // ignore: avoid_print
      print(
        'Retained no-retry final failure Job/Pod ${finalFailure.run.jobUid}/${finalFailure.finalPod!.uid}',
      );
    },
    skip: Platform.environment['GCM_TEST_KUBERNETES_RETRY_CLEANUP'] != '1',
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/local_kubernetes.dart';

void main() {
  test(
    'reclaims a native Job whose test container never started',
    () async {
      final root = await (await Directory('.tooling').create(recursive: true))
          .createTemp('gcm93-');
      addTearDown(() => root.delete(recursive: true));
      final directory = await root.resolveSymbolicLinks();
      final manifest = File('$directory/job.yaml');
      const local = LocalKubernetes();
      final native = await local.open() as KubernetesWriteSession;
      addTearDown(native.close);
      expect(native.target.context, 'orbstack');
      expect(native.target.server.host, '127.0.0.1');
      final namespace = 'gcm93-${DateTime.now().microsecondsSinceEpoch}';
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

      Future<KubernetesTestStatus> start({bool failBeforeTest = false}) async {
        await manifest.writeAsString('''
apiVersion: batch/v1
kind: Job
metadata: {name: check, namespace: $namespace}
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
${failBeforeTest ? '''      initContainers:
        - name: prepare
          image: busybox:1.37.0
          imagePullPolicy: Never
          command: ["/bin/sh", "-c", "sleep 2; exit 23"]
''' : ''}      containers:
        - name: check
          image: busybox:1.37.0
          imagePullPolicy: Never
          command: ["/bin/sh", "-c", "echo gcm93-result"]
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

      final serviceObject = await native.post('$namespacePath/services', {
        'apiVersion': 'v1',
        'kind': 'Service',
        'metadata': {'name': 'unrelated'},
        'spec': {
          'ports': [
            {'port': 80},
          ],
        },
      });
      final previous = await start();
      final completed = await observe(
        previous.run.id,
        (status) => status.run.executed,
      );
      expect(completed.state, KubernetesTestState.succeeded);
      final previousPod = completed.finalPod!;
      final next = await start(failBeforeTest: true);
      final nextJobPath =
          '/apis/batch/v1/namespaces/$namespace/jobs/${next.run.jobName}';
      final pending = await observe(
        next.run.id,
        (status) =>
            status.state == KubernetesTestState.running &&
            status.pods.isNotEmpty,
      );
      final startupPod = pending.pods.single;
      expect(pending.run.cleanup, isNull);
      try {
        final failure = await observe(
          next.run.id,
          (status) => status.run.cleanup == KubernetesTestCleanup.gone,
        );
        expect(failure.state, KubernetesTestState.startupFailed);
        expect(failure.reason, contains('BackoffLimitExceeded'));
        expect(failure.reason, contains('prepare'));
        expect(failure.reason, contains('23'));
        expect(failure.run.executed, isFalse);
      } catch (_) {
        // Preserve runtime evidence in the test log before namespace teardown.
        for (final path in [
          nextJobPath,
          '$namespacePath/pods/${startupPod.name}',
        ]) {
          try {
            // ignore: avoid_print
            print(await native.get(path));
          } catch (_) {}
        }
        rethrow;
      }
      for (final path in [
        nextJobPath,
        '$namespacePath/pods/${startupPod.name}',
      ]) {
        await expectLater(
          native.get(path),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.notFound,
            ),
          ),
        );
      }
      final retained = await service.workspaceTestStatus(
        directory,
        runId: previous.run.id,
      );
      expect(retained.run.jobUid, previous.run.jobUid);
      expect(retained.finalPod?.uid, previousPod.uid);
      expect(
        (await service.workspaceTestLogs(
          directory,
          runId: previous.run.id,
        )).logs,
        contains('gcm93-result'),
      );
      expect(
        (await native.get(
          '$namespacePath/services/unrelated',
        ))['metadata']['uid'],
        serviceObject['metadata']['uid'],
      );
      // ignore: avoid_print
      print(
        'Reclaimed ${next.run.jobName} (${next.run.jobUid}) and ${startupPod.name} (${startupPod.uid}); retained ${previous.run.jobUid}/${previousPod.uid} and Service ${serviceObject['metadata']['uid']}',
      );
    },
    skip: Platform.environment['GCM_TEST_KUBERNETES_STARTUP_FAILURE'] != '1',
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

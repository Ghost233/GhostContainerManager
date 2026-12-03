import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/local_kubernetes.dart';

void main() {
  final image = Platform.environment['GCM_TEST_KUBERNETES_RECONCILE_IMAGE'];
  test(
    'keeps native results across a Kubernetes disconnect and GCM restart',
    () async {
      final directory = await (await Directory(
        '.tooling',
      ).create()).createTemp('gcm89-live-');
      addTearDown(() => directory.delete(recursive: true));
      final namespace = 'gcm89-${DateTime.now().microsecondsSinceEpoch}';
      final namespacePath = '/api/v1/namespaces/$namespace';
      const local = LocalKubernetes();
      final native = await local.open() as KubernetesWriteSession;
      addTearDown(native.close);
      final created = await native.post('/api/v1/namespaces', {
        'apiVersion': 'v1',
        'kind': 'Namespace',
        'metadata': {'name': namespace},
      });
      final uid = created['metadata']['uid'] as String;
      addTearDown(() async {
        final preconditions = await File('${directory.path}/delete.json')
            .writeAsString(
              jsonEncode({
                'apiVersion': 'v1',
                'kind': 'DeleteOptions',
                'preconditions': {'uid': uid},
              }),
            );
        final removed = await Process.run('kubectl', [
          '--context',
          native.target.context,
          'delete',
          '--raw',
          namespacePath,
          '-f',
          preconditions.path,
        ]);
        expect(removed.exitCode, 0, reason: removed.stderr.toString());
        final waited = await Process.run('kubectl', [
          '--context',
          native.target.context,
          'wait',
          '--for=delete',
          'namespace/$namespace',
          '--timeout=60s',
        ]);
        expect(waited.exitCode, 0, reason: waited.stderr.toString());
        // ignore: avoid_print
        print('Cleaned $namespace ($uid) with a UID precondition');
      });
      // ignore: avoid_print
      print('Created $namespace ($uid)');
      final path = directory.absolute.path;
      final manifest = await File('$path/job.yaml').writeAsString('''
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
          image: $image
          imagePullPolicy: IfNotPresent
          command: ["/bin/sh", "-c", "echo gcm89-result; sleep 8"]
''');
      var disconnected = false;
      KubernetesService boot() => KubernetesService(
        directoryRegistry: DirectoryRegistry(File('$path/registry.json')),
        open: () async {
          if (disconnected) {
            throw const GcmException(GcmErrorCode.timeout, 'synthetic timeout');
          }
          return local.open();
        },
      );
      Future<KubernetesTestStatus> run(KubernetesService app) =>
          app.startWorkspaceTest(directory: path, file: manifest.path);
      final firstApp = boot();
      final first = await run(firstApp);
      final jobPath =
          '/apis/batch/v1/namespaces/$namespace/jobs/${first.run.jobName}';
      final restarted = boot();
      await expectLater(
        run(restarted),
        throwsA(
          isA<GcmException>().having(
            (error) => error.message,
            'message',
            contains('工作区忙'),
          ),
        ),
      );
      disconnected = true;
      final unavailable = await restarted.workspaceTestStatus(
        path,
        runId: first.run.id,
      );
      expect(unavailable.reason, contains('状态暂无法确认'));
      await expectLater(
        run(restarted),
        throwsA(
          isA<GcmException>().having(
            (error) => error.message,
            'message',
            contains('状态暂无法确认'),
          ),
        ),
      );
      final before = await native.get(jobPath);
      expect(before['metadata']['uid'], first.run.jobUid);
      // Await the native result with no observer from GCM.
      final complete = await Process.run('kubectl', [
        '--context',
        native.target.context,
        '-n',
        namespace,
        'wait',
        '--for=condition=complete',
        'job/${first.run.jobName}',
        '--timeout=60s',
      ]);
      expect(complete.exitCode, 0, reason: complete.stderr.toString());
      disconnected = false;
      final recovered = boot();
      final next = await run(recovered);
      expect(next.run.jobUid, isNot(first.run.jobUid));
      final previous = await recovered.workspaceTestStatus(
        path,
        runId: first.run.id,
      );
      expect(previous.state, KubernetesTestState.succeeded);
      expect(previous.finalPod?.uid, isNotEmpty);
      final log = await recovered.workspaceTestLogs(path, runId: first.run.id);
      expect(log.logs, contains('gcm89-result'));
      // ignore: avoid_print
      print(
        'Native Job UIDs: ${first.run.jobUid}, ${next.run.jobUid}; '
        'retained Pod ${previous.finalPod?.uid}',
      );
    },
    skip: image == null,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

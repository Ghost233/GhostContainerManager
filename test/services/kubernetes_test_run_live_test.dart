import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_test_run.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/local_kubernetes.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

void main() {
  final image = Platform.environment['GCM_TEST_KUBERNETES_JOB_IMAGE'];
  test(
    'runs and retains native test rounds through gcm_call',
    () async {
      final root = await (await Directory('.tooling').create(recursive: true))
          .createTemp('gcm88-');
      addTearDown(() => root.delete(recursive: true));
      final namespace = 'gcm88-${DateTime.now().microsecondsSinceEpoch}';
      final directory = root.absolute.path;
      final manifest = File('$directory/job.yaml');
      final registry = DirectoryRegistry(File('$directory/registry.json'));
      final bridge = FakeContainerBridge();
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);
      final local = const LocalKubernetes();
      final native = await local.open();
      addTearDown(native.close);
      final target = native.target;
      final second = await Directory('$directory/second').create();
      final secondNamespace = '$namespace-second';
      final publicNamespace = '$namespace-public';
      String? publicUid;
      final secondFile = File('${second.path}/job.yaml');
      final submissions = <String>[];
      var disconnectAfterPost = false;
      var disconnectBeforePost = false;
      final server = GcmMcpServer(
        systemService: SystemService(bridge: bridge),
        containerService: containers,
        kubernetesService: KubernetesService(
          lookupOwnership: (targetId, uid) async =>
              targetId == target.id && uid == publicUid
              ? const KubernetesOwnership.public()
              : null,
          open: () async => _ObservingSession(
            await local.open() as KubernetesWriteSession,
            (session, path, body) async {
              final id =
                  body['metadata']['labels'][KubernetesTestRun.label] as String;
              final records = await registry.kubernetesTestRuns(
                path.contains(secondNamespace) ? second.path : directory,
              );
              expect(records.first.id, id);
              expect(records.first.jobName, body['metadata']['name']);
              expect(records.first.jobUid, isNull);
              submissions.add(id);
              if (disconnectBeforePost) throw _timeout;
              final response = await session.post(path, body);
              if (disconnectAfterPost) throw _timeout;
              return response;
            },
          ),
          directoryRegistry: registry,
        ),
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);
      final client = McpClient(
        const Implementation(name: 'gcm88-test', version: '1'),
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
        String? error,
      }) async {
        final response = await client.callTool(
          CallToolRequest(
            name: 'gcm_call',
            arguments: {'tool': tool, 'arguments': arguments},
          ),
        );
        final data = response.structuredContent!;
        expect(response.isError, error != null, reason: data.toString());
        if (error != null) {
          expect(data['error']['code'], error, reason: data.toString());
        }
        return data;
      }

      const start = 'kubernetes_workspace_test_start';
      const status = 'kubernetes_workspace_test_status';
      const logs = 'kubernetes_workspace_test_logs';
      final args = <String, Object?>{
        'directory': directory,
        'file': manifest.path,
        'targetId': target.id,
      };
      String job({
        int exit = 0,
        int delay = 0,
        int retries = 0,
        String extra = '',
        String? inNamespace,
      }) =>
          '''
apiVersion: batch/v1
kind: Job
metadata: {name: check, namespace: ${inNamespace ?? namespace}}
spec:
  backoffLimit: $retries
  $extra
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: check
          image: $image
          imagePullPolicy: IfNotPresent
          command: ["/bin/sh", "-c", "echo gcm88-result; sleep $delay; exit $exit"]
''';
      final rejectedConfig = job(extra: 'ttlSecondsAfterFinished: 0');
      await manifest.writeAsString(rejectedConfig);
      final rejected = await call(start, args, error: 'INVALID_ARGUMENT');
      expect(rejected['error']['message'], contains('ttlSecondsAfterFinished'));
      expect(await manifest.readAsString(), rejectedConfig);
      expect(submissions, isEmpty);

      Future<String> createNamespace(String name) async {
        final created = await (native as KubernetesWriteSession).post(
          '/api/v1/namespaces',
          {
            'apiVersion': 'v1',
            'kind': 'Namespace',
            'metadata': {'name': name},
          },
        );
        final uid = created['metadata']['uid'] as String;
        final deletion = await File('$directory/delete-$name.json')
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
            target.context,
            'delete',
            '--raw',
            '/api/v1/namespaces/$name',
            '-f',
            deletion.path,
          ]);
          expect(reply.exitCode, 0, reason: reply.stderr.toString());
          final wait = await Process.run('kubectl', [
            '--context',
            target.context,
            'wait',
            '--for=delete',
            'namespace/$name',
            '--timeout=60s',
          ]);
          expect(wait.exitCode, 0, reason: wait.stderr.toString());
          // ignore: avoid_print
          print('Cleaned namespace $name (UID $uid)');
        });
        // ignore: avoid_print
        print('Created namespace $name (UID $uid)');
        return uid;
      }

      await manifest.writeAsString(job(delay: 10));
      final uid = await createNamespace(namespace);
      final stale = await call(start, {
        ...args,
        'namespaceUid': 'stale-uid',
      }, error: 'CONFLICT');
      expect(stale['error']['message'], contains('命名空间已变更'));
      expect(await registry.kubernetesNamespaceOwner(target.id, uid), isNull);
      expect(submissions, isEmpty);
      publicUid = await createNamespace(publicNamespace);
      await secondFile.writeAsString(job(inNamespace: publicNamespace));
      final publicResult = await call(start, {
        'directory': second.path,
        'file': secondFile.path,
      }, error: 'CONFLICT');
      expect(publicResult['error']['message'], contains('公共区'));
      expect(
        await registry.kubernetesNamespaceOwner(target.id, publicUid),
        isNull,
      );
      final secondUid = await createNamespace(secondNamespace);
      final started = await call(start, args);
      expect(
        await registry.kubernetesNamespaceOwner(target.id, uid),
        directory,
      );
      expect(started, containsPair('state', 'submitted'));
      expect(started, containsPair('namespaceUid', uid));
      expect(started['jobUid'], isNotEmpty);
      final firstQuery = {'directory': directory, 'runId': started['id']};
      final busy = await call(start, args, error: 'CONFLICT');
      expect(busy['error']['message'], contains('工作区忙'));
      expect(busy['error']['hint'], contains(started['id']));
      expect((await call(status, firstQuery))['state'], 'running');
      final missingLogs = await call(logs, {
        ...firstQuery,
        'podUid': 'confirmed-nonexistent-pod',
      }, error: 'NOT_FOUND');
      expect(missingLogs['error']['message'], contains('日志当前不可用'));

      await secondFile.writeAsString(job());
      final wrongOwner = await call(start, {
        'directory': second.path,
        'file': secondFile.path,
      }, error: 'CONFLICT');
      expect(wrongOwner['error']['message'], contains('其他工作区'));
      await secondFile.writeAsString(job(inNamespace: secondNamespace));
      final other = await call(start, {
        'directory': second.path,
        'file': secondFile.path,
        'namespaceUid': secondUid,
      });
      expect(other['namespace'], secondNamespace);
      expect(other['id'], isNot(started['id']));

      Future<Map<String, dynamic>> terminal(
        Map<String, Object?> query,
        String state,
      ) async {
        final deadline = DateTime.now().add(const Duration(seconds: 90));
        while (true) {
          final value = await call(status, query);
          if (value['state'] == state) return value;
          expect(value['state'], anyOf('running', 'submissionUnknown'));
          expect(
            DateTime.now().isBefore(deadline),
            isTrue,
            reason: value.toString(),
          );
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }

      final successful = await terminal(firstQuery, 'succeeded');
      expect(successful['finalPod']['phase'], 'Succeeded');
      expect((await call(logs, firstQuery))['logs'], contains('gcm88-result'));
      await terminal({
        'directory': second.path,
        'runId': other['id'],
      }, 'succeeded');

      await manifest.writeAsString(job(exit: 7, retries: 1));
      final failing = await call(start, args);
      final failedQuery = {'directory': directory, 'runId': failing['id']};
      final failed = await terminal(failedQuery, 'failed');
      expect(failed['finalPod']['phase'], 'Failed');
      expect(failed['pods'], hasLength(2));
      for (final pod in failed['pods'] as List) {
        expect(
          pod['ownerReferences'],
          contains(containsPair('uid', failing['jobUid'])),
        );
        expect(
          (await call(logs, {...failedQuery, 'podUid': pod['uid']}))['logs'],
          contains('gcm88-result'),
        );
      }
      expect(
        (await call(status, firstQuery))['finalPod'],
        successful['finalPod'],
      );

      disconnectAfterPost = true;
      await manifest.writeAsString(job(delay: 6));
      final uncertain = await call(start, args);
      disconnectAfterPost = false;
      expect(uncertain['state'], 'submissionUnknown');
      expect(uncertain['jobUid'], isNull);
      await call(start, args, error: 'CONFLICT');
      final confirmed = await terminal({
        'directory': directory,
        'runId': uncertain['id'],
      }, 'succeeded');
      expect(confirmed['jobUid'], isNotEmpty);

      disconnectBeforePost = true;
      final notYetObserved = await call(start, args);
      disconnectBeforePost = false;
      expect(notYetObserved['state'], 'submissionUnknown');
      final retry = await call(start, args, error: 'CONFLICT');
      expect(retry['error']['hint'], contains(notYetObserved['id']));
      expect(
        (await call(status, {'directory': directory}))['id'],
        notYetObserved['id'],
      );
      expect(submissions, [
        started['id'],
        other['id'],
        failing['id'],
        uncertain['id'],
        notYetObserved['id'],
      ]);
      // ignore: avoid_print
      print(
        'Job UIDs: ${started['jobUid']}, ${other['jobUid']}, ${failing['jobUid']}, ${confirmed['jobUid']}',
      );
    },
    skip: image == null,
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

const _timeout = GcmException(GcmErrorCode.timeout, 'synthetic timeout');

class _ObservingSession
    implements KubernetesWriteSession, KubernetesLogSession {
  _ObservingSession(this.session, this.observePost);

  final KubernetesWriteSession session;
  final Future<Map<String, dynamic>> Function(
    KubernetesWriteSession,
    String,
    Map<String, dynamic>,
  )
  observePost;

  @override
  KubernetesTarget get target => session.target;
  @override
  String get defaultNamespace => session.defaultNamespace;
  @override
  Future<Map<String, dynamic>> get(String path) => session.get(path);
  @override
  Future<String> readLog(String path) =>
      (session as KubernetesLogSession).readLog(path);
  @override
  Future<Map<String, dynamic>> post(String path, Map<String, dynamic> body) =>
      observePost(session, path, body);
  @override
  Future<Map<String, dynamic>> apply(String path, Map<String, dynamic> body) =>
      session.apply(path, body);
  @override
  void close() => session.close();
}

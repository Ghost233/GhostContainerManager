import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

void main() {
  test(
    'reconciles a lost Job submission response after restarting GCM',
    () async {
      final storage = await Directory('.tooling').create(recursive: true);
      final directory = await storage.createTemp('gcm89-reconcile-');
      addTearDown(() => directory.delete(recursive: true));
      final manifest = await File('${directory.path}/job.yaml')
          .writeAsString('''
apiVersion: batch/v1
kind: Job
metadata: {name: check, namespace: workspace}
spec:
  template:
    spec:
      restartPolicy: Never
      containers: [{name: check, image: busybox:1.37.0}]
''');
      final cluster = _Cluster();
      final bridge = FakeContainerBridge();
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);
      final registryFile = File('${directory.path}/registry.json');
      final args = {
        'directory': directory.absolute.path,
        'file': manifest.absolute.path,
      };
      const start = 'kubernetes_workspace_test_start';
      const status = 'kubernetes_workspace_test_status';
      Future<({GcmMcpServer server, McpClient client})> boot() async {
        final server = GcmMcpServer(
          systemService: SystemService(bridge: bridge),
          containerService: containers,
          kubernetesService: KubernetesService(
            open: () async => cluster.open(),
            directoryRegistry: DirectoryRegistry(registryFile),
          ),
          port: 0,
          enableJsonResponse: true,
        );
        await server.start();
        addTearDown(server.stop);
        final client = McpClient(
          const Implementation(name: 'gcm89-test', version: '1'),
          options: McpClientOptions(protocolVersion: '2025-06-18'),
        );
        addTearDown(client.close);
        await client.connect(
          StreamableHttpClientTransport(
            Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
          ),
        );
        return (server: server, client: client);
      }

      Future<Map<String, dynamic>> call(
        McpClient client,
        String tool,
        Map<String, Object?> arguments, {
        String? error,
      }) async {
        final result = await client.callTool(
          CallToolRequest(
            name: 'gcm_call',
            arguments: {'tool': tool, 'arguments': arguments},
          ),
        );
        final data = result.structuredContent!;
        expect(result.isError, error != null, reason: data.toString());
        if (error != null) {
          expect(data['error']['code'], 'CONFLICT');
          expect(data['error']['message'], contains(error));
        }
        return data;
      }

      final firstApp = await boot();
      cluster.losePostResponse = true;
      final first = await call(firstApp.client, start, args);
      expect(first['state'], 'submissionUnknown');
      expect(first['jobUid'], isNull);
      final firstJob = first['jobName'] as String;
      await firstApp.client.close();
      await firstApp.server.stop();

      final secondApp = await boot();
      expect(
        cluster.opens,
        1,
        reason: "boot must leave native resources alone",
      );
      expect(cluster.jobs.keys, [firstJob]);
      cluster.losePostResponse = false;
      final query = {'directory': args['directory'], 'runId': first['id']};
      cluster.jobReadError = const GcmException(
        GcmErrorCode.notFound,
        'missing Job',
      );
      await call(secondApp.client, start, args, error: '状态暂无法确认');
      final notObserved = await call(secondApp.client, status, query);
      expect(notObserved['state'], 'submissionUnknown');
      expect(notObserved['jobUid'], isNull);
      expect(cluster.posts, 1);
      cluster.jobReadError = null;
      cluster.jobs[firstJob]!['status'] = <String, dynamic>{};
      await call(secondApp.client, start, args, error: '工作区忙');
      expect(cluster.posts, 1);
      cluster.jobReadError = const GcmException(
        GcmErrorCode.notFound,
        'missing Job',
      );
      final unknown = await call(secondApp.client, status, query);
      expect(unknown['jobUid'], 'job-1');
      expect(unknown['reason'], contains('状态暂无法确认'));
      await call(secondApp.client, start, args, error: '状态暂无法确认');
      cluster.jobReadError = _timeout;
      final timedOut = await call(secondApp.client, status, query);
      expect(timedOut['state'], 'unavailable');
      expect(timedOut['finished'], isFalse);
      expect(timedOut['reason'], contains('状态暂无法确认'));
      await call(secondApp.client, start, args, error: '状态暂无法确认');
      cluster.openError = _timeout;
      await call(secondApp.client, start, args, error: '状态暂无法确认');
      cluster.openError = null;
      cluster.jobReadError = null;
      final nativeJob = cluster.jobs[firstJob]!;
      final metadata = nativeJob['metadata'] as Map<String, dynamic>;
      metadata['uid'] = 'replacement-uid';
      await call(secondApp.client, start, args, error: '状态暂无法确认');
      metadata['uid'] = 'job-1';
      cluster.namespaceUid = 'replacement-namespace';
      await call(secondApp.client, start, args, error: '状态暂无法确认');
      cluster.namespaceUid = 'namespace-uid';
      cluster.targetId = 'replacement-target';
      await call(secondApp.client, start, args, error: '状态暂无法确认');
      cluster.targetId = 'fixture-target';
      expect(cluster.posts, 1);
      expect(cluster.jobs.keys, [firstJob]);
      await secondApp.client.close();
      await secondApp.server.stop();

      nativeJob['status'] = {
        'conditions': [
          {'type': 'Complete', 'status': 'True'},
        ],
      };
      final opensBeforeBoot = cluster.opens;
      final thirdApp = await boot();
      expect(cluster.opens, opensBeforeBoot);
      expect(cluster.jobs.keys, [firstJob]);
      final next = await call(thirdApp.client, start, args);
      expect(next['state'], 'submitted');
      expect(next['jobUid'], 'job-2');
      expect(
        (await call(thirdApp.client, status, query))['state'],
        'succeeded',
      );
      expect(cluster.jobs, hasLength(2));
    },
  );
}

const _timeout = GcmException(GcmErrorCode.timeout, 'synthetic timeout');

class _Cluster implements KubernetesWriteSession {
  final jobs = <String, Map<String, dynamic>>{};
  bool losePostResponse = false;
  GcmException? openError;
  GcmException? jobReadError;
  String targetId = 'fixture-target';
  String namespaceUid = 'namespace-uid';
  int opens = 0;
  int posts = 0;

  KubernetesWriteSession open() {
    opens++;
    if (openError case final error?) throw error;
    return this;
  }

  @override
  KubernetesTarget get target => KubernetesTarget(
    context: 'fixture',
    server: Uri.parse('https://127.0.0.1'),
    id: targetId,
  );

  @override
  String get defaultNamespace => 'workspace';

  @override
  Future<Map<String, dynamic>> get(String path) async {
    final uri = Uri.parse(path);
    return switch (uri.path) {
      '/api/v1/namespaces/workspace' => {
        'metadata': {'name': 'workspace', 'uid': namespaceUid},
        'status': {'phase': 'Active'},
      },
      '/api/v1/namespaces/workspace/pods' => {
        'metadata': <String, dynamic>{},
        'items': <dynamic>[],
      },
      _ when uri.path.startsWith('/apis/batch/v1/namespaces/workspace/jobs/') =>
        jobReadError != null
            ? throw jobReadError!
            : jobs[uri.pathSegments.last] ??
                  (throw const GcmException(
                    GcmErrorCode.notFound,
                    'missing Job',
                  )),
      _ => throw StateError(path),
    };
  }

  @override
  Future<Map<String, dynamic>> post(
    String path,
    Map<String, dynamic> body,
  ) async {
    expect(path, '/apis/batch/v1/namespaces/workspace/jobs');
    posts++;
    final metadata = body['metadata'] as Map<String, dynamic>;
    final job = {
      ...body,
      'metadata': {...metadata, 'uid': 'job-$posts'},
      'status': {'active': 1},
    };
    jobs[metadata['name'] as String] = job;
    if (losePostResponse) throw _timeout;
    return job;
  }

  @override
  Future<Map<String, dynamic>> apply(String path, Map<String, dynamic> body) =>
      throw StateError(path);

  @override
  void close() {}
}

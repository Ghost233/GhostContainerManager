import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/docker_container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

void main() {
  test(
    'HTTP MCP reconciles cancellation after a lost response and restart',
    () async {
      final storage = await Directory('.tooling').create(recursive: true);
      final directory = await storage.createTemp('gcm94-cancel-');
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
      final registry = DirectoryRegistry(
        File('${directory.path}/registry.json'),
      );
      final bridge = FakeContainerBridge();
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);
      final cluster = _Cluster();
      Future<({McpClient client, Future<void> Function() close})> boot({
        Duration interval = const Duration(days: 1),
      }) async {
        final kubernetes = KubernetesService(
          open: () async => cluster.open(),
          directoryRegistry: registry,
          testObservationInterval: interval,
        );
        final server = GcmMcpServer(
          systemService: SystemService(bridge: bridge),
          containerService: containers,
          composeService: ComposeService(
            directoryRegistry: registry,
            containerService: containers,
            bridge: bridge,
          ),
          kubernetesService: kubernetes,
          port: 0,
          enableJsonResponse: true,
        );
        await server.start();
        final client = McpClient(
          const Implementation(name: 'gcm94-test', version: '1'),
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

      var app = await boot();
      final args = {
        'directory': directory.absolute.path,
        'file': manifest.absolute.path,
      };
      Future<Map<String, dynamic>> call(
        String action,
        Map<String, Object?> arguments, {
        String? error,
      }) async {
        final result = await app.client.callTool(
          CallToolRequest(
            name: 'gcm_call',
            arguments: {
              'tool': 'kubernetes_workspace_test_$action',
              'arguments': arguments,
            },
          ),
        );
        expect(
          result.isError == true,
          error != null,
          reason: result.structuredContent.toString(),
        );
        if (error != null) {
          expect(
            result.structuredContent!['error']['message'],
            contains(error),
          );
        }
        return result.structuredContent!;
      }

      final previous = await call('start', args);
      final previousJob = previous['jobName'] as String;
      cluster.finishWithPod(previousJob, failed: false);
      final current = await call('start', args);
      final currentJob = current['jobName'] as String;
      final query = {
        'directory': directory.absolute.path,
        'runId': current['id'],
      };
      await call('cancel', {
        'directory': query['directory'],
        'runId': previous['id'],
      }, error: '只能取消');
      cluster.finishWithPod(currentJob, failed: true);
      cluster.jobs[currentJob]!['status'] = {'active': 1};
      cluster.loseStopResponse = true;
      final pending = await call('cancel', query);
      expect(pending['state'], 'cancellationUnconfirmed');
      expect(pending['cancellation'], 'requested');
      expect(cluster.jobs.keys, [previousJob, currentJob]);
      expect(cluster.pods.keys, ['pod-job-1', 'pod-job-2']);
      await app.close();
      final reads = cluster.opens;
      app = await boot();
      expect(cluster.opens, reads);
      await call('start', args, error: '状态暂无法确认');
      expect((await call('status', query))['state'], 'cancellationUnconfirmed');
      cluster.jobReadError = null;
      expect((await call('status', query))['state'], 'cancelled');
      expect(cluster.jobs.keys, [previousJob, currentJob]);
      expect(cluster.pods.keys, ['pod-job-1', 'pod-job-2']);
      expect((await call('status', query))['cleanupState'], 'unavailable');
      cluster.deferDeletion = 'pod-job-2';
      final cleaning = await call('cancel', query);
      expect(cleaning['state'], 'cancelled');
      expect(cleaning['cleanupState'], 'deleting');
      cluster.pods['pod-job-2']!['metadata']['uid'] = 'replacement-uid';
      cluster.pods['pod-job-2']!['metadata']['ownerReferences'] = [];
      final cancelled = await call('cancel', query);
      expect(cluster.stopRequests, 1);
      expect(cancelled['state'], 'cancelled');
      expect(cancelled['cleanupState'], 'gone');
      expect((await call('status', query))['state'], 'cancelled');
      expect(cluster.jobs.keys, [previousJob]);
      expect(cluster.pods.keys, ['pod-job-1', 'pod-job-2']);
      expect(cluster.pods['pod-job-2']!['metadata']['uid'], 'replacement-uid');
      expect(currentJob, isNot(previousJob));

      cluster.loseStopResponse = false;
      cluster.finishDuringStop = true;
      final racing = await call('start', {...args, 'keep': true});
      final racingJob = racing['jobName'] as String;
      final raced = await call('cancel', {
        'directory': query['directory'],
        'runId': racing['id'],
      });
      expect(raced['state'], 'succeeded');
      expect(cluster.jobs, contains(racingJob));

      cluster.finishDuringStop = false;
      final kept = await call('start', {...args, 'keep': true});
      final keptJob = kept['jobName'] as String;
      cluster.finishWithPod(keptJob, failed: true);
      cluster.jobs[keptJob]!['status'] = {'active': 1};
      final keptQuery = {'directory': query['directory'], 'runId': kept['id']};
      final keptStatus = await call('cancel', keptQuery);
      expect(keptStatus['state'], 'cancelled');
      expect(keptStatus['cleanupState'], 'protected');
      expect(keptStatus['pods'], hasLength(1));
      expect((await call('logs', keptQuery))['logs'], 'fixture logs');
      expect(cluster.jobs, contains(keptJob));

      final help = await app.client.callTool(
        CallToolRequest(
          name: 'gcm_help',
          arguments: {'tool': 'kubernetes_workspace_test_start'},
        ),
      );
      expect(help.isError, isNot(true));
      expect(
        help.structuredContent?['tool']['name'],
        'kubernetes_workspace_test_start',
      );
      final singleJob = await manifest.readAsString();
      const settings = '  parallelism: 1\n  completions: 2';
      for (final unsupported in [
        '  parallelism: 2',
        '  completionMode: Indexed\n  completions: 2',
        '  completions: 0',
      ]) {
        await manifest.writeAsString(
          singleJob.replaceFirst('spec:', 'spec:\n$unsupported'),
        );
        final rejected = await call('start', args, error: 'NonIndexed');
        expect(rejected['error']['code'], 'INVALID_ARGUMENT');
      }
      await manifest.writeAsString(
        singleJob.replaceFirst('spec:', 'spec:\n$settings'),
      );
      final sequential = await call('start', args);
      final sequentialName = sequential['jobName'] as String;
      final sequentialQuery = {
        'directory': args['directory'],
        'runId': sequential['id'],
      };
      cluster.finishWithPod(
        sequentialName,
        failed: false,
        podName: 'first-success',
      );
      cluster.finishWithPod(
        sequentialName,
        failed: true,
        podName: 'failed-attempt',
      );
      cluster.jobs[sequentialName]!['status'] = {
        'active': 1,
        'succeeded': 1,
        'failed': 1,
      };
      expect((await call('status', sequentialQuery))['state'], 'running');
      await call('logs', sequentialQuery, error: '请指定');
      cluster.finishWithPod(
        sequentialName,
        failed: false,
        podName: 'second-success',
      );
      final native =
          cluster.jobs[sequentialName]!['status'] as Map<String, dynamic>;
      native['succeeded'] = 2;
      final complete = await call('status', sequentialQuery);
      expect(complete['state'], 'succeeded');
      expect(complete['finalPod'], isNull);
      expect(complete['reason'], contains('请按 Pod 查看日志'));
      expect(complete['executed'], isTrue);
      expect(
        (complete['pods'] as List).map((pod) => pod['uid']),
        unorderedEquals(['first-success', 'failed-attempt', 'second-success']),
      );
      await call('logs', sequentialQuery, error: '请指定');
      for (final uid in ['first-success', 'second-success']) {
        final log = await call('logs', {...sequentialQuery, 'podUid': uid});
        expect(log['pod']['uid'], uid);
      }

      final allSuccess = await call('start', args);
      final allSuccessName = allSuccess['jobName'] as String;
      final allSuccessQuery = {
        'directory': args['directory'],
        'runId': allSuccess['id'],
      };
      cluster.finishWithPod(
        allSuccessName,
        failed: false,
        podName: 'success-a',
      );
      cluster.finishWithPod(
        allSuccessName,
        failed: false,
        podName: 'success-b',
      );
      cluster.jobs[allSuccessName]!['status']['succeeded'] = 2;
      final hidden = cluster.pods.remove('success-b')!;
      final partial = await call('status', allSuccessQuery);
      expect(partial['state'], 'succeeded');
      expect(partial['finalPod'], isNull);
      expect(partial['pods'], [containsPair('uid', 'success-a')]);
      await call('logs', allSuccessQuery, error: '请指定');
      cluster.pods['success-b'] = hidden;
      final observed = await call('status', allSuccessQuery);
      expect(observed['finalPod'], isNull);
      expect(observed['pods'], hasLength(2));
      expect(observed['executed'], isTrue);

      final retained = await call('start', {...args, 'keep': true});
      final retainedName = retained['jobName'] as String;
      cluster.finishWithPod(
        retainedName,
        failed: false,
        podName: 'retained-success',
      );
      cluster.finishWithPod(
        retainedName,
        failed: true,
        podName: 'retained-failure',
      );
      cluster.jobs[retainedName]!['status'] = {
        'active': 1,
        'succeeded': 1,
        'failed': 1,
      };
      final retainedQuery = {
        'directory': args['directory'],
        'runId': retained['id'],
      };
      final cancelledMulti = await call('cancel', retainedQuery);
      expect(cancelledMulti['state'], 'cancelled');
      expect(cancelledMulti['cleanupState'], 'protected');
      expect(cancelledMulti['pods'], hasLength(2));
      await call('logs', retainedQuery, error: '请指定');
      final retainedLog = await call('logs', {
        ...retainedQuery,
        'podUid': 'retained-success',
      });
      expect(retainedLog['pod']['uid'], 'retained-success');

      cluster.pods.remove('retained-failure');
      await call('logs', retainedQuery, error: '请指定');
      await app.close();
      app = await boot();
      final one = await call('start', {...args, 'keep': true});
      final oneJob = one['jobName'] as String;
      cluster.finishWithPod(oneJob, failed: false, podName: 'one-kept');
      cluster.jobs[oneJob]!['status'] = {'active': 1, 'succeeded': 1};
      final oneQuery = {'directory': args['directory'], 'runId': one['id']};
      expect((await call('cancel', oneQuery))['pods'], hasLength(1));
      await call('logs', oneQuery, error: '请指定');
      expect(
        (await call('logs', {...oneQuery, 'podUid': 'one-kept'}))['pod']['uid'],
        'one-kept',
      );
      await app.close();
      app = await boot(interval: const Duration(milliseconds: 25));
      await manifest.writeAsString(singleJob);
      final successor = await call('start', args);
      final successorName = successor['jobName'] as String;
      final successorQuery = {
        'directory': args['directory'],
        'runId': successor['id'],
      };
      expect((await call('status', successorQuery))['state'], 'running');
      expect(cluster.jobs, contains(sequentialName));
      cluster.pods['success-b']!['metadata']['uid'] = 'replacement-uid';
      cluster.finishWithPod(successorName, failed: false);
      cluster.loseDeleteFor = 'first-success';
      for (var i = 0; i < 140 && cluster.loseDeleteFor != null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(cluster.loseDeleteFor, isNull);
      expect(cluster.pods, contains('second-success'));
      cluster.unavailableJob = sequentialName;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      cluster.unavailableJob = null;
      cluster.malformedJob = sequentialName;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(
        (await call('status', successorQuery))['cleanup'],
        contains(
          allOf(
            containsPair('runId', sequential['id']),
            containsPair('state', 'accepted'),
          ),
        ),
      );
      await app.close();
      await registry.withKubernetesWorkspaceLock(
        await registry.canonicalPath(directory.absolute.path),
        () async {},
      );
      cluster.malformedJob = null;
      app = await boot(interval: const Duration(milliseconds: 25));
      await call('status', successorQuery);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(cluster.pods, contains('second-success'));

      Future<void> waitForJobRemoval(String name) async {
        for (var i = 0; i < 140 && cluster.jobs.containsKey(name); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        expect(cluster.jobs, isNot(contains(name)));
      }

      await manifest.writeAsString(
        singleJob.replaceFirst('spec:', 'spec:\n$settings'),
      );
      final newer = await call('start', args);
      final newerName = newer['jobName'] as String;
      final newerQuery = {'directory': args['directory'], 'runId': newer['id']};
      expect((await call('status', newerQuery))['state'], 'running');
      expect(cluster.jobs, contains(successorName));
      cluster.finishWithPod(newerName, failed: false, podName: 'new-a');
      cluster.jobs[newerName]!['status']['succeeded'] = 2;
      expect((await call('status', newerQuery))['state'], 'succeeded');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(cluster.jobs, contains(successorName));
      cluster.finishWithPod(newerName, failed: false, podName: 'new-b');
      cluster.jobs[newerName]!['status']['succeeded'] = 2;
      expect(cluster.jobs, contains(allSuccessName));
      cluster.jobs.remove(allSuccessName);
      cluster.pods['success-a']!['metadata'].remove('ownerReferences');
      await waitForJobRemoval(sequentialName);
      expect(cluster.pods.keys, isNot(contains('first-success')));
      expect(cluster.pods.keys, isNot(contains('second-success')));
      expect(cluster.pods.keys, isNot(contains('failed-attempt')));
      expect(cluster.pods['success-b']!['metadata']['uid'], 'replacement-uid');
      expect(cluster.jobs, contains(retainedName));

      await waitForJobRemoval(successorName);
      expect(cluster.jobs, contains(racingJob));
      expect(cluster.pods, contains('success-a'));
      expect(
        (await call('status', newerQuery))['cleanup'],
        contains(
          allOf(
            containsPair('runId', allSuccess['id']),
            containsPair('state', 'protected'),
          ),
        ),
      );
      await app.close();
      await registry.withKubernetesWorkspaceLock(
        await registry.canonicalPath(directory.absolute.path),
        () async {},
      );
    },
  );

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
metadata: {name: check}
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
      final composeId = 'a' * 64;
      var composeRuns = 0;
      var composeRemovals = 0;
      final compose = ComposeService(
        directoryRegistry: DirectoryRegistry(registryFile),
        containerService: containers,
        bridge: DockerContainerBridge(
          runner: (arguments, _) async {
            BridgeCommandResult result(String output) =>
                BridgeCommandResult(exitCode: 0, stdout: output, stderr: '');
            if (arguments.contains('--help')) return result('up down');
            if (arguments.contains('config')) return result('{"name":"probe"}');
            if (arguments.contains('ls')) return result('');
            if (arguments.contains('run')) {
              composeRuns++;
              return result('compose stdout');
            }
            if (arguments.contains('inspect')) {
              return result(
                jsonEncode([
                  composeId,
                  {
                    'io.ghostcontainermanager.compose.task': arguments.last,
                    'com.docker.compose.project': 'probe',
                    'com.docker.compose.service': 'check',
                  },
                  {'Status': 'exited', 'Error': '', 'ExitCode': 0},
                ]),
              );
            }
            expect(arguments, ['container', 'rm', '--volumes', composeId]);
            composeRemovals++;
            return result('');
          },
        ),
      );
      final args = {
        'directory': directory.absolute.path,
        'file': manifest.absolute.path,
      };
      const start = 'kubernetes_workspace_test_start';
      const status = 'kubernetes_workspace_test_status';
      Future<({McpClient client, Future<void> Function() close})> boot() async {
        final kubernetes = KubernetesService(
          open: () async => cluster.open(),
          directoryRegistry: DirectoryRegistry(registryFile),
          lookupOwnership: (_, uid) async => uid == cluster.publicNamespaceUid
              ? const KubernetesOwnership.public()
              : null,
          testObservationInterval: const Duration(milliseconds: 250),
        );
        final server = GcmMcpServer(
          systemService: SystemService(bridge: bridge),
          containerService: containers,
          composeService: compose,
          kubernetesService: kubernetes,
          port: 0,
          enableJsonResponse: true,
        );
        await server.start();
        final client = McpClient(
          const Implementation(name: 'gcm89-test', version: '1'),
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
      final help = await firstApp.client.callTool(
        CallToolRequest(name: 'gcm_help', arguments: {'tool': start}),
      );
      expect(help.isError, isNot(true));
      expect(help.structuredContent?['tool']['name'], start);
      cluster.defaultNamespace = 'kube-system';
      await call(firstApp.client, start, args, error: '系统或公共区');
      cluster.defaultNamespace = 'workspace';
      cluster.namespaceUid = cluster.publicNamespaceUid;
      await call(firstApp.client, start, args, error: '系统或公共区');
      cluster.namespaceUid = 'namespace-uid';
      await call(firstApp.client, start, {
        ...args,
        'namespaceUid': 'stale-namespace-uid',
      }, error: '命名空间已变更');
      cluster.namespaceMissing = true;
      await call(firstApp.client, start, args, error: '既有命名空间');
      cluster.namespaceMissing = false;
      expect(cluster.posts, 0);
      expect(await registryFile.exists(), isFalse);
      cluster.losePostResponse = true;
      final first = await call(firstApp.client, start, args);
      expect(first['namespace'], 'workspace');
      expect(first['namespaceUid'], 'namespace-uid');
      expect(first['state'], 'submissionUnknown');
      expect(first['jobUid'], isNull);
      final firstJob = first['jobName'] as String;
      final other = await directory.createTemp('other-workspace-');
      final otherManifest = await manifest.copy('${other.path}/job.yaml');
      await call(firstApp.client, start, {
        'directory': other.absolute.path,
        'file': otherManifest.absolute.path,
      }, error: '已归属其他工作区');
      expect(cluster.posts, 1);
      await firstApp.close();
      final opensBeforeRestart = cluster.opens;

      final secondApp = await boot();
      expect(
        cluster.opens,
        opensBeforeRestart,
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
      final beforePublic = jsonDecode(await registryFile.readAsString()) as Map;
      cluster.namespaceUid = 'replacement-namespace';
      final publicReplacement = await call(
        secondApp.client,
        'kubernetes_namespace_register_public',
        {
          'targetId': cluster.targetId,
          'namespace': 'workspace',
          'namespaceUid': cluster.namespaceUid,
        },
      );
      expect(publicReplacement['namespace']['ownership']['category'], 'public');
      await call(secondApp.client, start, args, error: '状态暂无法确认');
      expect(cluster.jobs.keys, [firstJob]);
      cluster.namespaceUid = 'namespace-uid';
      await call(secondApp.client, 'kubernetes_namespace_unregister_public', {
        'targetId': cluster.targetId,
        'namespace': 'workspace',
        'namespaceUid': 'replacement-namespace',
      });
      final afterPublic = jsonDecode(await registryFile.readAsString()) as Map;
      expect(afterPublic['version'], 4);
      expect(afterPublic['kubernetes'], beforePublic['kubernetes']);
      expect(
        afterPublic['kubernetesTestRuns'],
        beforePublic['kubernetesTestRuns'],
      );
      cluster.targetId = 'replacement-target';
      await call(secondApp.client, start, args, error: '状态暂无法确认');
      cluster.targetId = 'fixture-target';
      expect(cluster.posts, 1);
      expect(cluster.jobs.keys, [firstJob]);
      await secondApp.close();

      nativeJob['status'] = {
        'conditions': [
          {'type': 'Complete', 'status': 'True'},
        ],
      };
      cluster.finishWithPod(firstJob, failed: false);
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
      final composeResult = await call(thirdApp.client, 'compose_run', {
        'path': args['directory'],
        'file': '${directory.absolute.path}/compose.yaml',
        'service': 'check',
        'rm': false,
      });
      expect(composeResult['removed'], isFalse);
      expect(composeResult['containerId'], composeId);
      expect(composeRuns, 1);
      expect(cluster.jobs, hasLength(2));
      cluster.deferDeletion = firstJob;
      final nextJob = next['jobName'] as String;
      cluster.finishWithPod(nextJob, failed: true, podName: 'zz-first-attempt');
      cluster.jobs[nextJob]!['status'] = {'active': 1, 'failed': 1};
      final failedQuery = {'directory': args['directory'], 'runId': next['id']};
      final running = await call(thirdApp.client, status, failedQuery);
      expect(running['state'], 'running');
      expect(running['pods'], [containsPair('uid', 'zz-first-attempt')]);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(cluster.pods, contains('zz-first-attempt'));
      cluster.finishWithPod(nextJob, failed: true);
      Future<Map<String, dynamic>> awaitCleanup(
        Map<String, Object?> query,
        Object? id,
        String state,
      ) async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        final expected = contains(
          allOf(containsPair('runId', id), containsPair('state', state)),
        );
        while (DateTime.now().isBefore(deadline)) {
          final result = await call(thirdApp.client, status, query);
          if (expected.matches(result['cleanup'], {})) return result;
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        fail('Missing cleanup state $state for run $id');
      }

      await awaitCleanup(failedQuery, first['id'], 'accepted');
      expect(cluster.jobs.containsKey(firstJob), isTrue);
      await awaitCleanup(failedQuery, first['id'], 'deleting');
      cluster.jobs.remove(firstJob);
      final failed = await awaitCleanup(failedQuery, first['id'], 'gone');
      expect(failed['state'], 'failed');
      expect(failed['finalPod']['uid'], 'pod-job-2');
      expect(cluster.pods, isNot(contains('zz-first-attempt')));
      expect(failed['retryPodCleanup'], {'zz-first-attempt': 'gone'});
      expect(cluster.jobs.keys, [next['jobName']]);
      expect(composeRuns, 1);
      expect(composeRemovals, 0);

      final unstarted = await call(thirdApp.client, start, args);
      cluster.finishWithPod(unstarted['jobName'] as String, failed: true);
      cluster.pods['pod-job-3']!['status']['containerStatuses'] = [];
      final unstartedQuery = {
        'directory': args['directory'],
        'runId': unstarted['id'],
      };
      final unknownExecution = await call(
        thirdApp.client,
        status,
        unstartedQuery,
      );
      expect(unknownExecution['state'], 'unavailable');
      expect(unknownExecution['executed'], isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(cluster.jobs.keys, [next['jobName'], unstarted['jobName']]);

      final succeeding = await call(thirdApp.client, start, args);
      cluster.finishWithPod(succeeding['jobName'] as String, failed: false);
      // A same-name object with a new UID cannot inherit the recorded result.
      cluster.jobs[next['jobName']]!['metadata']['uid'] = 'replacement-job';
      final succeedingQuery = {
        'directory': args['directory'],
        'runId': succeeding['id'],
      };
      final result = await awaitCleanup(succeedingQuery, next['id'], 'gone');
      expect(result['state'], 'succeeded');
      expect(
        cluster.jobs[next['jobName']]!['metadata']['uid'],
        'replacement-job',
      );
      expect(cluster.jobs.containsKey(unstarted['jobName']), isTrue);

      final ambiguous = await call(thirdApp.client, start, args);
      final ambiguousJob = ambiguous['jobName'] as String;
      cluster.finishWithPod(ambiguousJob, failed: true, podName: 'ambiguous');
      cluster.finishWithPod(ambiguousJob, failed: true);
      cluster.pods['ambiguous']!['metadata']['creationTimestamp'] =
          cluster.pods['pod-job-5']!['metadata']['creationTimestamp'];
      await Future<void>.delayed(const Duration(milliseconds: 600));
      final ambiguousStatus = await call(thirdApp.client, status, {
        'directory': args['directory'],
        'runId': ambiguous['id'],
      });
      expect(ambiguousStatus['state'], 'failed');
      expect(ambiguousStatus['pods'], hasLength(2));
      expect(ambiguousStatus['finalPod'], isNull);
      expect(cluster.pods, contains('ambiguous'));

      final kept = await call(thirdApp.client, start, {...args, 'keep': true});
      final keptJob = kept['jobName'] as String;
      cluster.finishWithPod(keptJob, failed: true, podName: 'kept-retry');
      cluster.finishWithPod(keptJob, failed: false);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      final keptStatus = await call(thirdApp.client, status, {
        'directory': args['directory'],
        'runId': kept['id'],
      });
      expect(keptStatus['state'], 'succeeded');
      expect(keptStatus['finalPod']['uid'], 'pod-job-6');
      expect(keptStatus['pods'], hasLength(2));
      expect(cluster.pods, contains('kept-retry'));
      expect(cluster.pods, contains('ambiguous'));

      final missing = await call(thirdApp.client, start, args);
      final missingJob = missing['jobName'] as String;
      cluster.finishWithPod(missingJob, failed: true, podName: 'missing-first');
      cluster.finishWithPod(missingJob, failed: true);
      cluster.pods.remove('pod-job-7');
      await Future<void>.delayed(const Duration(milliseconds: 600));
      final incomplete = await call(thirdApp.client, status, {
        'directory': args['directory'],
        'runId': missing['id'],
      });
      expect(incomplete['state'], 'failed');
      expect(incomplete['finalPod'], isNull);
      expect(cluster.pods, contains('missing-first'));

      final referenced = await call(thirdApp.client, start, args);
      final referencedJob = referenced['jobName'] as String;
      cluster.finishWithPod(referencedJob, failed: true, podName: 'referenced');
      cluster.finishWithPod(referencedJob, failed: false);
      cluster.pods['referenced']!['metadata']['labels'] = {
        ...cluster.pods['referenced']!['metadata']['labels']
            as Map<String, dynamic>,
        'app': 'protected-service',
      };
      cluster.services.add({
        'spec': {
          'selector': {'app': 'protected-service'},
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 600));
      final protected = await call(thirdApp.client, status, {
        'directory': args['directory'],
        'runId': referenced['id'],
      });
      expect(protected['retryPodCleanup'], {'referenced': 'protected'});
      expect(protected['finalPod']['uid'], 'pod-job-8');
      expect(cluster.pods, contains('referenced'));

      final startup = await call(thirdApp.client, start, args);
      final startupJob = startup['jobName'] as String;
      final startupQuery = {
        'directory': args['directory'],
        'runId': startup['id'],
      };
      cluster.finishWithPod(startupJob, failed: true);
      final startupPod = cluster.pods['pod-job-9']!;
      final terminal = cluster.jobs[startupJob]!['status'];
      terminal['conditions'][0]['reason'] = 'BackoffLimitExceeded';
      startupPod['status']['containerStatuses'] = [
        {
          'name': 'check',
          'restartCount': 0,
          'state': {
            'waiting': {
              'reason': 'ErrImageNeverPull',
              'message': 'image unavailable locally',
            },
          },
        },
      ];
      startupPod['status']['phase'] = 'Pending';
      cluster.jobs[startupJob]!['status'] = {
        'active': 1,
        'conditions': [
          {'type': 'FailureTarget', 'status': 'True'},
        ],
      };
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(
        (await call(thirdApp.client, status, startupQuery))['state'],
        'running',
      );
      expect(cluster.pods, contains('pod-job-9'));
      startupPod['status']['phase'] = 'Failed';
      cluster.jobs[startupJob]!['status'] = terminal;
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      Map<String, dynamic> startupStatus;
      do {
        startupStatus = await call(thirdApp.client, status, startupQuery);
        if (startupStatus['cleanupState'] == 'gone') break;
        await Future<void>.delayed(const Duration(milliseconds: 30));
      } while (DateTime.now().isBefore(deadline));
      expect(startupStatus['state'], 'startupFailed');
      expect(startupStatus['reason'], contains('ErrImageNeverPull'));
      expect(startupStatus['reason'], contains('BackoffLimitExceeded'));
      expect(startupStatus['executed'], isFalse);
      expect(startupStatus['cleanupState'], 'gone');
      expect(cluster.jobs, isNot(contains(startupJob)));
      expect(cluster.pods, isNot(contains('pod-job-9')));
      expect(cluster.jobs, contains(referencedJob));
      expect(cluster.pods, contains('pod-job-8'));
      expect(cluster.services, hasLength(1));

      final originalManifest = await manifest.readAsString();
      await manifest.writeAsString(
        originalManifest.replaceFirst('spec:', 'spec:\n  completions: 2'),
      );
      final failedStart = await call(thirdApp.client, start, args);
      final failedStartName = failedStart['jobName'] as String;
      final failedStartQuery = {
        'directory': args['directory'],
        'runId': failedStart['id'],
      };
      cluster.finishWithPod(
        failedStartName,
        failed: true,
        podName: 'multi-start-error',
      );
      cluster.pods['multi-start-error']!['status']['containerStatuses'] = [
        {
          'name': 'check',
          'restartCount': 0,
          'state': {
            'terminated': {'reason': 'StartError', 'exitCode': 128},
          },
        },
      ];
      Map<String, dynamic> failedStartStatus = {};
      for (var i = 0; i < 100; i++) {
        failedStartStatus = await call(
          thirdApp.client,
          status,
          failedStartQuery,
        );
        if (failedStartStatus['cleanupState'] == 'gone') break;
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(failedStartStatus['state'], 'startupFailed');
      expect(failedStartStatus['cleanupState'], 'gone');
      expect(cluster.jobs, contains(referencedJob));
      expect(cluster.pods, isNot(contains('multi-start-error')));
      final executedFailure = await call(thirdApp.client, start, args);
      final executedName = executedFailure['jobName'] as String;
      cluster.finishWithPod(
        executedName,
        failed: false,
        podName: 'multi-success',
      );
      cluster.finishWithPod(
        executedName,
        failed: true,
        podName: 'multi-failure',
      );
      cluster.jobs[executedName]!['status']['succeeded'] = 1;
      final observedFailure = await call(thirdApp.client, status, {
        'directory': args['directory'],
        'runId': executedFailure['id'],
      });
      expect(observedFailure['state'], 'failed');
      expect(observedFailure['executed'], isTrue);
      expect(cluster.pods, contains('multi-failure'));
      await manifest.writeAsString(originalManifest);

      final previous = await call(thirdApp.client, start, args);
      final previousJob = previous['jobName'] as String;
      cluster.finishWithPod(previousJob, failed: false);
      final mixed = await call(thirdApp.client, start, args);
      final mixedJob = mixed['jobName'] as String;
      final mixedQuery = {'directory': args['directory'], 'runId': mixed['id']};
      cluster.finishWithPod(mixedJob, failed: true, podName: 'older-failure');
      cluster.finishWithPod(mixedJob, failed: true, podName: 'last-failure');
      cluster.pods['last-failure']!['metadata']['creationTimestamp'] =
          '2026-12-03T00:00:05Z';
      cluster.jobs[mixedJob]!['status'] = {'active': 1, 'failed': 2};
      expect(
        (await call(thirdApp.client, status, mixedQuery))['state'],
        'running',
      );
      expect(cluster.jobs, contains(previousJob));
      cluster.finishWithPod(mixedJob, failed: true);
      final unstartedRetry = 'pod-${mixed['jobUid']}';
      final retryStatus = cluster.pods[unstartedRetry]!['status'] as Map;
      retryStatus['containerStatuses'] = [];
      expect(
        (await call(thirdApp.client, status, mixedQuery))['executed'],
        isFalse,
      );
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(cluster.jobs, contains(previousJob));
      expect(cluster.pods, contains('older-failure'));
      retryStatus['containerStatuses'] =
          startupPod['status']['containerStatuses'];
      final mixedResult = await call(thirdApp.client, status, mixedQuery);
      expect(mixedResult['state'], 'failed');
      expect(mixedResult['executed'], isTrue);
      expect(mixedResult['finalPod']['uid'], 'last-failure');
      await awaitCleanup(mixedQuery, previous['id'], 'gone');
      expect(cluster.jobs, contains(mixedJob));
      expect(cluster.pods, contains('last-failure'));
      expect(cluster.pods, isNot(contains('older-failure')));
      expect(cluster.pods, contains(unstartedRetry));

      await thirdApp.close();
      final fourthApp = await boot();
      final readBack = await call(fourthApp.client, status, mixedQuery);
      expect(readBack['finalPod']['uid'], 'last-failure');
      expect(readBack['retryPodCleanup']['older-failure'], 'gone');
      final logs = await call(
        fourthApp.client,
        'kubernetes_workspace_test_logs',
        mixedQuery,
      );
      expect(logs['pod']['uid'], 'last-failure');
      expect(logs['logs'], 'fixture logs');
      final historical = await call(fourthApp.client, status, startupQuery);
      expect(historical['state'], 'startupFailed');
      expect(historical['reason'], startupStatus['reason']);
      expect(historical['cleanupState'], 'gone');

      for (final keep in [true, false]) {
        final retained = await call(fourthApp.client, start, {
          ...args,
          'keep': keep,
        });
        final name = retained['jobName'] as String;
        final podName = 'pod-${retained['jobUid']}';
        cluster.finishWithPod(name, failed: true);
        final pod = cluster.pods[podName]!;
        pod['status']['containerStatuses'] =
            startupPod['status']['containerStatuses'];
        if (!keep) {
          // The Job owner UID is valid, but the Pod also matches an active Service.
          pod['metadata']['labels'] = {
            ...pod['metadata']['labels'] as Map<String, dynamic>,
            'app': 'protected-service',
          };
        }
        final query = {'directory': args['directory'], 'runId': retained['id']};
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        Map<String, dynamic> actual;
        do {
          actual = await call(fourthApp.client, status, query);
          if (actual['cleanupState'] == 'protected') break;
          await Future<void>.delayed(const Duration(milliseconds: 30));
        } while (DateTime.now().isBefore(deadline));
        expect(actual['state'], 'startupFailed');
        expect(actual['cleanupState'], 'protected');
        expect(cluster.jobs, contains(name));
        expect(cluster.pods, contains(podName));
      }
    },
  );
}

const _timeout = GcmException(GcmErrorCode.timeout, 'synthetic timeout');

class _Cluster
    implements
        KubernetesWriteSession,
        KubernetesTestStopSession,
        KubernetesLogSession {
  final jobs = <String, Map<String, dynamic>>{};
  final pods = <String, Map<String, dynamic>>{};
  final services = <Map<String, dynamic>>[];
  String? deferDeletion;
  String? loseDeleteFor;
  String? unavailableJob;
  String? malformedJob;
  bool loseStopResponse = false;
  bool finishDuringStop = false;
  int stopRequests = 0;

  void finishWithPod(String name, {required bool failed, String? podName}) {
    final job = jobs[name]!;
    final uid = job['metadata']['uid'];
    final podUid = podName ?? 'pod-$uid';
    pods[podUid] = {
      'metadata': {
        'namespace': 'workspace',
        'name': podUid,
        'uid': podUid,
        'resourceVersion': '1',
        'creationTimestamp': podName == null
            ? '2026-12-03T00:00:10Z'
            : '2026-12-03T00:00:00Z',
        'labels': job['metadata']['labels'],
        'ownerReferences': [
          {
            'controller': true,
            'apiVersion': 'batch/v1',
            'kind': 'Job',
            'name': name,
            'uid': job['metadata']['uid'],
          },
        ],
      },
      'spec': {
        'containers': [
          {'name': 'check'},
        ],
      },
      'status': {
        'phase': failed ? 'Failed' : 'Succeeded',
        'containerStatuses': [
          {
            'name': 'check',
            'state': {
              'terminated': {
                'startedAt': '2026-12-03T00:00:00Z',
                'finishedAt': '2026-12-03T00:00:01Z',
                'exitCode': failed ? 7 : 0,
                'reason': failed ? 'Error' : 'Completed',
                'containerID': 'containerd://check',
              },
            },
          },
        ],
      },
    };
    job['status'] = {
      'failed': pods.values
          .where(
            (pod) =>
                (pod['metadata']['ownerReferences'] as List).any(
                  (owner) => owner['uid'] == uid,
                ) &&
                pod['status']['phase'] == 'Failed',
          )
          .length,
      'succeeded': failed ? 0 : 1,
      'conditions': [
        {'type': failed ? 'Failed' : 'Complete', 'status': 'True'},
      ],
    };
  }

  bool losePostResponse = false;
  GcmException? openError;
  GcmException? jobReadError;
  String targetId = 'fixture-target';
  String namespaceUid = 'namespace-uid';
  final publicNamespaceUid = 'public-namespace-uid';
  bool namespaceMissing = false;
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
  String defaultNamespace = 'workspace';

  @override
  Future<Map<String, dynamic>> get(String path) async {
    final uri = Uri.parse(path);
    return switch (uri.path) {
      '/api/v1/namespaces/workspace' when namespaceMissing =>
        throw const GcmException(GcmErrorCode.notFound, 'missing namespace'),
      '/api/v1/namespaces/workspace' => {
        'metadata': {'name': 'workspace', 'uid': namespaceUid},
        'status': {'phase': 'Active'},
      },
      '/api/v1/namespaces/workspace/pods' => {
        'metadata': <String, dynamic>{},
        'items': pods.values.toList(),
      },
      _ when uri.path.startsWith('/api/v1/namespaces/workspace/pods/') =>
        pods[uri.pathSegments.last] ??
            (throw const GcmException(GcmErrorCode.notFound, 'missing Pod')),
      '/api/v1/namespaces/workspace/services' => {
        'metadata': <String, dynamic>{},
        'items': services,
      },
      _ when uri.path.startsWith('/apis/batch/v1/namespaces/workspace/jobs/') =>
        uri.pathSegments.last == malformedJob
            ? throw const FormatException('truncated Job response')
            : uri.pathSegments.last == unavailableJob
            ? throw const GcmException(
                GcmErrorCode.runtimeUnavailable,
                'fixture HTTP 503',
              )
            : jobReadError != null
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
      'metadata': {...metadata, 'uid': 'job-$posts', 'resourceVersion': '1'},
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
  Future<void> suspendTestJob(
    String path,
    String uid,
    String version,
    String runId,
  ) async {
    final job = jobs[Uri.parse(path).pathSegments.last]!;
    expect(job['metadata']['uid'], uid);
    expect(job['metadata']['resourceVersion'], version);
    stopRequests++;
    job['metadata']['resourceVersion'] = '2';
    if (finishDuringStop) {
      finishWithPod(Uri.parse(path).pathSegments.last, failed: false);
      throw const GcmException(
        GcmErrorCode.conflict,
        'Job changed during stop',
      );
    }
    job['metadata']['annotations'] = {
      KubernetesTestCancellationOperations.annotation: runId,
    };
    job['spec']['suspend'] = true;
    job['status'] = {
      'conditions': [
        {'type': 'Suspended', 'status': 'True'},
      ],
    };
    if (loseStopResponse) {
      jobReadError = _timeout;
      throw _timeout;
    }
  }

  @override
  Future<void> deleteTestObject(
    String path,
    String uid,
    String? resourceVersion,
  ) async {
    final objects = path.contains('/pods/') ? pods : jobs;
    final name = Uri.parse(path).pathSegments.last;
    expect(objects[name]?['metadata']['uid'], uid);
    if (name == deferDeletion) {
      objects[name]!['metadata']['deletionTimestamp'] = '2026-12-03T00:01:00Z';
      return;
    }
    objects.remove(name);
    if (name == loseDeleteFor) {
      loseDeleteFor = null;
      throw _timeout;
    }
  }

  @override
  Future<String> readLog(String path) async => 'fixture logs';

  @override
  void close() {}
}

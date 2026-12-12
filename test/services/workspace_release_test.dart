import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/services/compose_project_input.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';
import 'package:ghost_container_manager/services/project_service.dart';

import 'container_service_test.dart' show snapshotPayload;
import 'project_service_test.dart' show FakeProjectCli;

void main() {
  late String path;
  late File source;
  late DirectoryRegistry registry;
  late _ReleaseBridge bridge;
  late ProjectService service;
  final id = List.filled(64, 'a').join();

  setUp(() async {
    final temp = await Directory.systemTemp.createTemp(
      'gcm-workspace-release-',
    );
    addTearDown(() => temp.delete(recursive: true));
    path = await temp.resolveSymbolicLinks();
    source = File('$path/compose.yaml');
    await source.writeAsString('services: {}');
    registry = DirectoryRegistry(File('$path/registry.json'));
    bridge = _ReleaseBridge()..statusResult = _engine('fixture');
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final images = ImageService(bridge: bridge);
    service = ProjectService(
      cli: FakeProjectCli(),
      containerService: containers,
      imageService: images,
      cleanup: ProjectCleanup(containers: containers, images: images),
      directoryRegistry: registry,
    );
  });

  Future<void> create({Uri? route}) async {
    final payload = snapshotPayload(
      id: 'fixture-app-1',
      status: route == null ? 'stopped' : 'running',
      ip: null,
      labels: {
        'com.docker.compose.project': 'fixture',
        'com.docker.compose.service': 'app',
        'com.docker.compose.project.working_dir': path,
        'com.docker.compose.project.config_files': source.path,
        if (route != null) 'io.ghost233.gcm.rollout.url': route.toString(),
      },
    );
    (payload['configuration'] as Map<String, Object?>)['docker'] = {
      'Id': id,
      'ExecIDs': null,
      'State': <String, Object?>{
        'Status': route == null ? 'exited' : 'running',
        'Running': route != null,
        'StartedAt': '2026-01-01T00:00:00Z',
        if (route == null) 'FinishedAt': '2026-01-01T00:00:01Z',
      },
      'HostConfig': {'AutoRemove': false},
      'NetworkSettings': {'Networks': <String, Object?>{}},
    };
    bridge.containers.add(payload);
    await registry.registerContainers(
      path,
      [id],
      composeSources: {
        id: ComposeProjectInput(files: [source.path], projectName: 'fixture'),
      },
    );
  }

  Future<Map<String, Object?>> preview() => service.previewDirectoryCleanup(
    path: path,
    mode: CleanupPreviewMode.workspace,
  );
  Future<Map<String, Object?>> execute(Map<String, Object?> plan) =>
      service.executeProjectCleanup(
        path: path,
        planId: plan['planId'] as String,
        approved: [id],
      );

  test(
    'workspace preview identifies a stopped registered Compose service',
    () async {
      await create();
      final report = await preview();
      expect(report['confirmationRequired'], contains(containsPair('id', id)));
      expect(report, isNot(contains('planId')));
      expect(bridge.deleteCalls, 0);
    },
  );

  test('approved running service closes admission and drains before stop, exit and removal', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var posts = 0;
    var inFlight = 1;
    var oldRouteOnly = true;
    server.listen((request) async {
      if (request.method == 'POST') {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(body, {'action': 'drainForRelease', 'containerId': id});
        posts++;
      } else if (posts != 0 && inFlight != 0) {
        expect(bridge.stopCalls, 0);
        request.response.headers.set('Cache-Control', 'no-cache');
        inFlight--;
      }
      request.response.write(
        jsonEncode(
          oldRouteOnly
              ? {
                  'containerId': id,
                  'drainedContainerIds': [id],
                }
              : {
                  'workspaceRelease': {
                    'containerId': id,
                    'exclusive': true,
                    'canDrain': true,
                    'admissionClosed': posts != 0,
                    'inFlight': inFlight,
                  },
                },
        ),
      );
      await request.response.close();
    });
    await create(route: Uri.http('127.0.0.1:${server.port}', '/route'));
    expect((await preview())['confirmationRequired'], isEmpty);
    oldRouteOnly = false;
    expect(
      (await preview())['confirmationRequired'],
      contains(containsPair('id', id)),
    );
    final plan = await service.planWorkspaceRelease(path: path);
    expect(posts, 0);
    final result = await execute(plan);
    expect(result['deleted'], [id], reason: '$result');
    expect(posts, 1);
    expect(bridge.stopCalls, 1);
    expect(bridge.calls, contains('containerDelete:$id force=false'));
    expect(bridge.containers, isEmpty);
    expect(await source.readAsString(), 'services: {}');
    expect(
      (await service.retainedCleanupRecords(path)).single.outcome.status,
      RetainedCleanupStatus.deleted,
    );
  });

  test('preauthorization preserves another user and rechecks the grant, source and drain before stop', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var inFlight = 1;
    var taskEnded = true;
    var posts = 0;
    server.listen((request) async {
      if (request.method == 'POST') posts++;
      request.response.write(
        jsonEncode({
          'workspaceRelease': {
            'containerId': id,
            'exclusive': true,
            'canDrain': true,
            'admissionClosed': true,
            'inFlight': inFlight,
            'taskEnded': taskEnded,
            'rebuildable': true,
          },
        }),
      );
      await request.response.close();
    });
    await create(route: Uri.http('127.0.0.1:${server.port}', '/route'));
    Future<Map<String, Object?>> plan() =>
        service.planWorkspaceRelease(path: path, preauthorized: true);
    Future<Map<String, Object?>> apply(Map<String, Object?> plan) =>
        service.executeProjectCleanup(
          path: path,
          planId: plan['planId'] as String,
          approved: [id],
          preauthorized: true,
        );
    expect((await plan())['executable'], false);
    await registry.setCleanupPolicy(path, workspacePreauthorization: true);
    final busy = await plan();
    expect(busy['executable'], false);
    expect(busy['retained'], [containsPair('reason', 'taskEndUnverified')]);
    expect(busy, isNot(contains('planId')));
    expect(bridge.stopCalls, 0);
    inFlight = 0;
    final revoked = await plan();
    expect(revoked['requiresApproval'], false);
    await registry.setCleanupPolicy(path, workspacePreauthorization: false);
    await registry.setCleanupPolicy(path, workspacePreauthorization: true);
    expect((await apply(revoked))['skipped'], [
      containsPair('reason', 'workspacePolicyChanged'),
    ]);
    final drifted = await plan();
    taskEnded = false;
    expect((await apply(drifted))['skipped'], [
      containsPair('reason', 'taskEndUnverified'),
    ]);
    taskEnded = true;
    final oldSource = await plan();
    await source.writeAsString('services: {app: {image: different}}');
    expect((await apply(oldSource))['skipped'], [
      containsPair('reason', 'sourceChanged'),
    ]);
    expect(bridge.stopCalls, 0);
    expect(bridge.deleteCalls, 0);
    final current = await plan();
    await expectLater(execute(current), throwsA(isA<GcmException>()));
    final result = await apply(current);
    expect(result['deleted'], [id], reason: '$result');
    expect(posts, 0);
    expect(bridge.stopCalls, 1);
    expect(bridge.deleteCalls, 1);
    final audit = (await service.retainedCleanupRecords(path))
        .singleWhere((row) => row.planId == current['planId']);
    expect(audit.source, RetainedCleanupSource.preauthorized);
    expect(audit.outcome.status, RetainedCleanupStatus.deleted);
    await expectLater(apply(current), throwsA(isA<GcmException>()));
  });

  test('approved identity on previous Docker engine is protected', () async {
    await create();
    final plan = await service.planWorkspaceRelease(path: path);
    bridge.statusResult = _engine('another-engine');
    final result = await execute(plan);
    expect(result['skipped'], [containsPair('reason', 'engineChanged')]);
    expect(bridge.stopCalls, 0);
    expect(bridge.deleteCalls, 0);
  });

  test('workspace approval reports Kubernetes inventory failure and preserves Docker approval', () async {
    await create();
    await registry.registerKubernetesNamespace(
      path,
      'fixture',
      'namespace-uid',
    );
    final kubernetes = KubernetesService(
      open: () async => throw const GcmException(
        GcmErrorCode.runtimeUnavailable,
        'Kubernetes inventory unavailable',
      ),
      directoryRegistry: registry,
    );
    final plan = await service.planWorkspaceRelease(
      path: path,
      kubernetes: kubernetes,
    );
    expect(plan['unavailable'], contains(containsPair('engine', 'kubernetes')));
    expect(plan['candidates'], contains(containsPair('id', id)));
    expect(bridge.deleteCalls, 0);
    expect((await execute(plan))['deleted'], [id]);
  });
}

BridgeCommandResult _engine(String id) => BridgeCommandResult(
  exitCode: 0,
  stdout: jsonEncode({'ID': id}),
  stderr: '',
);

class _ReleaseBridge extends FakeContainerBridge {
  @override
  Future<bool> containerStop(String id, {int timeoutSeconds = 5}) async {
    final result = await super.containerStop(
      id,
      timeoutSeconds: timeoutSeconds,
    );
    final container = containers.single;
    final configuration = container['configuration'] as Map<String, Object?>;
    final docker = configuration['docker'] as Map<String, Object?>;
    final state = docker['State'] as Map<String, Object?>;
    state.addAll({
      'Running': false,
      'Status': 'exited',
      'ExitCode': 0,
      'FinishedAt': '2026-01-01T00:00:02Z',
    });
    return result;
  }
}

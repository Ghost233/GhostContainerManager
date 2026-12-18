import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/bridge/project_cli_adapter.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/mcp/tool_catalog.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/compose_project_input.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_deletion_audit.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/kubernetes_test_run.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/resource_protection.dart';
import 'package:ghost_container_manager/services/system_service.dart';

import '../services/container_service_test.dart' show snapshotPayload;
import '../services/project_service_test.dart'
    show FakeProjectCli, FakeProjectCliProcess, addImage;

/// End-to-end evidence for issue #16 acceptance 3: an MCP client speaking
/// Streamable HTTP calls the system_* tools and gets structured results;
/// the two-layer error model surfaces tool failures as isError + error code.
void main() {
  late FakeContainerBridge bridge;
  late GcmMcpServer server;
  late Directory workspace;
  late ContainerService containers;
  late ProjectService projects;
  late ImageDeletionAudit audit;
  late _KubernetesImageFixture kube;
  var clockOffset = Duration.zero;
  final http = HttpClient();

  Uri endpoint() => Uri.parse('http://127.0.0.1:${server.boundPort}/mcp');

  Future<void> startServer() async {
    containers = ContainerService(bridge: bridge);
    final images = ImageService(bridge: bridge, deletionAudit: audit);
    late final ComposeService compose;
    projects = ProjectService(
      cli: BridgeProjectCli(bridge),
      containerService: containers,
      imageService: images,
      resourceDirectory: '${workspace.path}/resources',
      clock: () => DateTime.now().add(clockOffset),
      directoryRegistry: DirectoryRegistry(File('${workspace.path}/registry')),
      readComposeVolumeReferences: (path, project, role, volume) =>
          compose.readStaticVolumeReferences(path, project, role, volume),
      verifyComposeVolumeSource:
          (path, source, service, role, volume, destination) =>
              compose.verifyWorkspaceVolumeSource(
                path,
                source,
                service,
                role,
                volume,
                destination,
              ),
    );
    compose = ComposeService(
      bridge: bridge,
      containerService: containers,
      directoryRegistry: projects.directoryRegistry,
    );
    server = GcmMcpServer(
      systemService: SystemService(bridge: bridge),
      containerService: containers,
      imageService: images,
      kubernetesService: KubernetesService(
        open: () async {
          if (kube.targetUnavailable) {
            throw const GcmException(
              GcmErrorCode.runtimeUnavailable,
              'Fixture target unavailable',
            );
          }
          return kube;
        },
      ),
      projectService: projects,
      composeService: compose,
      port: 0,
      enableJsonResponse: true,
    );
    await server.start();
  }

  setUp(() async {
    clockOffset = Duration.zero;
    workspace = await Directory.systemTemp.createTemp('gcm-http-preview-');
    bridge = _DockerIdentityBridge();
    audit = ImageDeletionAudit(File('${workspace.path}/image-audit.sqlite3'));
    kube = _KubernetesImageFixture();
    await startServer();
  });

  tearDown(() async {
    await server.stop();
    await containers.dispose();
    await workspace.delete(recursive: true);
  });
  tearDownAll(() => http.close(force: true));

  /// Sends one JSON-RPC message; returns (statusCode, decoded body, headers).
  Future<(int, Map<String, dynamic>?, HttpHeaders)> rpc(
    Map<String, dynamic> message, {
    String? sessionId,
    String? protocolVersion,
  }) async {
    final request = await http.postUrl(endpoint());
    request.headers
      ..set('content-type', 'application/json')
      ..set('accept', 'application/json, text/event-stream');
    if (sessionId != null) request.headers.set('mcp-session-id', sessionId);
    if (protocolVersion != null) {
      request.headers.set('mcp-protocol-version', protocolVersion);
    }
    request.write(jsonEncode(message));
    final response = await request.close();
    final body = await utf8.decoder.bind(response).join();
    Map<String, dynamic>? decoded;
    if (body.trim().isNotEmpty) {
      final mime = response.headers.contentType?.mimeType ?? '';
      if (mime == 'text/event-stream') {
        final dataLine = const LineSplitter()
            .convert(body)
            .lastWhere((l) => l.startsWith('data:'))
            .substring(5)
            .trim();
        decoded = jsonDecode(dataLine) as Map<String, dynamic>;
      } else {
        decoded = jsonDecode(body) as Map<String, dynamic>;
      }
    }
    return (response.statusCode, decoded, response.headers);
  }

  /// Performs the initialize handshake; returns (sessionId, protocolVersion).
  Future<(String?, String?)> initialize() async {
    final (status, body, headers) = await rpc(<String, dynamic>{
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'initialize',
      'params': <String, dynamic>{
        'protocolVersion': '2025-06-18',
        'capabilities': <String, dynamic>{},
        'clientInfo': <String, dynamic>{'name': 'e2e-test', 'version': '0.0.0'},
      },
    });
    expect(status, 200);
    expect(body!['result'], isNotNull);
    final protocolVersion =
        (body['result'] as Map<String, dynamic>)['protocolVersion'] as String?;
    final sessionId = headers.value('mcp-session-id');
    // notifications/initialized
    final (notifyStatus, _, _) = await rpc(
      <String, dynamic>{
        'jsonrpc': '2.0',
        'method': 'notifications/initialized',
      },
      sessionId: sessionId,
      protocolVersion: protocolVersion,
    );
    expect(notifyStatus, 202);
    return (sessionId, protocolVersion);
  }

  test(
    'startup inventory is discovered and only its saved result is readable',
    () async {
      final (session, version) = await initialize();
      Future<Map<String, dynamic>> call(
        int id,
        String name,
        Map<String, Object?> arguments,
      ) async {
        final (status, body, _) = await rpc(
          {
            'jsonrpc': '2.0',
            'id': id,
            'method': 'tools/call',
            'params': {'name': name, 'arguments': arguments},
          },
          sessionId: session,
          protocolVersion: version,
        );
        expect(status, 200);
        return body!['result'] as Map<String, dynamic>;
      }

      final help = await call(190, 'gcm_help', {
        'tool': 'project_startup_inventory',
      });
      expect(help['isError'], isNot(true));
      final arguments = <String, Object?>{'tool': 'project_startup_inventory'};
      final result = await call(191, 'gcm_call', arguments);
      expect(result['structuredContent'], containsPair('status', 'notStarted'));
      final rejected = await call(192, 'gcm_call', {
        ...arguments,
        'arguments': {'mode': 'workspace'},
      });
      expect(rejected['isError'], isTrue);

      final path = await workspace.resolveSymbolicLinks();
      final registry = projects.directoryRegistry;
      final gone = Directory('$path/gone')..createSync();
      await registry.registerContainer(gone.path, '1' * 64);
      await gone.delete();
      final current = Directory('$path/current')..createSync();
      final currentPath = await current.resolveSymbolicLinks();
      const engineId = 'fixture-original-daemon';
      const otherEngineId = 'fixture-other-daemon';
      bridge.statusResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: '{"ID":"$engineId"}',
        stderr: '',
      );
      Future<String> seedContainer(String digit, String? daemon) async {
        final id = digit * 64;
        final name = 'gcm-task-${digit * 32}';
        await registry.registerRetainedContainer(currentPath, id, name);
        await registry.reclaimRetainedContainer(
          currentPath,
          id,
          planId: 'before-restart',
          reference: name,
          source: RetainedCleanupSource.desktop,
          time: DateTime.now(),
          expectedDirectoryIdentity: (await registry.directoryIdentity(
            currentPath,
          ))!,
          reclaim: (_, _, markSubmitted) async {
            await markSubmitted(engineId: daemon);
            return (
              status: RetainedCleanupStatus.pending,
              reason: 'stillPresent',
            );
          },
        );
        return id;
      }

      final containerId = await seedContainer('2', engineId);
      final foreignContainer = await seedContainer('3', otherEngineId);
      final legacyContainer = await seedContainer('4', null);
      await registry.createIntent(
        operationId: 'pending-create',
        directory: currentPath,
        businessName: 'fixture-service',
        runtimeName: 'fixture-service',
        shouldStart: true,
      );
      await projects.setImageHistoryGlobalEnabled(false);
      final policy = await projects.readDirectoryCleanupPolicy(currentPath);
      expect(
        (await projects.saveDirectoryCleanupPolicy(
          policy,
          workspacePreauthorization: true,
          treePreauthorization: false,
          longTermRetention: false,
        )).workspaceReleasePreauthorized,
        isTrue,
      );
      await registry.registerKubernetesNamespace(
        currentPath,
        kube.target.id,
        'work-uid',
      );
      final runId = 'c' * 32;
      final run = KubernetesTestRun(
        id: runId,
        workspace: currentPath,
        targetId: kube.target.id,
        namespace: 'work',
        namespaceUid: 'work-uid',
        jobName: 'gcm-test-$runId',
      );
      await registry.reserveKubernetesTestRun(run);
      await registry.recordKubernetesTestSubmission(runId, uid: 'fixture-job');
      kube.startupJob = run;
      final oldImage = 'sha256:${'a' * 64}';
      final pendingImage = 'sha256:${'b' * 64}';
      final unreadableImage = 'sha256:${'c' * 64}';
      final legacyImage = 'sha256:${'d' * 64}';
      final foreignImage = 'sha256:${'e' * 64}';
      addImage(bridge, pendingImage, imageId: pendingImage);
      bridge.imageInspectFailures[unreadableImage] =
          'context fixture does not exist';
      for (final id in [
        oldImage,
        pendingImage,
        unreadableImage,
        legacyImage,
        foreignImage,
      ]) {
        expect(
          audit.record(
            source: ImageDeletionSource.automaticHistory,
            project: currentPath,
            reference: id,
            imageId: id,
            reason: 'verifiedReplacement',
            result: ImageDeletionResult.pending,
            engineId: id == legacyImage
                ? null
                : id == foreignImage
                ? otherEngineId
                : engineId,
          ),
          ImageDeletionAuditStatus.recorded,
        );
      }
      final start = projects.startInventory(
        kubernetes: KubernetesService(
          open: () async => kube,
          directoryRegistry: registry,
        ),
      );
      expect(projects.startupInventory.status, 'running');
      await start;
      final report = await call(193, 'gcm_call', arguments);
      final data = report['structuredContent'] as Map;
      expect(data['status'], 'partial');
      final rows = (data['records'] as List).cast<Map>();
      Map row(String key, String value) =>
          rows.singleWhere((item) => item[key] == value);
      expect(row('path', gone.path)['status'], 'missing');
      expect(row('id', containerId)['status'], 'alreadyAbsent');
      expect(row('id', foreignContainer)['reason'], 'engineChanged');
      expect(row('id', legacyContainer)['reason'], 'engineIdentityUnverified');
      expect(
        row('operationId', 'pending-create')['status'],
        'submissionUnverified',
      );
      expect(row('id', runId)['status'], 'present');
      expect(kube.startupReads, [
        '/api/v1/namespaces/work',
        '/apis/batch/v1/namespaces/work/jobs/${run.jobName}',
      ]);
      expect(row('imageId', oldImage)['result'], 'deleted');
      expect(row('imageId', pendingImage)['result'], 'pending');
      expect(row('imageId', legacyImage)['result'], 'pending');
      expect(row('imageId', legacyImage)['reason'], 'engineIdentityUnverified');
      expect(row('imageId', foreignImage)['result'], 'pending');
      expect(row('imageId', foreignImage)['reason'], 'engineChanged');
      expect(row('imageId', unreadableImage)['reason'], 'readbackUnavailable');
      expect(
        (await registry.retainedCleanupRecords(currentPath))
            .singleWhere((record) => record.id == containerId)
            .outcome
            .status,
        RetainedCleanupStatus.alreadyAbsent,
      );
      expect(
        (await registry.readIntent('pending-create'))!.phase,
        CreationPhase.prepared,
      );
      expect((bridge as _DockerIdentityBridge).deleteCalls, 0);
      expect(bridge.deletedImages, isEmpty);
      final engineCalls = List.of(bridge.calls);
      expect(identical(projects.startInventory(), start), isTrue);
      final repeated = await call(194, 'gcm_call', {
        ...arguments,
        'arguments': {'limit': 1},
      });
      expect(repeated['structuredContent'], containsPair('returned', 1));
      expect(bridge.calls, engineCalls);

      bridge.statusResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: '{}',
        stderr: '',
      );
      final restarted = ProjectService(
        cli: BridgeProjectCli(bridge),
        containerService: containers,
        imageService: ImageService(bridge: bridge, deletionAudit: audit),
        resourceDirectory: '${workspace.path}/resources',
        directoryRegistry: DirectoryRegistry(registry.storage),
      );
      await restarted.startInventory();
      final outcomes = restarted.startupInventory.records;
      expect(
        outcomes.singleWhere((row) => row['id'] == foreignContainer)['reason'],
        'engineIdentityUnverified',
      );
      expect(
        outcomes.singleWhere((row) => row['imageId'] == pendingImage)['reason'],
        'engineIdentityUnverified',
      );
      expect(await registry.retainedContainers(currentPath), hasLength(2));
    },
  );

  test(
    'managed Compose up reports missing takeover evidence over HTTP',
    () async {
      final root = await workspace.resolveSymbolicLinks();
      final file = '$root/compose.yaml';
      await File(file).writeAsString('services: {api: {image: demo:latest}}');
      final runtime = bridge as _DockerIdentityBridge;
      final before = snapshotPayload(
        id: 'api-old',
        image: 'demo:latest',
        labels: {
          ComposeService.projectLabel: 'demo',
          ComposeService.serviceLabel: 'api',
          ComposeService.workingDirectoryLabel: root,
        },
      );
      (before['configuration'] as Map)['docker'] = {
        'Id': '1' * 64,
        'Image': 'sha256:${'a' * 64}',
        'State': {
          'Health': {'Status': 'healthy'},
        },
      };
      final after = snapshotPayload(
        id: 'api-new',
        image: 'demo:latest',
        labels: {
          ComposeService.projectLabel: 'demo',
          ComposeService.serviceLabel: 'api',
          ComposeService.workingDirectoryLabel: root,
        },
      );
      (after['configuration'] as Map)['docker'] = {
        'Id': '2' * 64,
        'Image': 'sha256:${'b' * 64}',
        'State': {
          'Health': {'Status': 'healthy'},
        },
      };
      runtime.containers = [before];
      await projects.directoryRegistry.registerContainer(root, '1' * 64);
      runtime.onComposeUp = () => runtime.containers = [after];
      final (session, version) = await initialize();
      final (status, body, _) = await rpc(
        {
          'jsonrpc': '2.0',
          'id': 149,
          'method': 'tools/call',
          'params': {
            'name': 'gcm_call',
            'arguments': {
              'tool': 'compose_up',
              'arguments': {'file': file, 'path': root},
            },
          },
        },
        sessionId: session,
        protocolVersion: version,
      );
      expect(status, 200);
      final data = (body!['result'] as Map)['structuredContent'];
      expect(data, containsPair('exitCode', 0));
      expect(jsonEncode(data), contains('replacementUnverified'));
      expect(runtime.deletedImages, isEmpty);
    },
  );

  for (final scenario in [
    'deleted',
    'disabled',
    'staticReference',
    'missingExternalConfig',
    'unregisteredExternal',
    'thirdPartyReplacement',
    'recover',
  ]) {
    test('protected Compose rollout through real MCP: $scenario', () async {
      final root = await workspace.resolveSymbolicLinks();
      final runtime = bridge as _DockerIdentityBridge;
      final cli = FakeProjectCli();
      final imageService = ImageService(
        bridge: bridge,
        deletionAudit: ImageDeletionAudit(File('$root/rollout.sqlite3')),
      );
      projects = ProjectService(
        cli: cli,
        containerService: containers,
        imageService: imageService,
        directoryRegistry: projects.directoryRegistry,
        buildLogDirectory: '$root/build-logs',
      );
      await server.stop();
      final kubernetes = KubernetesService(open: () async => kube);
      addTearDown(kubernetes.dispose);
      kube.rollback = false;
      kube.oldPod = false;
      final compose = ComposeService(
        bridge: bridge,
        containerService: containers,
        directoryRegistry: projects.directoryRegistry,
        projectService: projects,
        kubernetes: kubernetes,
      );
      server = GcmMcpServer(
        systemService: SystemService(bridge: bridge),
        containerService: containers,
        projectService: projects,
        imageService: imageService,
        kubernetesService: kubernetes,
        composeService: compose,
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      final path = '$root/demo';
      await projects.initProject(path: path);
      await File('$path/Dockerfile').writeAsString('FROM scratch');
      final file = '$path/compose.yaml';
      const reference = 'demo-api:latest';
      final oldImage = 'sha256:${'1' * 64}';
      final newImage = 'sha256:${'2' * 64}';
      final cacheImage = 'sha256:${'3' * 64}';
      final oldId = 'a' * 64;
      final newId = 'b' * 64;
      final recoveredId = 'c' * 64;
      final cacheId = 'd' * 64;
      final hash = 'e' * 64;
      final gateway = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => gateway.close(force: true));
      final route = 'http://127.0.0.1:${gateway.port}/probe';
      var routed = oldId;
      final drained = <String>{};
      gateway.listen((request) async {
        request.response.write(
          jsonEncode({
            'containerId': routed,
            'drainedContainerIds': drained.toList(),
          }),
        );
        await request.response.close();
      });
      final config = {
        'name': 'demo',
        'services': {
          'api': {
            'image': reference,
            'labels': {
              'io.ghost233.gcm.rollout.url': route,
              'io.ghost233.gcm.rollout.rollback-image': 'none',
            },
          },
          'cache': {'image': 'cache:latest'},
          if (scenario == 'staticReference')
            'standby': {
              'image': 'docker.io/library/demo-api',
              'profiles': ['standby'],
            },
        },
      };
      await File(file).writeAsString(jsonEncode(config));
      Future<String> build(
        String imageId, {
        String? directory,
        String project = 'demo',
        String name = 'api',
      }) async {
        final buildReference = '$project-$name:latest';
        final process = FakeProjectCliProcess();
        cli.onStart = (_) {
          runtime.images.removeWhere(
            (row) => row['reference'] == buildReference,
          );
          addImage(runtime, buildReference, imageId: imageId, project: project);
          runtime.imageInspectResponses[imageId] =
              runtime.imageInspectResponses[buildReference]!;
          runtime.images.add({'reference': imageId, 'digest': imageId});
          unawaited(process.finish(0));
          return process;
        };
        final built = await projects.buildProject(
          path: directory ?? path,
          name: name,
        );
        expect(built.resourceTracking?['warning'], isNull);
        return (built.resourceTracking!['resource'] as Map)['id'] as String;
      }

      final oldResource = await build(oldImage);
      await build(newImage);
      if (scenario == 'disabled') {
        await projects.setImageHistoryGlobalEnabled(false);
      }
      await projects.startInventory();
      expect(
        projects.startupInventory.records,
        contains(
          allOf(
            containsPair('id', oldResource),
            containsPair(
              'reason',
              scenario == 'disabled'
                  ? 'imageHistoryDisabled'
                  : 'replacementUnverified',
            ),
          ),
        ),
      );
      expect(runtime.deletedImages, isEmpty);
      Map<String, Object?> container(
        String service,
        String id,
        String image,
        String ref, {
        String project = 'demo',
        String? workingDirectory,
        String? files,
      }) {
        final row = snapshotPayload(
          id: id,
          image: ref,
          labels: {
            ComposeService.projectLabel: project,
            ComposeService.serviceLabel: service,
            ComposeService.workingDirectoryLabel: workingDirectory ?? path,
            'com.docker.compose.project.config_files': ?files,
            'com.docker.compose.config-hash': hash,
            if (service == 'api') 'io.ghost233.gcm.rollout.url': route,
            if (service != 'cache') 'io.ghost233.gcm.rollout.url': route,
          },
        );
        (row['configuration'] as Map)['docker'] = {
          'Id': id,
          'Image': image,
          'State': {
            'Health': {'Status': 'healthy'},
          },
        };
        return row;
      }

      final shared = container(
        'cache',
        cacheId,
        cacheImage,
        'cache:latest',
        files: file,
      );
      final externalPath = '$root/independent';
      await Directory(externalPath).create();
      final externalFile = '$externalPath/compose.yaml';
      if (scenario != 'missingExternalConfig') {
        await File(externalFile).writeAsString(
          jsonEncode({
            'name': 'independent',
            'services': {
              'other': {'image': 'independent:latest'},
            },
          }),
        );
      }
      final plain = '$root/plain';
      await Directory(plain).create();
      await projects.directoryRegistry.registerContainer(plain, '4' * 64);
      if (scenario != 'unregisteredExternal') {
        await projects.directoryRegistry.registerContainer(
          externalPath,
          'f' * 64,
        );
      }
      final independent = container(
        'other',
        'f' * 64,
        cacheImage,
        'independent:latest',
        project: 'independent',
        workingDirectory: externalPath,
        files: externalFile,
      );
      final unchanged = [independent, shared];
      runtime.containers = [
        container('api', oldId, oldImage, reference),
        ...unchanged,
      ];
      await projects.directoryRegistry.registerContainers(path, [
        oldId,
        cacheId,
      ]);
      var nativeUps = 0;
      runtime.onComposeCommand = (arguments) async {
        final frozenFile = arguments[arguments.indexOf('--file') + 1];
        if (arguments.contains('config')) {
          if (!await File(frozenFile).exists()) {
            return const BridgeCommandResult(
              exitCode: 1,
              stdout: '',
              stderr: 'missing config',
            );
          }
          final output = arguments.contains('--hash')
              ? '${arguments.last} $hash'
              : await File(frozenFile).readAsString();
          return BridgeCommandResult(exitCode: 0, stdout: output, stderr: '');
        }
        expect(
          arguments,
          containsAll([
            'up',
            '--no-deps',
            '--no-build',
            '--pull',
            'never',
            'api',
          ]),
        );
        nativeUps++;
        final model = jsonDecode(await File(frozenFile).readAsString()) as Map;
        final selected = (model['services'] as Map)['api'] as Map;
        if (selected['image'] == oldImage) {
          expect(scenario, 'recover');
          routed = recoveredId;
          runtime.containers = [
            container('api', recoveredId, oldImage, oldImage),
            ...unchanged,
          ];
        } else {
          expect(selected['image'], reference);
          runtime.containers = [
            container(
              'api',
              newId,
              newImage,
              reference,
              files: scenario == 'thirdPartyReplacement' ? file : frozenFile,
            ),
            ...unchanged,
          ];
          if (scenario != 'recover' && scenario != 'thirdPartyReplacement') {
            routed = newId;
            drained.add(oldId);
          }
        }
        return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
      };
      final (session, version) = await initialize();
      var seq = 100;
      Future<Map<String, Object?>> call(
        String name,
        Map<String, Object?> arguments,
      ) async {
        final (status, body, _) = await rpc(
          {
            'jsonrpc': '2.0',
            'id': seq++,
            'method': 'tools/call',
            'params': {'name': name, 'arguments': arguments},
          },
          sessionId: session,
          protocolVersion: version,
        );
        expect(status, 200);
        return (body!['result'] as Map).cast<String, Object?>();
      }

      Future<Map<String, Object?>> gcm(
        String tool,
        Map<String, Object?> args,
      ) => call('gcm_call', {'tool': tool, 'arguments': args});
      final help = await call('gcm_help', {'tool': 'compose_up'});
      expect(jsonEncode(help), contains('protectRollout'));
      final args = {
        'file': file,
        'path': path,
        'services': ['api'],
        'protectRollout': true,
      };
      expect(
        (await gcm('compose_up', {...args, 'drained': true}))['isError'],
        isTrue,
      );
      expect(
        (await gcm('compose_up', {
          ...args,
          'services': ['api', 'cache'],
        }))['isError'],
        isTrue,
      );
      expect(nativeUps, 0);
      final result = await gcm('compose_up', args);
      expect(runtime.containers.last, same(shared));
      expect(
        runtime.containers[runtime.containers.length - 2],
        same(independent),
      );
      if (scenario == 'thirdPartyReplacement') {
        expect(result['isError'], isTrue);
        expect(jsonEncode(result), contains('Recovery could not be verified'));
        expect(nativeUps, 1);
        expect(runtime.deletedImages, isEmpty);
        return;
      }
      if (scenario == 'recover') {
        expect(result['isError'], isTrue);
        expect(jsonEncode(result), contains('previous image is serving'));
        expect(nativeUps, 2);
        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final response = await (await client.getUrl(Uri.parse(route))).close();
        expect(
          jsonDecode(await utf8.decoder.bind(response).join()),
          containsPair('containerId', recoveredId),
        );
        expect(runtime.deletedImages, isEmpty);
        return;
      }
      expect(nativeUps, 1);
      expect(routed, newId);
      final history =
          ((result['structuredContent'] as Map)['imageHistory'] as List).single
              as Map;
      expect(history['id'], oldResource);
      expect(history['identity'], oldImage);
      if (scenario == 'deleted') {
        expect(history['result'], 'deleted');
        expect(runtime.deletedImages, [oldImage]);
        expect((await imageService.inspect(reference)).digest, newImage);
        final audit = await gcm('image_delete_audit', {'imageId': oldImage});
        expect(jsonEncode(audit), contains('verifiedReplacement'));

        await projects.directoryRegistry.setCleanupPolicy(
          path,
          workspacePreauthorization: true,
        );
        final replacement = runtime.containers.first;
        final docker =
            (replacement['configuration'] as Map)['docker']
                as Map<String, Object?>;
        docker.addAll(<String, Object>{
          'ExecIDs': ['another-agent-exec'],
          'HostConfig': {'AutoRemove': false},
        });
        docker['State'] = <String, Object?>{
          ...(docker['State'] as Map).cast<String, Object?>(),
          'Status': 'running',
          'Running': true,
          'StartedAt': '2026-01-01T00:00:00Z',
        };
        final wrap = await gcm('project_cleanup_plan', {
          'path': path,
          'mode': 'workspace',
          'prepareApproval': true,
          'preauthorized': true,
        });
        final plan = wrap['structuredContent'] as Map;
        expect(plan['workspaceReleasePreauthorized'], true);
        expect(plan, isNot(contains('planId')));
        expect(
          plan['retained'],
          contains(
            allOf(
              containsPair('id', newId),
              containsPair('reason', 'exclusiveUseUnknown'),
            ),
          ),
        );
        expect(runtime.stopCalls, 0);
        expect(runtime.deleteCalls, 0);
        expect(runtime.deletedImages, [oldImage]);

        // A subsequent independent rollout must work after GCM removes the first snapshot.
        final firstRolledOut = runtime.containers.first;
        final firstConfiguration = firstRolledOut['configuration'] as Map;
        final firstLabels = firstConfiguration['labels'] as Map;
        final vanished =
            firstLabels['com.docker.compose.project.config_files'] as String;
        expect(await File(vanished).exists(), isFalse);
        await projects.initProject(path: externalPath);
        await File('$externalPath/Dockerfile').writeAsString('FROM scratch');
        const otherReference = 'independent-other:latest';
        final otherOldImage = 'sha256:${'6' * 64}';
        final otherNewImage = 'sha256:${'4' * 64}';
        final otherOldId = 'f' * 64;
        final otherNewId = '5' * 64;
        await build(
          otherOldImage,
          directory: externalPath,
          project: 'independent',
          name: 'other',
        );
        await build(
          otherNewImage,
          directory: externalPath,
          project: 'independent',
          name: 'other',
        );
        await File(externalFile).writeAsString(
          jsonEncode({
            'name': 'independent',
            'services': {
              'other': {
                'image': otherReference,
                'labels': {
                  'io.ghost233.gcm.rollout.url': route,
                  'io.ghost233.gcm.rollout.rollback-image': 'none',
                },
              },
            },
          }),
        );
        runtime.containers[1] = container(
          'other',
          otherOldId,
          otherOldImage,
          otherReference,
          project: 'independent',
          workingDirectory: externalPath,
          files: externalFile,
        );
        routed = otherOldId;
        final previousHandler = runtime.onComposeCommand!;
        runtime.onComposeCommand = (arguments) async {
          if (arguments.contains('config')) return previousHandler(arguments);
          expect(arguments.last, 'other');
          final staged = arguments[arguments.indexOf('--file') + 1];
          runtime.containers[1] = container(
            'other',
            otherNewId,
            otherNewImage,
            otherReference,
            project: 'independent',
            workingDirectory: externalPath,
            files: staged,
          );
          routed = otherNewId;
          drained.add(otherOldId);
          return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
        };
        final subsequent = await gcm('compose_up', {
          'file': externalFile,
          'path': externalPath,
          'services': ['other'],
          'protectRollout': true,
        });
        expect(
          jsonEncode(subsequent['structuredContent']),
          contains('verifiedReplacement'),
        );
        expect(runtime.deletedImages, [oldImage, otherOldImage]);
        expect(runtime.containers.first, same(firstRolledOut));
      } else if (scenario == 'unregisteredExternal') {
        expect(history['result'], 'deleted');
        expect(history['reason'], 'verifiedReplacement');
        expect(runtime.deletedImages, [oldImage]);
      } else {
        expect(history['result'], 'retained');
        expect(history['reason'], switch (scenario) {
          'disabled' => 'imageHistoryDisabled',
          'missingExternalConfig' => 'replacementUnverified',
          _ => scenario,
        });
        expect(runtime.deletedImages, isEmpty);
      }
    });
  }

  test('verified image history observes deletion and stops an old batch after revoke and reopen', () async {
    final root = await workspace.resolveSymbolicLinks();
    final runtime = bridge as _DockerIdentityBridge;
    final cli = FakeProjectCli();
    final imageService = ImageService(
      bridge: bridge,
      deletionAudit: ImageDeletionAudit(File('$root/image-history.sqlite3')),
    );
    projects = ProjectService(
      cli: cli,
      containerService: containers,
      imageService: imageService,
      directoryRegistry: projects.directoryRegistry,
      buildLogDirectory: '$root/build-logs',
    );
    await server.stop();
    final kubernetes = KubernetesService(open: () async => kube);
    server = GcmMcpServer(
      systemService: SystemService(bridge: runtime),
      containerService: containers,
      projectService: projects,
      imageService: imageService,
      kubernetesService: kubernetes,
      port: 0,
      enableJsonResponse: true,
    );
    await server.start();
    kube.rollback = false;
    kube.oldPod = false;
    final (session, version) = await initialize();
    var sequence = 150;
    Future<Map> call(String name, Map<String, Object?> arguments) async {
      final (status, body, _) = await rpc(
        {
          'jsonrpc': '2.0',
          'id': sequence++,
          'method': 'tools/call',
          'params': {'name': name, 'arguments': arguments},
        },
        sessionId: session,
        protocolVersion: version,
      );
      expect(status, 200);
      return body!['result'] as Map;
    }

    Future<Map> gcm(String tool, Map<String, Object?> arguments) =>
        call('gcm_call', {'tool': tool, 'arguments': arguments});
    Future<String> directory(String prefix) async {
      final path = '$root/$prefix';
      await projects.initProject(path: path);
      await File('$path/Dockerfile').writeAsString('FROM scratch\n');
      return path;
    }

    Future<String> build(
      String path,
      String project,
      String name,
      String value,
    ) async {
      final reference = '$project-$name:latest';
      final id = 'sha256:${value * 64}';
      final process = FakeProjectCliProcess();
      cli.onStart = (_) {
        runtime.images.removeWhere((image) => image['reference'] == reference);
        addImage(runtime, reference, imageId: id, project: project);
        runtime.imageInspectResponses[id] =
            runtime.imageInspectResponses[reference]!;
        runtime.images.add({'reference': id, 'digest': id});
        unawaited(process.finish(0));
        return process;
      };
      final result = await projects.buildProject(path: path, name: name);
      expect(result.resourceTracking?['warning'], isNull);
      return (result.resourceTracking!['resource'] as Map)['id'] as String;
    }

    final first = await directory('first');
    final second = await directory('second');
    final oldTag = await build(first, 'first', 'old', '1');
    final currentTag = await build(first, 'first', 'new', '2');
    final oldId = await build(first, 'first', 'same', '3');
    final currentId = await build(first, 'first', 'same', '4');
    final oldOther = await build(second, 'second', 'same', '5');
    final currentOther = await build(second, 'second', 'same', '6');
    addImage(runtime, 'shared:latest', imageId: 'sha256:${'1' * 64}');
    final a = ImageHistoryReplacement(
      path: first,
      previousResourceId: oldTag,
      currentResourceId: currentTag,
    );
    final b = ImageHistoryReplacement(
      path: first,
      previousResourceId: oldId,
      currentResourceId: currentId,
    );
    final c = ImageHistoryReplacement(
      path: second,
      previousResourceId: oldOther,
      currentResourceId: currentOther,
    );
    Future<List<Map<String, Object?>>> reclaim(
      Iterable<ImageHistoryReplacement> items, {
      bool proof = true,
      void Function()? afterKubeRead,
    }) => projects.reclaimImageHistory(
      replacements: items,
      readReplacement: (_) async => proof ? [] : null,
      readKubernetesImages: () async {
        final inventory = await kubernetes.readImageReferences();
        afterKubeRead?.call();
        return inventory;
      },
    );
    expect(
      (await reclaim([a], proof: false)).single['reason'],
      'replacementUnverified',
    );
    expect(runtime.deletedImages, isEmpty);
    final stopped = snapshotPayload(
      id: 'stopped',
      image: 'first-same:latest',
      status: 'stopped',
    );
    (stopped['configuration'] as Map)['docker'] = {
      'Id': 'e' * 64,
      'Image': 'sha256:${'3' * 64}',
    };
    runtime.containers.add(stopped);
    expect((await reclaim([b])).single['reason'], 'containerReference');
    runtime.containers.clear();
    kube.oldPod = true;
    kube.podImageId = 'sha256:${'3' * 64}';
    expect((await reclaim([b])).single['reason'], 'kubernetesPodImageId');
    kube.oldPod = false;
    await projects.setImageHistoryGlobalEnabled(false);
    expect((await reclaim([a])).single['reason'], 'imageHistoryDisabled');
    expect(runtime.deletedImages, isEmpty);
    await projects.setImageHistoryGlobalEnabled(true);
    final drifted = await reclaim(
      [b],
      afterKubeRead: () {
        addImage(runtime, 'new-alias:latest', imageId: 'sha256:${'3' * 64}');
      },
    );
    expect(drifted.single['reason'], 'identityChanged');
    runtime.images.removeWhere((row) => row['reference'] == 'new-alias:latest');
    runtime.imageInspectResponses.remove('new-alias:latest');
    final originalTag = runtime.imageInspectResponses['first-old:latest'];
    var checks = 0;
    runtime.onImageInspect = (reference) {
      if (reference == 'first-new:latest' && ++checks == 2) {
        runtime.imageInspectResponses['first-old:latest'] =
            runtime.imageInspectResponses['first-new:latest']!;
      }
    };
    expect((await reclaim([a])).single['reason'], 'identityChanged');
    runtime.onImageInspect = null;
    runtime.imageInspectResponses['first-old:latest'] = originalTag!;
    expect(runtime.deletedImages, isEmpty);
    final help = await call('gcm_help', {
      'tool': 'project_cleanup_policy_tighten',
    });
    expect(jsonEncode(help), contains('disableImageHistory'));
    final crossDirectory = await gcm('project_cleanup_execute', {
      'path': [first, second],
      'planId': 'unknown',
      'approved': [oldTag, oldOther],
    });
    expect(crossDirectory['isError'], isTrue);
    final batchPreview = await gcm('project_cleanup_history_batch_plan', {
      'paths': [first, second],
    });
    expect(batchPreview['isError'], isNot(true), reason: '$batchPreview');
    final historyGroups =
        batchPreview['structuredContent']['directories'] as List;
    expect(historyGroups.map((row) => row['path']), [first, second]);
    expect(
      historyGroups.every((row) => (row['candidates'] as List).isEmpty),
      isTrue,
    );
    final batchImageAttempt = await gcm(
      'project_cleanup_history_batch_execute',
      {
        'approvals': [
          {
            'path': first,
            'planId': historyGroups[0]['planId'],
            'approved': [oldTag],
          },
          {
            'path': second,
            'planId': historyGroups[1]['planId'],
            'approved': [oldOther],
          },
        ],
      },
    );
    expect(batchImageAttempt['isError'], isTrue);
    expect(runtime.deletedImages, isEmpty);
    final submitted = Completer<void>();
    final release = Completer<void>();
    runtime.afterImageDelete = (reference) async {
      if (reference == 'first-old:latest') {
        submitted.complete();
        await release.future;
        runtime.imageInspectFailures['sha256:${'1' * 64}'] =
            'connection invalid';
      }
    };
    final inFlight = reclaim([a, b, c]);
    try {
      await submitted.future.timeout(const Duration(seconds: 5));
      final revoked = await gcm('project_cleanup_policy_tighten', {
        'path': first,
        'action': 'disableImageHistory',
      });
      expect(
        revoked['structuredContent'],
        containsPair('imageHistoryEnabled', false),
      );
      final preview = await gcm('project_cleanup_plan', {
        'path': first,
        'mode': 'history',
      });
      expect(
        jsonEncode(preview['structuredContent']),
        contains('imageHistoryDisabled'),
      );
      final denied = await gcm('project_cleanup_policy_tighten', {
        'path': first,
        'action': 'enableImageHistory',
      });
      expect(denied['isError'], isTrue);
      final selection = await projects.readDirectoryCleanupPolicy(first);
      await projects.setDirectoryImageHistoryEnabled(selection, true);
    } finally {
      release.complete();
    }
    final results = await inFlight;
    expect(results.map((result) => result['path']), [first, first, second]);
    expect(results.map((result) => result['result']), [
      'pending',
      'retained',
      'deleted',
    ]);
    expect(results[1]['reason'], GcmErrorCode.permissionDenied.wireName);
    expect(runtime.deletedImages, ['first-old:latest', 'sha256:${'5' * 64}']);
    runtime.imageInspectFailures.clear();
    expect((await reclaim([a], proof: false)).single['result'], 'tagRemoved');
    runtime.afterImageDelete = (reference) async {
      runtime.imageInspectFailures[reference] = 'connection invalid';
    };
    expect((await reclaim([b])).single['result'], 'pending');
    runtime.imageInspectFailures.clear();
    await projects.setImageHistoryGlobalEnabled(false);
    expect((await reclaim([b], proof: false)).single['result'], 'deleted');
    expect(runtime.deletedImages, [
      'first-old:latest',
      'sha256:${'5' * 64}',
      'sha256:${'3' * 64}',
    ]);
    expect(
      (await imageService.inspect('first-same:latest')).digest,
      'sha256:${'4' * 64}',
    );
    expect(
      (await imageService.inspect('shared:latest')).digest,
      'sha256:${'1' * 64}',
    );
    final pendingAudit = await gcm('image_delete_audit', {
      'project': first,
      'result': 'pending',
    });
    expect((pendingAudit['structuredContent'] as Map)['entries'], isEmpty);
    final audit = await gcm('image_delete_audit', {
      'project': first,
      'result': 'tagRemoved',
    });
    expect((audit['structuredContent'] as Map)['entries'], [
      allOf(
        containsPair('source', 'automaticHistory'),
        containsPair('reason', 'verifiedReplacement'),
      ),
    ]);
  });

  test('initialize 握手成功并声明 tools 能力', () async {
    final (sessionId, protocolVersion) = await initialize();
    expect(protocolVersion, isNotNull);
    expect(sessionId, isNotNull);

    final (status, body, _) = await rpc(
      <String, dynamic>{'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
      sessionId: sessionId,
      protocolVersion: protocolVersion,
    );
    expect(status, 200);
    final tools = (body!['result'] as Map<String, dynamic>)['tools'] as List;
    final names = tools.map((t) => (t as Map)['name']).toSet();
    expect(names, containsAll(['gcm_help', 'gcm_call']));
  });

  test(
    'directory policy is discoverable, readable and cannot be self-granted',
    () async {
      final path = await workspace.resolveSymbolicLinks();
      final child = await Directory('$path/child').create();
      final registry = DirectoryRegistry(File('$path/registry'));
      await registry.setCleanupPolicy(path, treePreauthorization: true);
      await registry.register(child.path, 'fixture');
      final (session, version) = await initialize();
      var id = 10;
      Future<Map> call(String name, Map<String, Object?> arguments) async {
        final (status, body, _) = await rpc(
          {
            'jsonrpc': '2.0',
            'id': id++,
            'method': 'tools/call',
            'params': {'name': name, 'arguments': arguments},
          },
          sessionId: session,
          protocolVersion: version,
        );
        expect(status, 200);
        return body!['result'] as Map;
      }

      const name = 'project_cleanup_policy';
      final help = await call('gcm_help', {'tool': name});
      expect(help['isError'], isNot(true));
      final definition = (help['structuredContent'] as Map)['tool'] as Map;
      expect(definition['annotations'], containsPair('readOnlyHint', true));
      final schema = catalogEntryByName(name)!.outputSchema;
      expect(definition['outputSchema'], schema.toJson());

      Future<Map> query(Map<String, Object?> arguments) =>
          call('gcm_call', {'tool': name, 'arguments': arguments});
      final inherited = await query({'path': child.path});
      final active = inherited['structuredContent'] as Map<String, dynamic>;
      schema.validate(active);
      expect(active, containsPair('path', child.path));
      expect(active, containsPair('workspaceReleasePreauthorized', true));
      expect(active, containsPair('inheritedFrom', path));

      await registry.setCleanupPolicy(child.path, longTermRetention: true);
      final denied = await query({
        'path': child.path,
        'longTermRetention': false,
      });
      expect(denied['isError'], true);
      final kept = await query({'path': child.path});
      expect(
        kept['structuredContent'],
        containsPair('longTermRetention', true),
      );
      expect(
        kept['structuredContent'],
        containsPair('workspaceReleasePreauthorized', false),
      );
      final missing = await query({'path': '$path/missing'});
      expect(missing['isError'], true);

      const tighten = 'project_cleanup_policy_tighten';
      final tightenHelp = await call('gcm_help', {'tool': tighten});
      expect(tightenHelp['isError'], isNot(true));
      final unregistered = await Directory('$path/unregistered').create();
      Future<Map> change(String path, String action, {bool? approved}) => call(
        'gcm_call',
        {
          'tool': tighten,
          'arguments': {'path': path, 'action': action, 'approved': ?approved},
        },
      );
      final allowed = await change(
        child.path,
        'disableWorkspacePreauthorization',
      );
      expect(allowed['isError'], isNot(true));
      final reread = (await query({'path': child.path}))['structuredContent'];
      expect(reread, containsPair('workspacePreauthorization', false));
      expect(reread, containsPair('longTermRetention', true));
      final unknown = await change(
        unregistered.path,
        'enableLongTermRetention',
      );
      expect(unknown['isError'], true);
      expect(await registry.registeredDirectories(), [child.path]);
      final fresh = await Directory('$path/fresh').create();
      await registry.register(fresh.path, 'fixture');
      await registry.setCleanupPolicy(
        fresh.path,
        workspacePreauthorization: true,
      );
      final desktopSelection = await projects.readDirectoryCleanupPolicy(
        fresh.path,
      );
      final protected = await change(fresh.path, 'enableLongTermRetention');
      expect(
        protected['structuredContent'],
        containsPair('longTermRetention', true),
      );
      await change(fresh.path, 'disableWorkspacePreauthorization');
      final desktopSaved = await projects.saveDirectoryCleanupPolicy(
        desktopSelection,
        workspacePreauthorization: desktopSelection.workspacePreauthorization,
        treePreauthorization: true,
        longTermRetention: desktopSelection.longTermRetention,
      );
      expect(desktopSaved.workspacePreauthorization, isFalse);
      expect(desktopSaved.longTermRetention, isTrue);
      expect(desktopSaved.treePreauthorization, isTrue);
      final attemptedGrant = await change(
        fresh.path,
        'enableWorkspacePreauthorization',
        approved: true,
      );
      expect(attemptedGrant['isError'], true);
      expect(
        (await query({'path': fresh.path}))['structuredContent'],
        containsPair('workspaceReleasePreauthorized', false),
      );
    },
  );

  test(
    'HTTP history batch only deletes the approved A subset per directory',
    () async {
      final (session, version) = await initialize();
      var requestId = 20;
      Future<Map> call(String name, Map<String, Object?> arguments) async {
        final (status, body, _) = await rpc(
          {
            'jsonrpc': '2.0',
            'id': requestId++,
            'method': 'tools/call',
            'params': {'name': name, 'arguments': arguments},
          },
          sessionId: session,
          protocolVersion: version,
        );
        expect(status, 200);
        return body!['result'] as Map;
      }

      Future<Map> invoke(String tool, Map<String, Object?> args) =>
          call('gcm_call', {'tool': tool, 'arguments': args});
      const planTool = 'project_cleanup_history_batch_plan';
      const executeTool = 'project_cleanup_history_batch_execute';
      final root = await workspace.resolveSymbolicLinks();
      final first = (await Directory('$root/first').create()).path;
      final second = (await Directory('$first/child').create()).path;
      final alias = (await Link('$root/alias').create(first)).path;
      await File('$second/ghostcontainer.toml')
          .writeAsString('prefix = "batch"\n');
      const finishedAt = '2026-10-20T09:00:00Z';
      final drift = 'a' * 64;
      final approved = 'b' * 64;
      final cancelled = 'c' * 64;
      final kept = 'd' * 64;
      final unassociated = 'e' * 64;
      final shared = 'f' * 64;
      final paused = '1' * 64;
      final snapshots = <String, Map<String, Object?>>{};
      for (final (path, id) in [
        (first, drift),
        (second, approved),
        (second, cancelled),
        (second, kept),
        (second, unassociated),
        (second, shared),
        (second, paused),
      ]) {
        final name = 'gcm-task-${id.substring(0, 32)}';
        final row = snapshotPayload(
          id: name,
          status: id == paused ? 'paused' : 'stopped',
          labels: {composeTaskLabel: name},
        );
        (row['configuration'] as Map)['docker'] = {
          'Id': id,
          'State': {
            'Status': id == paused ? 'paused' : 'exited',
            'Running': id == paused,
            'FinishedAt': finishedAt,
          },
        };
        bridge.containers.add(row);
        snapshots[id] = row;
        if (id == unassociated) continue;
        final registry = projects.directoryRegistry;
        await registry.registerRetainedContainer(path, id, name);
        await registry.updateRetainedContainer(
          path,
          id,
          (row, _) async => RetainedContainer(
            id: row.id,
            name: row.name,
            collectedExit: finishedAt,
            keep: id == kept,
          ),
        );
      }
      // A separate legacy project still references this native container.
      final legacyReference = await invoke('project_resource_record', {
        'project': 'independent',
        'kind': 'container',
        'reference': 'gcm-task-${shared.substring(0, 32)}',
        'purpose': 'protected fixture reference',
      });
      expect(
        legacyReference['isError'],
        isNot(true),
        reason: '$legacyReference',
      );

      final help = await call('gcm_help', {'tool': planTool});
      expect(help['isError'], isNot(true), reason: '$help');
      expect(
        (await invoke(planTool, {
          'paths': [first, second],
          'mode': 'workspace',
        }))['isError'],
        true,
      );
      final preview = await invoke(planTool, {
        'paths': [first, alias, second],
      });
      expect(preview['isError'], isNot(true), reason: '$preview');
      final groups = preview['structuredContent']['directories'] as List;
      expect(groups.map((group) => group['path']), [first, second]);
      expect(
        (groups[1]['candidates'] as List).map((row) => row['id']),
        unorderedEquals([approved, cancelled]),
      );
      expect(bridge.deleteCalls, 0);
      final legacy = await invoke('project_cleanup_plan', {'path': second});
      expect(legacy['isError'], isNot(true), reason: '$legacy');
      Map<String, Object?> approval(int i, List<String> ids) => {
        'path': groups[i]['path'],
        'planId': groups[i]['planId'],
        'approved': ids,
      };
      final invalid = await invoke(executeTool, {
        'approvals': [
          approval(0, [drift]),
          approval(1, [approved, kept]),
        ],
      });
      expect(invalid['isError'], true);
      for (final invalidGroup in [
        {
          ...approval(1, [approved]),
          'planId': legacy['structuredContent']['planId'],
        },
        {
          ...approval(1, [approved]),
          'planId': groups[0]['planId'],
        },
        approval(1, [approved, approved]),
        approval(1, [unassociated]),
      ]) {
        expect(
          (await invoke(executeTool, {
            'approvals': [
              approval(0, [drift]),
              invalidGroup,
            ],
          }))['isError'],
          true,
        );
      }
      expect(
        (await invoke(
          'project_cleanup_execute',
          approval(0, [drift]),
        ))['isError'],
        true,
      );
      expect(bridge.deleteCalls, 0);
      ((snapshots[drift]!['configuration'] as Map)['docker'] as Map)['State'] =
          {'Status': 'running', 'Running': true};
      final selection = {
        'approvals': [
          approval(0, [drift]),
          approval(1, [approved]),
        ],
      };
      final result = await invoke(executeTool, selection);
      expect(result['isError'], isNot(true), reason: '$result');
      final outcomes = result['structuredContent']['directories'] as List;
      expect(outcomes[0]['skipped'], [containsPair('id', drift)]);
      expect(outcomes[1]['deleted'], [approved]);
      expect(bridge.deleteCalls, 1);
      await invoke(executeTool, selection);
      expect(bridge.deleteCalls, 1);
      final receipt = await invoke('project_cleanup_records', {
        'path': second,
        'planId': groups[1]['planId'],
      });
      expect(receipt['structuredContent']['records'], [
        allOf(
          containsPair('id', approved),
          containsPair('source', 'mcp'),
          containsPair('status', 'deleted'),
        ),
      ]);

      Future<Map> previewRemaining() async {
        final response = await invoke(planTool, {
          'paths': [second],
        });
        return (response['structuredContent']['directories'] as List).single
            as Map;
      }

      Future<Map> executeRemaining(Map group) => invoke(executeTool, {
        'approvals': [
          {
            'path': second,
            'planId': group['planId'],
            'approved': [cancelled],
          },
        ],
      });
      final expires = await previewRemaining();
      clockOffset = const Duration(minutes: 31);
      final expired = await executeRemaining(expires);
      expect(
        (expired['structuredContent']['directories'] as List).single,
        containsPair('error', 'CONFLICT'),
      );
      expect(bridge.deleteCalls, 1);
      final revoked = await previewRemaining();
      await projects.setImageHistoryGlobalEnabled(false);
      expect((await previewRemaining())['candidates'], [
        containsPair('id', cancelled),
      ]);
      final stale = await executeRemaining(revoked);
      expect(
        (stale['structuredContent']['directories'] as List).single['skipped'],
        [containsPair('reason', 'historyPolicyChanged')],
      );
      expect(bridge.deleteCalls, 1);

      final runtime = bridge as _DockerIdentityBridge;
      runtime.pendingDeletes.add(cancelled);
      final fresh = await previewRemaining();
      final inFlight = await executeRemaining(fresh);
      expect(
        (inFlight['structuredContent']['directories'] as List)
            .single['pending'],
        [cancelled],
      );
      await projects.setImageHistoryGlobalEnabled(true);
      final pending = await invoke('project_cleanup_records', {
        'path': second,
        'planId': fresh['planId'],
      });
      expect(pending['structuredContent']['records'], [
        allOf(
          containsPair('id', cancelled),
          containsPair('observation', 'present'),
        ),
      ]);
      expect((await previewRemaining())['candidates'], isEmpty);
      expect(bridge.deleteCalls, 2);
    },
  );

  test(
    'cleanup preview discovers modes, reads results and cannot execute',
    () async {
      final (session, version) = await initialize();
      var id = 20;
      Future<Map> call(String name, Map<String, Object?> arguments) async {
        final (status, body, _) = await rpc(
          {
            'jsonrpc': '2.0',
            'id': id++,
            'method': 'tools/call',
            'params': {'name': name, 'arguments': arguments},
          },
          sessionId: session,
          protocolVersion: version,
        );
        expect(status, 200);
        return body!['result'] as Map;
      }

      final help = await call('gcm_help', {'tool': 'project_cleanup_plan'});
      final tool = (help['structuredContent'] as Map)['tool'] as Map;
      final schema = catalogEntryByName('project_cleanup_plan')!.outputSchema;
      expect(tool['outputSchema'], schema.toJson());
      expect(
        tool['inputSchema']['properties']['preauthorized']['type'],
        'boolean',
      );
      expect(tool['inputSchema']['properties']['mode']['enum'], [
        'history',
        'workspace',
        'deep',
      ]);
      expect(
        tool['inputSchema']['properties']['prepareApproval']['type'],
        'boolean',
      );
      final path = await workspace.resolveSymbolicLinks();
      for (final mode in ['history', 'workspace', 'deep']) {
        final result = await call('gcm_call', {
          'tool': 'project_cleanup_plan',
          'arguments': {'path': path, 'mode': mode},
        });
        expect(result['isError'], isNot(true));
        final preview = result['structuredContent'] as Map;
        schema.validate(preview);
        expect(preview['path'], path);
        expect(preview['mode'], mode);
        expect(preview['executable'], false);
        expect(preview.containsKey('planId'), isFalse);
      }
      final explicitFalse = await call('gcm_call', {
        'tool': 'project_cleanup_plan',
        'arguments': {
          'path': path,
          'mode': 'workspace',
          'prepareApproval': false,
        },
      });
      expect(
        (explicitFalse['structuredContent'] as Map).containsKey('planId'),
        isFalse,
      );
      for (final arguments in [
        {'path': path, 'mode': 'unknown'},
        {'project': 'demo', 'mode': 'history'},
        {'path': path, 'prepareApproval': true},
        {'path': path, 'mode': 'history', 'prepareApproval': true},
        {'project': 'demo', 'mode': 'workspace', 'prepareApproval': true},
        {'path': path, 'mode': 'workspace', 'prepareApproval': 'true'},
      ]) {
        final denied = await call('gcm_call', {
          'tool': 'project_cleanup_plan',
          'arguments': arguments,
        });
        expect(denied['isError'], true);
      }
      expect(await File('$path/registry').exists(), isFalse);

      final managed = await Directory('$path/managed').create();
      final child = await Directory('${managed.path}/child').create();
      final alias = await Link('$path/alias').create(managed.path);
      final registry = DirectoryRegistry(File('$path/registry'));
      final parentId = 'a' * 64;
      final childId = 'b' * 64;
      final unknownId = 'c' * 64;
      final firstTask = 'd' * 64;
      final secondTask = 'e' * 64;
      const finishedAt = '2026-10-20T09:00:00Z';
      for (final (taskId, suffix) in [(firstTask, 'd'), (secondTask, 'e')]) {
        final name = 'gcm-task-${suffix * 32}';
        final row = snapshotPayload(
          id: name,
          status: 'stopped',
          labels: {composeTaskLabel: name},
        );
        (row['configuration'] as Map)['docker'] = {
          'Id': taskId,
          'State': {
            'Status': 'exited',
            'Running': false,
            'FinishedAt': finishedAt,
          },
        };
        bridge.containers.add(row);
        await registry.registerRetainedContainer(managed.path, taskId, name);
        await registry.updateRetainedContainer(
          managed.path,
          taskId,
          (row, _) async => RetainedContainer(
            id: row.id,
            name: row.name,
            collectedExit: finishedAt,
          ),
        );
      }
      for (final (name, identity) in [
        ('owned', parentId),
        ('child', childId),
        ('unrecorded', unknownId),
      ]) {
        final row = snapshotPayload(
          id: name,
          status: 'stopped',
          labels: {'com.docker.compose.project': 'shared-name'},
        );
        (row['configuration'] as Map)['docker'] = {'Id': identity};
        bridge.containers.add(row);
      }
      await registry.registerContainer(managed.path, parentId);
      await registry.registerContainer(child.path, childId);
      final before = await registry.storage.readAsString();
      Future<Map> business(String tool, Map<String, Object?> args) async {
        final result = await call('gcm_call', {
          'tool': tool,
          'arguments': args,
        });
        expect(result['isError'], isNot(true), reason: '$result');
        return result['structuredContent'] as Map;
      }

      final record = await business('project_resource_record', {
        'project': 'compat',
        'kind': 'container',
        'reference': 'owned',
        'purpose': 'acceptance',
        'temporary': true,
        'resultsCollected': true,
      });
      final legacy = await business('project_cleanup_plan', {
        'project': 'compat',
      });
      expect((legacy['candidates'] as List).single['id'], record['id']);
      expect(legacy.containsKey('mode'), isFalse);
      schema.validate(legacy);
      final directoryPlan = await business('project_cleanup_plan', {
        'path': managed.path,
      });
      schema.validate(directoryPlan);
      expect((directoryPlan['candidates'] as List).map((row) => row['id']), [
        firstTask,
        secondTask,
      ]);
      final previews = await Future.wait(
        ['history', 'workspace', 'deep'].map(
          (mode) => business('project_cleanup_plan', {
            'path': mode == 'workspace' ? managed.path : alias.path,
            'mode': mode,
          }),
        ),
      );
      for (final result in previews) {
        expect(result['path'], managed.path);
        expect(result['directoryStatus'], 'available');
        expect(result['candidates'], isEmpty);
        expect(
          result['retained'],
          contains(containsPair('identity', parentId)),
        );
        expect(
          result['retained'],
          isNot(contains(containsPair('identity', childId))),
        );
        expect(
          result['unassociated'],
          contains(containsPair('identity', unknownId)),
        );
      }
      bridge.containerListThrows = true;
      final incomplete = await business('project_cleanup_plan', {
        'path': managed.path,
        'mode': 'history',
      });
      expect(incomplete['candidates'], isEmpty);
      expect(
        incomplete['unavailable'],
        contains(containsPair('reason', 'inventoryIncomplete')),
      );
      expect(
        incomplete['retained'],
        contains(containsPair('identity', parentId)),
      );
      bridge.containerListThrows = false;
      expect(await registry.storage.readAsString(), before);
      expect(bridge.deleteCalls, 0);
      final denied = await call('gcm_call', {
        'tool': 'project_cleanup_execute',
        'arguments': {
          'project': 'compat',
          'planId': legacy['planId'],
          'approved': [childId],
        },
      });
      expect(denied['isError'], true);
      final executed = await business('project_cleanup_execute', {
        'project': 'compat',
        'planId': legacy['planId'],
        'approved': [record['id']],
      });
      expect(executed['deleted'], [record['id']]);
      expect(bridge.deleteCalls, 1);
      final runtime = bridge as _DockerIdentityBridge;
      final firstName = 'gcm-task-${'d' * 32}';
      final replacementId = '1' * 64;
      runtime.afterDelete = (id) async {
        expect(id, firstTask);
        final replacement = snapshotPayload(id: firstName, status: 'running');
        (replacement['configuration'] as Map)['docker'] = {'Id': replacementId};
        runtime.containers.add(replacement);
        await containers.refresh();
      };
      final directoryResult = await business('project_cleanup_execute', {
        'path': alias.path,
        'planId': directoryPlan['planId'],
        'approved': [firstTask],
      });
      expect(directoryResult['deleted'], [firstTask]);
      expect(
        containers.currentContainers.map((row) => row.dockerId),
        contains(replacementId),
      );
      final recordsHelp = await call('gcm_help', {
        'tool': 'project_cleanup_records',
      });
      final recordsTool =
          (recordsHelp['structuredContent'] as Map)['tool'] as Map;
      expect(recordsTool['annotations']['readOnlyHint'], true);
      final receipts = await business('project_cleanup_records', {
        'path': alias.path,
        'planId': directoryPlan['planId'],
      });
      expect(receipts['records'], [
        allOf(
          containsPair('id', firstTask),
          containsPair('source', 'mcp'),
          containsPair('status', 'deleted'),
        ),
      ]);
      expect(bridge.deleteCalls, 2);
      expect(
        (await registry.retainedContainers(managed.path)).map((row) => row.id),
        [secondTask],
      );
      final imageId = 'sha256:${'8' * 64}';
      expect(
        audit.record(
          source: ImageDeletionSource.automaticHistory,
          project: managed.path,
          reference: 'demo:older',
          imageId: imageId,
          reason: 'verifiedReplacement',
          result: ImageDeletionResult.tagRemoved,
        ),
        ImageDeletionAuditStatus.recorded,
      );
      final imageHelp = await call('gcm_help', {'tool': 'image_delete_audit'});
      expect(
        imageHelp['structuredContent']['tool']['annotations']['readOnlyHint'],
        true,
      );
      final invalidAudit = await call('gcm_call', {
        'tool': 'image_delete_audit',
        'arguments': {'limit': -1},
      });
      expect(invalidAudit['isError'], true);
      final imageReceipts = await business('image_delete_audit', {
        'imageId': imageId,
      });
      final global = await projects.reclamationRecords();
      expect(global.incomplete, false);
      expect(
        global.records,
        containsAll([
          (receipts['records'] as List).single,
          (imageReceipts['entries'] as List).single,
        ]),
      );
      expect(
        bridge.containers.map((row) => (row['configuration'] as Map)['id']),
        ['gcm-task-${'e' * 32}', 'child', 'unrecorded', firstName],
      );
      final previousPlan = await business('project_cleanup_plan', {
        'path': managed.path,
      });
      await managed.rename('$path/moved');
      final missing = await business('project_cleanup_plan', {
        'path': managed.path,
        'mode': 'history',
      });
      expect(missing['directoryStatus'], 'missing');
      expect(
        missing['retained'],
        contains(containsPair('identity', secondTask)),
      );
      await managed.create();

      final refused = await call('gcm_call', {
        'tool': 'project_cleanup_execute',
        'arguments': {
          'path': managed.path,
          'planId': previousPlan['planId'],
          'approved': [secondTask],
        },
      });
      expect(refused['isError'], true);
      final rebuilt = await business('project_cleanup_plan', {
        'path': alias.path,
      });
      expect(rebuilt['candidates'], isEmpty);
      final newId = 'f' * 64;
      final newRow = snapshotPayload(id: 'new-directory-container');
      (newRow['configuration'] as Map)['docker'] = {'Id': newId};
      bridge.containers.add(newRow);
      await registry.registerContainer(alias.path, newId);
      final historical = await business('project_cleanup_plan', {
        'path': alias.path,
        'mode': 'history',
      });
      expect(historical['directoryStatus'], 'identityChanged');
      expect(
        historical['retained'],
        contains(
          allOf(
            containsPair('identity', secondTask),
            containsPair('reason', 'directoryIdentityChanged'),
          ),
        ),
      );
      expect(
        historical['retained'],
        contains(
          allOf(
            containsPair('identity', newId),
            containsPair('reason', 'historyNotProved'),
          ),
        ),
      );
      expect(
        historical['unassociated'],
        contains(containsPair('identity', unknownId)),
      );
      expect(bridge.deleteCalls, 2);
    },
  );

  test('HTTP workspace power approval restores only verified stops and rejects restart replay', () async {
    final path = await workspace.resolveSymbolicLinks();
    var (session, version) = await initialize();
    var requestId = 1;
    Future<Map> call(String name, Map<String, Object?> arguments) async {
      final (status, body, _) = await rpc(
        {
          'jsonrpc': '2.0',
          'id': ++requestId,
          'method': 'tools/call',
          'params': {'name': name, 'arguments': arguments},
        },
        sessionId: session,
        protocolVersion: version,
      );
      expect(status, 200);
      return body!['result'] as Map;
    }

    final help = await call('gcm_help', {'tool': 'project_cleanup_plan'});
    expect(jsonEncode(help), contains('workspaceAction'));
    final selector = {'path': path, 'mode': 'workspace'};
    final denied = await call('gcm_call', {
      'tool': 'project_cleanup_plan',
      'arguments': {...selector, 'workspaceAction': 'pause'},
    });
    expect(denied['isError'], isTrue);
    final resume = await call('gcm_call', {
      'tool': 'project_cleanup_plan',
      'arguments': {
        ...selector,
        'prepareApproval': true,
        'workspaceAction': 'resume',
      },
    });
    expect(resume['isError'], isNot(true), reason: '$resume');
    expect(resume['structuredContent'], containsPair('candidates', isEmpty));
    expect(bridge.startCalls, 0);

    final registry = projects.directoryRegistry;
    final compose = File('$path/compose.yaml');
    await compose.writeAsString('services: {}');
    final drain = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => drain.close(force: true));
    drain.listen((request) async {
      request.response.write(
        jsonEncode({
          'workspaceRelease': {
            'containerId': request.uri.pathSegments.single,
            'exclusive': true,
            'admissionClosed': true,
            'inFlight': 0,
          },
        }),
      );
      await request.response.close();
    });
    bridge.statusResult = const BridgeCommandResult(
      exitCode: 0,
      stdout: '{"ID":"power-fixture"}',
      stderr: '',
    );
    final paused = ['a' * 64, 'b' * 64, 'c' * 64];
    final pausedImage = 'sha256:${'7' * 64}';
    bridge.images.add({'reference': 'fixture:paused', 'digest': pausedImage});
    final stopped = 'd' * 64;
    final failed = 'e' * 64;
    final shared = 'f' * 64;
    final consumer = '1' * 64;
    final unknown = '2' * 64;
    for (final id in [...paused, stopped, failed, shared, consumer, unknown]) {
      final labels = {
        'com.docker.compose.project': id == consumer ? 'other' : 'fixture',
        'com.docker.compose.service': 'app',
        'com.docker.compose.project.working_dir': path,
        'com.docker.compose.project.config_files': compose.path,
        if (id != unknown)
          'io.ghost233.gcm.rollout.url': 'http://127.0.0.1:${drain.port}/$id',
      };
      final row = snapshotPayload(
        id: 'fixture-${id[0]}',
        labels: labels,
        status: id == stopped ? 'stopped' : 'running',
      );
      (row['configuration'] as Map)['docker'] = <String, Object?>{
        'Id': id,
        'ExecIDs': null,
        if (paused.contains(id)) 'Image': pausedImage,
        'State': <String, Object?>{
          'Status': id == stopped ? 'exited' : 'running',
          'Running': id != stopped,
          'StartedAt': '2026-10-20T08:00:05Z',
          if (id == stopped) 'FinishedAt': '2026-10-20T09:00:05Z',
        },
        'HostConfig': {
          'AutoRemove': false,
          if (id == consumer) 'NetworkMode': 'container:$shared',
        },
      };
      bridge.containers.add(row);
      if (id != consumer) {
        await registry.registerContainers(
          path,
          [id],
          composeSources: {
            id: ComposeProjectInput(
              files: [compose.path],
              projectName: 'fixture',
            ),
          },
        );
      }
    }
    bridge.writeFailures['stop:$failed'] = 'permission denied';
    Future<Map> plan(String? action) async {
      final response = await call('gcm_call', {
        'tool': 'project_cleanup_plan',
        'arguments': {
          ...selector,
          'prepareApproval': true,
          'workspaceAction': ?action,
        },
      });
      expect(response['isError'], isNot(true), reason: '$response');
      final data = response['structuredContent'] as Map<String, dynamic>;
      catalogEntryByName('project_cleanup_plan')!.outputSchema.validate(data);
      return data;
    }

    Future<Map> execute(Map plan, List<String> approved) => call('gcm_call', {
      'tool': 'project_cleanup_execute',
      'arguments': {
        'path': path,
        'planId': plan['planId'],
        'approved': approved,
      },
    });
    Iterable<String> ids(Object? items) =>
        (items as List).map((item) => item['id'] as String);
    final oldRelease = await plan(null);
    expect(ids(oldRelease['candidates']), contains(paused.first));
    await registry.setCleanupPolicy(path, longTermRetention: true);
    final pause = await plan('pause');
    expect(
      ids(pause['candidates']),
      unorderedEquals([...paused, failed, unknown]),
      reason: '$pause',
    );
    final unknownCandidate = (pause['candidates'] as List)
        .cast<Map<String, Object?>>()
        .singleWhere((item) => item['id'] == unknown);
    expect(unknownCandidate['dataEffect'], contains('docker stop'));
    expect(ids(pause['retained']), containsAll([stopped, shared]));
    expect((await execute(pause, [shared]))['isError'], isTrue);
    expect(bridge.stopCalls, 0);
    final pauseResult =
        (await execute(pause, [...paused, failed]))['structuredContent']
            as Map<String, dynamic>;
    catalogEntryByName('project_cleanup_execute')!.outputSchema
        .validate(pauseResult);
    expect(
      ids(pauseResult['changed']),
      unorderedEquals(paused),
      reason: '$pauseResult',
    );
    expect(ids(pauseResult['failed']), [failed]);
    expect(bridge.stopCalls, 4);
    final protected = (await projects.readResourceProtection(
      'image',
    ))[(kind: 'image', identity: pausedImage)];
    expect(protected?.group, ResourceProtectionGroup.inUse);
    expect(protected?.reasons, contains('pausedThisRun'));
    await registry.setCleanupPolicy(path, longTermRetention: false);
    final blockedRelease =
        (await execute(oldRelease, [paused.first]))['structuredContent'] as Map;
    expect(blockedRelease['deleted'], isEmpty);
    expect(ids(blockedRelease['skipped']), [paused.first]);
    final release = await plan(null);
    expect(
      release['retained'],
      contains(
        allOf(
          containsPair('id', paused.first),
          containsPair('reason', 'pausedThisRun'),
        ),
      ),
    );

    final restore = await plan('resume');
    expect(ids(restore['candidates']), unorderedEquals(paused));
    final replacement =
        bridge.containers.firstWhere(
              (row) => (row['configuration'] as Map)['id'] == 'fixture-b',
            )['configuration']
            as Map;
    (replacement['docker'] as Map)['Id'] = '9' * 64;
    (replacement['labels'] as Map)['com.docker.compose.project'] =
        'another-project';
    final restored =
        (await execute(restore, paused.take(2).toList()))['structuredContent']
            as Map;
    expect(ids(restored['changed']), [paused.first], reason: '$restored');
    expect(ids(restored['skipped']), [paused[1]]);
    expect(
      (await plan('resume'))['retained'],
      contains(containsPair('id', paused[1])),
    );
    expect(bridge.startCalls, 1);
    expect(bridge.deleteCalls, 0);
    expect(bridge.containers.length, 8);

    final beforeRestart = await plan('resume');
    expect(ids(beforeRestart['candidates']), [paused.last]);
    await server.stop();
    await containers.dispose();
    await startServer();
    (session, version) = await initialize();
    expect((await execute(beforeRestart, [paused.last]))['isError'], isTrue);
    expect((await plan('resume'))['candidates'], isEmpty);
    expect(bridge.startCalls, 1);
    expect(
      bridge.containers.where((row) => row['status'] == 'stopped'),
      hasLength(3),
    );
  });

  test(
    'HTTP deep cleanup discovery and approval stay separate from B',
    () async {
      final (session, version) = await initialize();
      var requestId = 100;
      Future<Map> call(String name, Map<String, Object?> arguments) async {
        final (status, body, _) = await rpc(
          {
            'jsonrpc': '2.0',
            'id': requestId++,
            'method': 'tools/call',
            'params': {'name': name, 'arguments': arguments},
          },
          sessionId: session,
          protocolVersion: version,
        );
        expect(status, 200);
        return body!['result'] as Map;
      }

      final help = await call('gcm_help', {'tool': 'project_cleanup_plan'});
      expect(jsonEncode(help), contains('逐卷二次确认'));
      final response = await call('gcm_call', {
        'tool': 'project_cleanup_plan',
        'arguments': {
          'path': await workspace.resolveSymbolicLinks(),
          'mode': 'deep',
          'prepareApproval': true,
        },
      });
      expect(response['isError'], isNot(true), reason: '$response');
      final plan = response['structuredContent'] as Map;
      catalogEntryByName('project_cleanup_plan')!.outputSchema.validate(plan);
      expect(plan['candidates'], isEmpty);
      expect(plan['planId'], isNull);
      expect(jsonEncode(plan), contains('workspaceReleaseUnverified'));
    },
  );

  test('HTTP deep cleanup verifies Compose creation, one approval, and lost response', () async {
    final runtime = bridge as _DockerIdentityBridge;
    runtime.statusResult = const BridgeCommandResult(
      exitCode: 0,
      stdout: '{"ID":"fixture-daemon"}',
      stderr: '',
    );
    final path = await workspace.resolveSymbolicLinks();
    final file = File('$path/compose.yaml');
    final containerId = 'e' * 64;
    const roles = ['kept', 'selected', 'preexisting'];
    await file.writeAsString(
      [
        'name: fixture',
        'services:',
        '  app:',
        '    image: fixture:latest',
        '    volumes:',
        for (final role in roles) '      - $role:/$role',
        'volumes:',
        for (final role in roles) '  $role: {}',
      ].join('\n'),
    );
    final volumes = <String, Map<String, Object?>>{};
    final deleteAttempts = <String>[];
    void createVolume(String role) {
      final name = 'fixture_$role';
      volumes[name] = {
        'Name': name,
        'CreatedAt': '2026-01-01T00:00:00Z',
        'Mountpoint': '/fixture/$name',
        'Driver': 'local',
        'Scope': 'local',
        'Options': null,
        'Labels': {
          'com.docker.compose.project': 'fixture',
          'com.docker.compose.volume': role,
        },
      };
    }

    createVolume('preexisting');
    final mounts = [
      for (final role in roles)
        {
          'Type': 'volume',
          'Name': 'fixture_$role',
          'Source': '/fixture/fixture_$role',
          'Destination': '/$role',
        },
    ];
    runtime.onComposeCommand = (arguments) async {
      if (arguments.contains('config')) {
        return BridgeCommandResult(
          exitCode: 0,
          stderr: '',
          stdout: jsonEncode({
            'name': 'fixture',
            'services': {
              'app': {
                'image': 'fixture:latest',
                'volumes': [
                  for (final role in roles)
                    {'source': role, 'target': '/$role', 'type': 'volume'},
                ],
              },
            },
            'volumes': {
              for (final role in roles) role: {'name': 'fixture_$role'},
            },
          }),
        );
      }
      expect(arguments, contains('up'));
      createVolume('selected');
      createVolume('kept');
      final labels = {
        'com.docker.compose.project': 'fixture',
        'com.docker.compose.service': 'app',
        'com.docker.compose.project.working_dir': path,
        'com.docker.compose.project.config_files': file.path,
      };
      final row = snapshotPayload(
        id: 'fixture-app-1',
        status: 'stopped',
        ip: null,
        labels: labels,
      );
      (row['configuration'] as Map)['docker'] = {
        'Id': containerId,
        'Mounts': mounts,
        'State': {
          'Status': 'exited',
          'Running': false,
          'ExitCode': 0,
          'FinishedAt': '2026-01-01T00:00:00Z',
        },
        'Config': {'Labels': labels},
        'HostConfig': {'AutoRemove': false},
        'NetworkSettings': {'Networks': <String, Object?>{}},
      };
      runtime.containers.add(row);
      return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
    };
    runtime.onCliCommand = (arguments) async {
      final output = switch (arguments) {
        ['volume', 'ls', '--quiet'] => volumes.keys.join('\n'),
        ['volume', 'inspect', final String name] => jsonEncode([
          volumes[name]!,
        ]),
        ['container', 'ls', '--all', '--quiet', '--no-trunc'] =>
          runtime.containers.isEmpty ? '' : containerId,
        [
          'container',
          'inspect',
          '--format',
          '{"Id":{{json (index . "Id")}},"Mounts":{{json (index . "Mounts")}}}',
          final String id,
        ] =>
          jsonEncode({'Id': id, 'Mounts': mounts}),
        _ => null,
      };
      if (output != null) {
        return BridgeCommandResult(exitCode: 0, stdout: output, stderr: '');
      }
      expect(arguments, ['volume', 'rm', 'fixture_selected']);
      deleteAttempts.add(arguments.last);
      expect(runtime.containers, isEmpty);
      volumes.remove(arguments.last);
      throw const BridgeCallException(
        'fixture lost reply after volume removal',
      );
    };
    var (session, version) = await initialize();
    var requestId = 200;
    Future<Map> invoke(String tool, Map<String, Object?> arguments) async {
      final (status, body, _) = await rpc(
        {
          'jsonrpc': '2.0',
          'id': requestId++,
          'method': 'tools/call',
          'params': {
            'name': 'gcm_call',
            'arguments': {'tool': tool, 'arguments': arguments},
          },
        },
        sessionId: session,
        protocolVersion: version,
      );
      expect(status, 200);
      return body!['result'] as Map;
    }

    Future<Map> data(String tool, Map<String, Object?> arguments) async {
      final result = await invoke(tool, arguments);
      expect(result['isError'], isNot(true), reason: '$result');
      final response = result['structuredContent'] as Map;
      catalogEntryByName(tool)!.outputSchema.validate(response);
      return response;
    }

    Future<Map> plan(String mode) => data('project_cleanup_plan', {
      'path': path,
      'mode': mode,
      'prepareApproval': true,
    });
    Future<Map> approval(
      Object? planId,
      List<Object?> ids, {
      Object? confirmed,
    }) => invoke('project_cleanup_execute', {
      'path': path,
      'planId': planId,
      'approved': ids,
      'confirmedVolume': ?confirmed,
    });

    await data('compose_up', {
      'file': file.path,
      'path': path,
      'projectName': 'fixture',
    });
    expect((await plan('deep'))['candidates'], isEmpty);
    final release = await plan('workspace');
    expect(
      (await approval(release['planId'], ['fixture_selected']))['isError'],
      isTrue,
    );
    expect(
      (await approval(release['planId'], [containerId]))['isError'],
      isNot(true),
    );
    expect(
      volumes.keys,
      unorderedEquals([for (final role in roles) 'fixture_$role']),
    );
    expect(deleteAttempts, isEmpty);

    final deep = await plan('deep');
    expect(
      deep['retained'],
      contains(containsPair('reference', 'fixture_preexisting')),
    );
    final rows = (deep['candidates'] as List).cast<Map>();
    expect(
      rows.map((row) => row['reference']),
      unorderedEquals(['fixture_kept', 'fixture_selected']),
      reason: '$deep',
    );
    final ids = rows.map((row) => row['id']).toList();
    expect((await approval(deep['planId'], ids))['isError'], isTrue);
    expect(deleteAttempts, isEmpty);
    final selected = rows.singleWhere(
      (row) => row['reference'] == 'fixture_selected',
    )['id'];
    expect(rows.singleWhere((row) => row['id'] == selected)['previousMounts'], [
      'fixture-app-1 · /selected',
    ]);
    final other = ids.singleWhere((id) => id != selected);
    expect((await approval(deep['planId'], [selected]))['isError'], isTrue);
    expect(
      (await approval(deep['planId'], [selected], confirmed: other))['isError'],
      isTrue,
    );
    expect(deleteAttempts, isEmpty);
    final response = await approval(deep['planId'], [
      selected,
    ], confirmed: selected);
    expect(response['isError'], isNot(true), reason: '$response');
    final result = response['structuredContent'] as Map;
    expect(result['pending'], [selected]);
    expect(
      (result['volumes'] as List).single['observation']['data'],
      'unknown',
    );
    expect(deleteAttempts, ['fixture_selected']);
    expect(
      volumes.keys,
      unorderedEquals(['fixture_kept', 'fixture_preexisting']),
    );

    await server.stop();
    await containers.dispose();
    await startServer();
    (session, version) = await initialize();
    expect(
      (await approval(deep['planId'], [
        selected,
      ], confirmed: selected))['isError'],
      isTrue,
    );
    final records = await data('project_cleanup_records', {
      'path': path,
      'planId': deep['planId'],
    });
    final receipt = (records['records'] as List).single as Map;
    expect(receipt['status'], 'pending');
    expect(receipt['volumeResult'], containsPair('volume', 'absent'));
    expect(receipt['volumeResult'], containsPair('data', 'unknown'));
    final checked = await data('project_cleanup_recheck', {
      'path': path,
      'planId': deep['planId'],
    });
    expect((checked['records'] as List).single['reconciliation'], 'settled');
    expect(deleteAttempts, ['fixture_selected']);
  });

  test(
    'HTTP workspace approval executes only the approved Compose container',
    () async {
      bridge.statusResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: '{"ID":"fixture-daemon"}',
        stderr: '',
      );
      final path = await workspace.resolveSymbolicLinks();
      final source = File('$path/compose.yaml');
      await source.writeAsString('services: {}\n');
      final registry = projects.directoryRegistry;
      final ids = ['a' * 64, 'b' * 64];
      for (final id in ids) {
        final name = 'fixture-${id.substring(0, 1)}-1';
        final labels = {
          'com.docker.compose.project': 'fixture',
          'com.docker.compose.service': 'app',
          'com.docker.compose.project.working_dir': path,
          'com.docker.compose.project.config_files': source.path,
        };
        final row = snapshotPayload(
          id: name,
          status: 'stopped',
          ip: null,
          labels: labels,
        );
        (row['configuration'] as Map<String, Object?>)['docker'] = {
          'Id': id,
          'State': {
            'Status': 'exited',
            'Running': false,
            'FinishedAt': '2026-01-01T00:00:00Z',
          },
          'Config': {'Labels': labels},
          'HostConfig': {'AutoRemove': false},
          'NetworkSettings': {'Networks': <String, Object?>{}},
        };
        bridge.containers.add(row);
        await registry.registerContainers(
          path,
          [id],
          composeSources: {
            id: ComposeProjectInput(
              files: [source.path],
              projectName: 'fixture',
            ),
          },
        );
      }
      final (session, version) = await initialize();
      var requestId = 1;
      Future<Map> invoke(String tool, Map<String, Object?> arguments) async {
        final (status, body, _) = await rpc(
          {
            'jsonrpc': '2.0',
            'id': ++requestId,
            'method': 'tools/call',
            'params': {
              'name': 'gcm_call',
              'arguments': {'tool': tool, 'arguments': arguments},
            },
          },
          sessionId: session,
          protocolVersion: version,
        );
        expect(status, 200);
        return body!['result'] as Map;
      }

      final response = await invoke('project_cleanup_plan', {
        'path': path,
        'mode': 'workspace',
        'prepareApproval': true,
      });
      expect(response['isError'], isNot(true), reason: '$response');
      final plan = response['structuredContent'] as Map;
      catalogEntryByName('project_cleanup_plan')!.outputSchema.validate(plan);
      expect(
        (plan['candidates'] as List).map((row) => row['id']),
        containsAll(ids),
      );
      final denied = await invoke('project_cleanup_execute', {
        'path': path,
        'planId': plan['planId'],
        'approved': ['c' * 64],
      });
      expect(denied['isError'], true);
      final result = await invoke('project_cleanup_execute', {
        'path': path,
        'planId': plan['planId'],
        'approved': [ids.first],
      });
      expect(result['isError'], isNot(true), reason: '$result');
      expect(
        (result['structuredContent'] as Map)['deleted'],
        contains(ids.first),
      );
      expect(bridge.containers.length, 1);
    },
  );

  test(
    'retained container delete acceptance does not prove disappearance',
    () async {
      final path = await workspace.resolveSymbolicLinks();
      final registry = projects.directoryRegistry;
      final id = 'a' * 64;
      final name = 'gcm-task-${'a' * 32}';
      final row = snapshotPayload(
        id: name,
        status: 'stopped',
        labels: {composeTaskLabel: name},
      );
      const exit = '2026-10-20T09:00:00Z';
      (row['configuration'] as Map)['docker'] = {
        'Id': id,
        'State': {'Status': 'exited', 'Running': false, 'FinishedAt': exit},
      };
      bridge.containers.add(row);
      await registry.registerRetainedContainer(path, id, name);
      await registry.updateRetainedContainer(
        path,
        id,
        (row, _) async =>
            RetainedContainer(id: row.id, name: row.name, collectedExit: exit),
      );
      Future<void> completeIntent(String operation, String containerId) async {
        for (final phase in [
          CreationPhase.created,
          CreationPhase.registered,
          CreationPhase.completed,
        ]) {
          await registry.advanceIntent(
            operation,
            phase,
            containerId: containerId,
          );
        }
      }

      await registry.createIntent(
        operationId: 'completed-fixture',
        directory: path,
        businessName: 'completed-fixture',
        runtimeName: 'completed-fixture',
      );
      await completeIntent('completed-fixture', 'b' * 64);
      final stalePlan = await projects.planProjectCleanup(path: path);
      expect((stalePlan['candidates'] as List).single['id'], id);
      await registry.createIntent(
        operationId: 'pending-fixture',
        directory: path,
        businessName: 'pending-fixture',
        runtimeName: 'pending-fixture',
      );
      final blocked = await projects.executeProjectCleanup(
        path: path,
        planId: stalePlan['planId'] as String,
        approved: [id],
      );
      expect(blocked['skipped'], [containsPair('reason', 'operationPending')]);
      expect(
        (await projects.planProjectCleanup(path: path))['candidates'],
        isEmpty,
      );
      await completeIntent('pending-fixture', 'c' * 64);
      final plan = await projects.planProjectCleanup(path: path);
      final planId = plan['planId'] as String;
      final runtime = bridge as _DockerIdentityBridge;
      runtime.keepAfterDelete = true;
      final (session, version) = await initialize();
      var requestId = 40;
      Future<Map> call(
        String tool,
        Map arguments, {
        bool denied = false,
      }) async {
        final (status, body, _) = await rpc(
          {
            'jsonrpc': '2.0',
            'id': requestId++,
            'method': 'tools/call',
            'params': {
              'name': 'gcm_call',
              'arguments': {'tool': tool, 'arguments': arguments},
            },
          },
          sessionId: session,
          protocolVersion: version,
        );
        expect(status, 200);
        final result = body!['result'] as Map;
        expect(result['isError'] == true, denied, reason: '$result');
        return result['structuredContent'] as Map;
      }

      Future<Map> execute(List<String> approved, {bool denied = false}) => call(
        'project_cleanup_execute',
        {'path': path, 'planId': planId, 'approved': approved},
        denied: denied,
      );
      for (final invalid in <List<String>>[
        [],
        [id, id],
        ['b' * 64],
      ]) {
        await execute(invalid, denied: true);
      }
      expect(runtime.deleteCalls, 0);
      expect(
        await projects.retainedCleanupRecords(path, planId: planId),
        isEmpty,
      );
      final restarted = ProjectService(
        cli: BridgeProjectCli(runtime),
        containerService: containers,
        imageService: ImageService(bridge: runtime),
        resourceDirectory: '${workspace.path}/resources',
        directoryRegistry: DirectoryRegistry(registry.storage),
      );
      final competingPlan = await restarted.planProjectCleanup(path: path);
      final submitted = Completer<void>();
      final release = Completer<void>();
      runtime.afterDelete = (_) async {
        submitted.complete();
        await release.future;
        runtime.unavailableInspect = true;
      };
      final initial = execute([id]);
      await submitted.future.timeout(const Duration(seconds: 3));
      expect(
        (await restarted.retainedCleanupRecords(
          path,
          planId: planId,
        )).single.outcome.status,
        RetainedCleanupStatus.submitted,
      );
      final competing = restarted.executeProjectCleanup(
        path: path,
        planId: competingPlan['planId'] as String,
        approved: [id],
      );
      release.complete();
      final result = await initial;
      expect(result['deleted'], isEmpty);
      expect(result['pending'], [id]);
      expect((await competing)['skipped'], [
        containsPair('reason', 'deletePending'),
      ]);
      runtime.unavailableInspect = false;
      await execute([id], denied: true);
      expect((await registry.retainedContainers(path)).single.id, id);
      expect((await containers.inspect(id)).dockerId, id);
      final next = await restarted.planProjectCleanup(path: path);
      expect(next['candidates'], isEmpty);
      expect(next['retained'], [containsPair('reason', 'deletePending')]);
      final before = await registry.storage.readAsString();
      Future<Map> records({int offset = 0}) => call('project_cleanup_records', {
        'path': path,
        'planId': planId,
        'limit': 1,
        'offset': offset,
      });
      final page = await records();
      catalogEntryByName('project_cleanup_records')!.outputSchema
          .validate(page);
      expect(page['records'], [
        allOf(
          containsPair('status', 'pending'),
          containsPair('reason', 'readbackUnavailable'),
          containsPair('observation', 'present'),
        ),
      ]);
      expect((await records(offset: 1))['records'], isEmpty);
      runtime.unavailableInspect = true;
      expect((await records())['records'], [
        containsPair('observation', 'unavailable'),
      ]);
      runtime.unavailableInspect = false;
      runtime.containers.clear();
      expect((await records())['records'], [
        containsPair('observation', 'absent'),
      ]);
      expect(await registry.storage.readAsString(), before);
      expect(runtime.deleteCalls, 1);
    },
  );

  test(
    'recheck limits fresh approval to failures from the original plan',
    () async {
      final managed = await Directory('${workspace.path}/managed').create();
      final path = await managed.resolveSymbolicLinks();
      final registry = projects.directoryRegistry;
      final runtime = bridge as _DockerIdentityBridge;
      const exit = '2026-10-20T09:00:00Z';
      final failures = {'b' * 64, 'c' * 64, '7' * 64};
      final dependedOn = 'c' * 64;
      final unapproved = '7' * 64;
      final deleted = 'a' * 64;
      final pending = 'd' * 64;
      Future<void> register(String id, {bool keep = false}) async {
        final name = 'gcm-task-${id.substring(0, 32)}';
        final row = snapshotPayload(
          id: name,
          status: 'stopped',
          labels: {composeTaskLabel: name},
        );
        (row['configuration'] as Map)['docker'] = {
          'Id': id,
          'State': {'Status': 'exited', 'Running': false, 'FinishedAt': exit},
        };
        runtime.containers.add(row);
        await registry.registerRetainedContainer(path, id, name);
        await registry.updateRetainedContainer(
          path,
          id,
          (row, _) async => RetainedContainer(
            id: id,
            name: name,
            collectedExit: exit,
            keep: keep,
          ),
        );
      }

      for (final id in [deleted, ...failures, pending]) {
        await register(id);
      }
      runtime.deniedDeletes.addAll(failures);
      runtime.pendingDeletes.add(pending);
      final original = await projects.planProjectCleanup(path: path);
      final originalId = original['planId'] as String;
      final first = await projects.executeProjectCleanup(
        path: path,
        planId: originalId,
        approved: [deleted, ...failures, pending],
      );
      expect(first['deleted'], [deleted]);
      expect(first['pending'], [pending]);
      expect(
        (first['failed'] as List).map((item) => item['id']),
        unorderedEquals(failures),
      );
      final extra = 'e' * 64;
      final kept = 'f' * 64;
      await register(extra);
      await register(kept, keep: true);
      final restarted = ProjectService(
        cli: BridgeProjectCli(runtime),
        containerService: containers,
        imageService: ImageService(bridge: runtime),
        resourceDirectory: '${workspace.path}/resources',
        directoryRegistry: DirectoryRegistry(registry.storage),
      );
      await server.stop();
      server = GcmMcpServer(
        systemService: SystemService(bridge: runtime),
        containerService: containers,
        projectService: restarted,
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      final (session, version) = await initialize();
      var sequence = 50;
      Future<Map<String, dynamic>> call(
        String tool,
        Map<String, Object?> arguments,
      ) async {
        final (status, body, _) = await rpc(
          {
            'jsonrpc': '2.0',
            'id': sequence++,
            'method': 'tools/call',
            'params': {'name': tool, 'arguments': arguments},
          },
          sessionId: session,
          protocolVersion: version,
        );
        expect(status, 200);
        return (body!['result'] as Map).cast<String, dynamic>();
      }

      Future<Map<String, dynamic>> business(
        String tool,
        Map<String, Object?> args, {
        bool denied = false,
      }) async {
        final result = await call('gcm_call', {
          'tool': tool,
          'arguments': args,
        });
        expect(result['isError'] == true, denied, reason: '$result');
        return (result['structuredContent'] as Map).cast<String, dynamic>();
      }

      final discovered = await call('gcm_help', {
        'tool': 'project_cleanup_recheck',
      });
      expect(discovered['isError'], isNot(true), reason: '$discovered');
      await business('project_cleanup_recheck', {
        'path': workspace.path,
        'planId': originalId,
      }, denied: true);
      final before = await registry.storage.readAsString();
      Future<Map<String, dynamic>> recheck() => business(
        'project_cleanup_recheck',
        {'path': path, 'planId': originalId},
      );
      final check = await recheck();
      catalogEntryByName('project_cleanup_recheck')!.outputSchema
          .validate(check);
      expect(
        (check['candidates'] as List).map((row) => row['id']),
        unorderedEquals(failures),
      );
      expect(check['records'], [
        allOf(
          containsPair('id', pending),
          containsPair('progress', 'accepted'),
        ),
      ]);
      final pendingName = 'gcm-task-${pending.substring(0, 32)}';
      final pendingRow = runtime.containers.singleWhere(
        (row) => (row['configuration'] as Map)['id'] == pendingName,
      );
      final docker = (pendingRow['configuration'] as Map)['docker'] as Map;
      (docker['State'] as Map)['Status'] = 'removing';
      expect((await recheck())['records'], [
        containsPair('progress', 'deleting'),
      ]);
      runtime.unavailableInspect = true;
      expect(
        (await recheck())['records'],
        contains(
          allOf(
            containsPair('id', pending),
            containsPair('progress', 'unavailable'),
          ),
        ),
      );
      runtime.unavailableInspect = false;
      expect(await registry.storage.readAsString(), before);
      expect(runtime.deleteCalls, 5);
      Future<Map<String, dynamic>> execute(
        String plan,
        List<String> ids, {
        bool denied = false,
      }) => business('project_cleanup_execute', {
        'path': path,
        'planId': plan,
        'approved': ids,
      }, denied: denied);
      await execute(originalId, [failures.first], denied: true);
      final approval = check['planId'] as String;
      for (final id in [deleted, pending, extra, kept]) {
        await execute(approval, [id], denied: true);
      }
      runtime.deniedDeletes.clear();
      await registry.updateRetainedContainer(
        path,
        kept,
        (row, _) async => RetainedContainer(
          id: row.id,
          name: row.name,
          keep: true,
          dependsOn: [dependedOn],
        ),
      );
      final retried = await execute(approval, [failures.first, dependedOn]);
      expect(retried['deleted'], [failures.first]);
      expect(retried['skipped'], [containsPair('reason', 'dependency')]);
      expect(runtime.deleteCalls, 6);
      final replacementId = '0' * 64;
      docker['Id'] = replacementId;
      await registry.registerRetainedContainer(
        path,
        replacementId,
        pendingName,
      );
      final originalDirectory = await managed.rename(
        '${workspace.path}/temporarily-moved',
      );
      await managed.create();
      final deferred = await recheck();
      expect(deferred['candidates'], isEmpty);
      expect(
        deferred['records'],
        contains(
          allOf(
            containsPair('id', pending),
            containsPair('observation', 'absent'),
            containsPair('status', 'pending'),
            containsPair('reconciliation', 'deferred'),
          ),
        ),
      );
      expect(
        (await registry.retainedCleanupRecords(path))
            .singleWhere((row) => row.id == pending)
            .outcome
            .status,
        RetainedCleanupStatus.pending,
      );
      await managed.delete();
      await originalDirectory.rename(managed.path);
      final finished = await recheck();
      expect((finished['candidates'] as List).single['id'], unapproved);
      expect(finished['records'], [
        allOf(
          containsPair('observation', 'absent'),
          containsPair('reconciliation', 'settled'),
        ),
      ]);
      expect(
        (await DirectoryRegistry(registry.storage).retainedCleanupRecords(path))
            .singleWhere((row) => row.id == pending)
            .outcome
            .status,
        RetainedCleanupStatus.alreadyAbsent,
      );
      expect(
        (await DirectoryRegistry(registry.storage).retainedContainers(path))
            .map((row) => row.id),
        isNot(contains(pending)),
      );
      expect(
        (await registry.retainedContainers(path)).map((row) => row.id),
        contains(replacementId),
      );
      expect((await containers.inspect(pendingName)).dockerId, replacementId);
      final preview = await business('project_cleanup_plan', {'path': path});
      expect(preview['retained'], isNot(contains(containsPair('id', pending))));
      await managed.rename('${workspace.path}/moved');
      final missing = await recheck();
      expect(missing['candidates'], isEmpty);
      expect(missing['records'], [containsPair('progress', 'drifted')]);
      await managed.create();
      final rebuilt = await recheck();
      expect(rebuilt['candidates'], isEmpty);
      expect(rebuilt['records'], [
        containsPair('reason', 'directoryIdentityChanged'),
      ]);
      await execute(finished['planId'] as String, [unapproved], denied: true);
      expect(runtime.deleteCalls, 6);
    },
  );

  test(
    'reads old image protection through HTTP MCP after the tag moves',
    () async {
      final directory = await workspace.resolveSymbolicLinks();
      final registry = DirectoryRegistry(File('$directory/registry'));
      final child = await Directory('$directory/child').create();
      final alias = await Link('$directory/alias').create(directory);
      await registry.registerKubernetesNamespace(
        directory,
        'fixture',
        'work-uid',
      );
      await registry.registerKubernetesNamespace(
        child.path,
        'fixture',
        'child-uid',
      );
      await registry.registerKubernetesPublicNamespace(
        'fixture',
        'public-uid',
        'shared',
        verify: () async {},
      );
      final before = await registry.storage.readAsString();
      bridge.images.clear();
      bridge.images.addAll([
        {
          'reference': kube.oldId,
          'digest': kube.oldId,
          'repoDigests': [kube.oldManifest],
        },
        {'reference': 'fixture:latest', 'digest': kube.newId},
        {'reference': 'short-id:latest', 'digest': 'abcdefabcdef'},
      ]);
      final (sessionId, protocolVersion) = await initialize();
      Future<Map> call(String name, Map<String, Object?> args) async {
        final (status, body, _) = await rpc(
          {
            'jsonrpc': '2.0',
            'id': 100,
            'method': 'tools/call',
            'params': {'name': name, 'arguments': args},
          },
          sessionId: sessionId,
          protocolVersion: protocolVersion,
        );
        expect(status, 200);
        return body!['result'] as Map;
      }

      final help = await call('gcm_help', {'tool': 'project_cleanup_plan'});
      expect(help['isError'], isNot(true));
      Future<Map> preview([String? path]) async {
        final result = await call('gcm_call', {
          'tool': 'project_cleanup_plan',
          'arguments': {'path': path ?? directory, 'mode': 'history'},
        });
        expect(result['isError'], isNot(true));
        final report = result['structuredContent'] as Map;
        expect(report['executable'], false);
        expect(report['candidates'], isEmpty);
        return report;
      }

      Map oldImage(Map report) => [
        ...report['retained'] as List,
        ...report['unassociated'] as List,
      ].cast<Map>().singleWhere((row) => row['identity'] == kube.oldId);
      final parentReport = await preview(alias.path);
      expect(parentReport['path'], directory);
      Map namespaceRow(Map report, String uid) => (report['retained'] as List)
          .cast<Map>()
          .singleWhere((row) => row['identity'] == uid);
      expect(
        namespaceRow(parentReport, 'work-uid')['reason'],
        'namespaceProtected',
      );
      expect(
        namespaceRow(parentReport, 'child-uid')['reason'],
        'otherDirectory',
      );
      expect(
        namespaceRow(parentReport, 'public-uid')['reason'],
        'publicNamespace',
      );
      final childReport = await preview(child.path);
      expect(
        namespaceRow(childReport, 'child-uid')['reason'],
        'namespaceProtected',
      );
      expect(namespaceRow(childReport, 'work-uid')['reason'], 'otherDirectory');
      final initial = oldImage(parentReport);
      expect(initial['reasons'], contains('kubernetesPodImageId'));
      expect(initial['references'], contains('work/Pod/old-pod'));
      final short = (parentReport['unassociated'] as List)
          .cast<Map>()
          .singleWhere((row) => row['reference'] == 'short-id:latest');
      expect(short['reasons'], contains('identityUnknown'));
      expect(short.containsKey('identity'), isFalse);
      kube.podImageId = kube.oldManifest.split('@').last;
      final bareManifest = oldImage(await preview());
      expect(bareManifest['reasons'], contains('kubernetesPodImageId'));
      kube.podImageId = 'sha256:${'f' * 64}';
      final unmapped = oldImage(await preview());
      expect(
        unmapped['reasons'],
        contains('kubernetesImageIdentityUnverified'),
      );
      expect(unmapped['references'], contains('work/Pod/old-pod'));
      kube.oldPod = false;
      final rollback = oldImage(await preview());
      expect(rollback['reasons'], contains('kubernetesRollbackImage'));
      expect(rollback['reasons'], isNot(contains('kubernetesPodImageId')));
      expect(rollback['references'], contains('shared/ReplicaSet/previous'));
      final denial = await call('gcm_call', {
        'tool': 'project_cleanup_execute',
        'arguments': {
          'path': directory,
          'planId': 'fixture-preview-cannot-authorize',
          'approved': [kube.oldId],
        },
      });
      expect(denial['isError'], isTrue);
      kube.interruptReplicaSetInventory = true;
      final partial = oldImage(await preview());
      expect(
        partial['reasons'],
        containsAll([
          'kubernetesRollbackImage',
          'kubernetesImageInventoryIncomplete',
        ]),
      );
      kube.interruptReplicaSetInventory = false;
      kube.rollback = false;
      kube.neverTemplate = true;
      final cached = oldImage(await preview());
      expect(cached['reasons'], contains('kubernetesImageIdentityUnverified'));
      expect(cached['references'], contains('shared/Deployment/app'));
      kube.neverTemplate = false;
      final released = oldImage(await preview());
      expect(released['reasons'], isNot(contains('kubernetesRollbackImage')));
      expect(released['references'], isEmpty);
      kube.targetUnavailable = true;
      final disconnected = oldImage(await preview());
      expect(
        disconnected['reasons'],
        contains('kubernetesImageInventoryIncomplete'),
      );
      expect(bridge.deletedImages, isEmpty);
      expect(await registry.storage.readAsString(), before);
    },
  );

  test('system_status 返回结构化结果（两级错误模型成功路径）', () async {
    final (sessionId, protocolVersion) = await initialize();
    final (status, body, _) = await rpc(
      <String, dynamic>{
        'jsonrpc': '2.0',
        'id': 3,
        'method': 'tools/call',
        'params': <String, dynamic>{
          'name': 'gcm_call',
          'arguments': <String, dynamic>{
            'tool': 'system_status',
            'arguments': <String, dynamic>{},
          },
        },
      },
      sessionId: sessionId,
      protocolVersion: protocolVersion,
    );
    expect(status, 200);
    final result = body!['result'] as Map<String, dynamic>;
    expect(result['isError'], isNot(true));
    final structured = result['structuredContent'] as Map<String, dynamic>;
    expect(structured['level'], 'ready');
    expect(structured['ready'], isTrue);
    expect(structured['versionSupported'], isTrue);
    expect(structured['cliVersion'], '29.8.2');
    expect((structured['resources'] as Map)['images'], 3);
    // 成功路径 content 是人工一行摘要，不是整串 JSON。
    final summary = (result['content'] as List).single['text'] as String;
    expect(summary, contains('运行时级别 ready'));
    expect(summary, isNot(startsWith('{')));
  });

  test('Docker lifecycle HTTP contract 1', () async {
    final (sessionId, protocolVersion) = await initialize();
    final (_, body, _) = await rpc(
      {
        'jsonrpc': '2.0',
        'id': 8,
        'method': 'tools/call',
        'params': {
          'name': 'gcm_call',
          'arguments': {'tool': 'system_stop', 'arguments': {}},
        },
      },
      sessionId: sessionId,
      protocolVersion: protocolVersion,
    );
    final result = body!['result'] as Map;
    expect(result['isError'], isTrue);
    expect(
      (result['structuredContent'] as Map)['error']['code'],
      'INVALID_ARGUMENT',
    );
    expect(
      bridge.calls.where(
        (c) => c.startsWith('systemStart') || c.startsWith('systemStop'),
      ),
      isEmpty,
    );
  });
  test('Docker lifecycle HTTP contract 2', () async {
    final (sessionId, protocolVersion) = await initialize();
    final (_, body, _) = await rpc(
      {
        'jsonrpc': '2.0',
        'id': 8,
        'method': 'tools/call',
        'params': {
          'name': 'gcm_call',
          'arguments': {'tool': 'system_stop', 'arguments': {}},
        },
      },
      sessionId: sessionId,
      protocolVersion: protocolVersion,
    );
    final result = body!['result'] as Map;
    expect(result['isError'], isTrue);
    expect(
      (result['structuredContent'] as Map)['error']['code'],
      'INVALID_ARGUMENT',
    );
    expect(
      bridge.calls.where(
        (c) => c.startsWith('systemStart') || c.startsWith('systemStop'),
      ),
      isEmpty,
    );
  });
  test('Docker lifecycle HTTP contract 3', () async {
    final (sessionId, protocolVersion) = await initialize();
    final (_, body, _) = await rpc(
      {
        'jsonrpc': '2.0',
        'id': 8,
        'method': 'tools/call',
        'params': {
          'name': 'gcm_call',
          'arguments': {'tool': 'system_start', 'arguments': {}},
        },
      },
      sessionId: sessionId,
      protocolVersion: protocolVersion,
    );
    final result = body!['result'] as Map;
    expect(result['isError'], isNot(true));
    expect((result['structuredContent'] as Map)['ready'], isTrue);
    expect(
      bridge.calls.where(
        (c) => c.startsWith('systemStart') || c.startsWith('systemStop'),
      ),
      isEmpty,
    );
  });
  test('Docker lifecycle HTTP contract 4', () async {
    final (sessionId, protocolVersion) = await initialize();
    final (_, body, _) = await rpc(
      {
        'jsonrpc': '2.0',
        'id': 8,
        'method': 'tools/call',
        'params': {
          'name': 'gcm_call',
          'arguments': {
            'tool': 'system_start',
            'arguments': {'appRoot': '/host'},
          },
        },
      },
      sessionId: sessionId,
      protocolVersion: protocolVersion,
    );
    final result = body!['result'] as Map;
    expect(result['isError'], isTrue);
    expect(
      (result['structuredContent'] as Map)['error']['code'],
      'INVALID_ARGUMENT',
    );
    expect(
      bridge.calls.where(
        (c) => c.startsWith('systemStart') || c.startsWith('systemStop'),
      ),
      isEmpty,
    );
  });
  test('Docker lifecycle HTTP contract 5', () async {
    bridge.statusResult = const BridgeCommandResult(
      exitCode: 1,
      stdout: '',
      stderr: 'Cannot connect',
    );
    final (sessionId, protocolVersion) = await initialize();
    final (_, body, _) = await rpc(
      {
        'jsonrpc': '2.0',
        'id': 8,
        'method': 'tools/call',
        'params': {
          'name': 'gcm_call',
          'arguments': {'tool': 'system_start', 'arguments': {}},
        },
      },
      sessionId: sessionId,
      protocolVersion: protocolVersion,
    );
    final result = body!['result'] as Map;
    expect(result['isError'], isTrue);
    expect(
      (result['structuredContent'] as Map)['error']['code'],
      'RUNTIME_UNAVAILABLE',
    );
    expect(
      bridge.calls.where(
        (c) => c.startsWith('systemStart') || c.startsWith('systemStop'),
      ),
      isEmpty,
    );
  });
}

class _KubernetesImageFixture implements KubernetesReadSession {
  KubernetesTestRun? startupJob;
  final startupReads = <String>[];
  final oldId = 'sha256:${'a' * 64}';
  final newId = 'sha256:${'b' * 64}';
  final oldManifest = 'docker.io/library/fixture@sha256:${'c' * 64}';
  bool oldPod = true;
  bool rollback = true;
  bool interruptReplicaSetInventory = false;
  bool targetUnavailable = false;
  bool neverTemplate = false;
  String? podImageId;

  @override
  final target = KubernetesTarget(
    id: 'fixture',
    context: 'fixture',
    server: Uri.parse('http://127.0.0.1'),
  );

  @override
  Future<Map<String, dynamic>> get(String path) async {
    final uri = Uri.parse(path);
    final api = uri.path;
    if (startupJob case final run?) {
      startupReads.add(api);
      if (api == '/apis/batch/v1/namespaces/work/jobs/${run.jobName}') {
        return {
          'metadata': {
            'namespace': 'work',
            'name': run.jobName,
            'uid': 'fixture-job',
            'labels': {KubernetesTestRun.label: run.id},
          },
        };
      }
    }
    if (uri.queryParameters['continue'] == 'next') {
      throw const GcmException(
        GcmErrorCode.runtimeUnavailable,
        'Fixture page interrupted',
      );
    }
    Map<String, dynamic> namespace(String name, String uid) => {
      'metadata': {'name': name, 'uid': uid},
      'status': {'phase': 'Active'},
    };
    Map<String, dynamic> pods(String image, {bool never = false}) => {
      'containers': [
        {'name': 'main', 'image': image, if (never) 'imagePullPolicy': 'Never'},
      ],
    };
    Map<String, dynamic> deployment() => {
      'metadata': {'namespace': 'shared', 'name': 'app', 'uid': 'deployment'},
      'spec': {
        if (neverTemplate) 'replicas': 0,
        'template': {'spec': pods('fixture:latest', never: neverTemplate)},
      },
    };
    final items = switch (api) {
      '/api/v1/namespaces' => [
        namespace('work', 'work-uid'),
        namespace('shared', 'public-uid'),
        namespace('child', 'child-uid'),
      ],
      '/apis/apps/v1/deployments' => [deployment()],
      '/apis/apps/v1/replicasets' when rollback => [
        {
          'metadata': {
            'namespace': 'shared',
            'name': 'previous',
            'uid': 'rs-old',
            'ownerReferences': [
              {
                'kind': 'Deployment',
                'apiVersion': 'apps/v1',
                'name': 'app',
                'uid': 'deployment',
                'controller': true,
              },
            ],
          },
          'spec': {
            'replicas': 0,
            'template': {'spec': pods(oldManifest)},
          },
        },
      ],
      '/api/v1/pods' when oldPod => [
        {
          'metadata': {
            'namespace': 'work',
            'name': 'old-pod',
            'uid': 'old-pod',
          },
          'spec': pods('fixture:latest'),
          'status': {
            'containerStatuses': [
              {
                'name': 'main',
                'imageID': 'containerd://${podImageId ?? oldId}',
              },
            ],
          },
        },
      ],
      _ => <Map<String, dynamic>>[],
    };
    if (api == '/api/v1/namespaces/work') return namespace('work', 'work-uid');
    if (api == '/api/v1/namespaces/child') {
      return namespace('child', 'child-uid');
    }
    return {
      'metadata': {
        'continue':
            api == '/apis/apps/v1/replicasets' && interruptReplicaSetInventory
            ? 'next'
            : '',
      },
      'items': items,
    };
  }

  @override
  void close() {}
}

class _DockerIdentityBridge extends FakeContainerBridge {
  @override
  Future<bool> containerStop(String id, {int timeoutSeconds = 5}) async {
    final result = await super.containerStop(
      id,
      timeoutSeconds: timeoutSeconds,
    );
    final state = _powerState(id);
    if (state != null) {
      state.addAll({
        'Status': 'exited',
        'Running': false,
        'ExitCode': 0,
        'FinishedAt': '2026-10-20T10:00:00Z',
      });
    }
    return result;
  }

  @override
  Future<void> containerStart(String id) async {
    await super.containerStart(id);
    _powerState(id)?.addAll({
      'Status': 'running',
      'Running': true,
      'StartedAt': '2026-10-20T10:01:00Z',
    });
  }

  Map<String, Object?>? _powerState(String id) {
    for (final row in containers) {
      final raw = (row['configuration'] as Map)['docker'];
      if (raw is Map && raw['Id'] == id && raw.containsKey('ExecIDs')) {
        return (raw['State'] as Map).cast<String, Object?>();
      }
    }
    return null;
  }

  void Function()? onComposeUp;
  Future<BridgeCommandResult> Function(List<String>)? onComposeCommand;
  Future<BridgeCommandResult> Function(List<String>)? onCliCommand;

  @override
  Future<BridgeCommandResult> cliRun(
    List<String> arguments, {
    Duration? timeout,
  }) =>
      onCliCommand?.call(arguments) ??
      super.cliRun(arguments, timeout: timeout);

  @override
  Future<BridgeCommandResult> composeRun(
    List<String> arguments, {
    Duration? timeout,
  }) async {
    if (onComposeCommand case final command?) return command(arguments);
    if (onComposeUp != null) {
      if (arguments.contains('config')) {
        return const BridgeCommandResult(
          exitCode: 0,
          stdout: '{"name":"demo","services":{"api":{"image":"demo:latest"}}}',
          stderr: '',
        );
      }
      if (arguments.contains('up')) onComposeUp?.call();
    }
    return super.composeRun(arguments, timeout: timeout);
  }

  bool keepAfterDelete = false;
  bool unavailableInspect = false;
  final deniedDeletes = <String>{};
  final pendingDeletes = <String>{};
  Future<void> Function(String)? afterDelete;
  Future<void> Function(String)? afterImageDelete;
  void Function(String)? onImageInspect;

  @override
  Future<Map<String, Object?>> imageInspect(String reference) {
    onImageInspect?.call(reference);
    return super.imageInspect(reference);
  }

  @override
  Future<void> imageDelete(String reference) async {
    await super.imageDelete(reference);
    if (reference.startsWith('sha256:')) {
      images.removeWhere((image) => image['digest'] == reference);
      imageInspectResponses.removeWhere(
        (_, image) => image['digest'] == reference,
      );
    } else {
      imageInspectResponses.remove(reference);
    }
    await afterImageDelete?.call(reference);
  }

  String _nativeName(String id) {
    for (final row in containers) {
      final config = row['configuration'] as Map;
      final docker = config['docker'];
      if (docker is Map && docker['Id'] == id) return config['id'] as String;
    }
    return id;
  }

  @override
  Future<Map<String, Object?>> containerInspect(String id) async {
    if (unavailableInspect) {
      throw const BridgeCallException('fixture runtime unavailable');
    }
    return super.containerInspect(_nativeName(id));
  }

  @override
  Future<void> containerDelete(String id, {bool force = false}) async {
    if (deniedDeletes.contains(id)) {
      deleteCalls++;
      throw const BridgeCallException('permission denied');
    }
    if (keepAfterDelete || pendingDeletes.contains(id)) {
      deleteCalls++;
    } else {
      await super.containerDelete(_nativeName(id), force: force);
    }
    await afterDelete?.call(id);
  }
}

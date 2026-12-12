import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/docker_container_bridge.dart';
import 'package:ghost_container_manager/bridge/project_cli_adapter.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/image_deletion_audit.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/local_kubernetes.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

void main() {
  final env = Platform.environment;
  final configPath = env['GCM108_LIVE_FIXTURE'];
  final approved =
      env['GCM108_LIVE_WRITE_APPROVAL'] ==
      'isolated-preview-rollout-10-plus-100';
  test(
    'real T10 fixed Preview: 10 interruption rounds and 100 effective replacements',
    () async {
      final config = _object(
        jsonDecode(await File(configPath!).readAsString()),
      );
      final namespace = config['namespace'] as String;
      final namespaceUid = config['namespaceUid'] as String;
      final targetId = config['targetId'] as String;
      final context = config['context'] as String;
      final prefix = config['imagePrefix'] as String;
      final dockerContext = config['dockerContext'] as String;
      final deploymentName = config['deployment'] as String;
      final container = config['container'] as String;
      final serviceName = config['service'] as String;
      final upstream = Uri.parse(config['gateway'] as String);
      final protectedPaths = (config['protectedPaths'] as List).cast<String>();
      final dockerfile = File(config['dockerfile'] as String);
      expect(RegExp(r'^gcm108-[a-z0-9-]{8,34}$').hasMatch(namespace), isTrue);
      expect(prefix, namespace);
      expect(dockerfile.isAbsolute, isTrue);
      expect(upstream.scheme, 'http');
      expect(upstream.host, '127.0.0.1');
      expect(upstream.hasPort, isTrue);
      expect(
        upstream.hasQuery ||
            upstream.hasFragment ||
            upstream.userInfo.isNotEmpty,
        isFalse,
      );
      expect(protectedPaths.length, greaterThanOrEqualTo(2));
      expect(protectedPaths, everyElement(startsWith('/api')));
      expect(env['DOCKER_HOST']?.isNotEmpty ?? false, isFalse);
      expect(env['DOCKER_CONTEXT']?.isNotEmpty ?? false, isFalse);

      final local = LocalKubernetes(
        kubeconfigPath: config['kubeconfig'] as String,
      );
      final native = await local.open();
      addTearDown(native.close);
      expect(native.target.id, targetId);
      expect(native.target.context, context);
      expect(native, isA<KubernetesPreviewSession>());
      final writer = native as KubernetesPreviewSession;
      final ns = _object(
        (await native.get('/api/v1/namespaces/$namespace'))['metadata'],
      );
      expect(ns['uid'], namespaceUid);
      expect(_object(ns['labels'])['io.ghost233.gcm.fixture'], prefix);
      final workloadPath =
          '/apis/apps/v1/namespaces/$namespace/deployments/$deploymentName';
      final servicePath = '/api/v1/namespaces/$namespace/services/$serviceName';
      expect(protectedPaths, isNot(contains(workloadPath)));
      expect(protectedPaths, isNot(contains(servicePath)));
      final initial = await native.get(workloadPath);
      final deploymentUid = _object(initial['metadata'])['uid'];
      expect(
        _object(
          _object(initial['metadata'])['labels'],
        )['io.ghost233.gcm.fixture'],
        prefix,
      );
      expect(_object(initial['spec'])['revisionHistoryLimit'], 0);
      expect(_object(initial['spec'])['replicas'] ?? 1, 1);
      final initialReference = _image(initial, container);
      expect(initialReference, isNot(startsWith('$prefix-')));
      expect(
        _object(
          _object((await native.get(servicePath))['metadata'])['labels'],
        )['io.ghost233.gcm.fixture'],
        prefix,
      );

      final bridge = DockerContainerBridge();
      expect(await bridge.locateBinary(), isNotNull);
      final current = await bridge.cliRun(['context', 'show']);
      expect(current.ok, isTrue);
      expect(current.stdout.trim(), dockerContext);
      final endpoint = await bridge.cliRun([
        'context',
        'inspect',
        dockerContext,
        '--format',
        '{{.Endpoints.docker.Host}}',
      ]);
      expect(endpoint.ok, isTrue);
      expect(
        endpoint.stdout.trim(),
        allOf(startsWith('unix://'), equals(config['dockerEndpoint'])),
      );
      expect(
        (await bridge.imageList()).where(
          (row) => (row['reference'] as String).startsWith('$prefix-'),
        ),
        isEmpty,
      );
      expect(
        (await bridge.imageInspect(initialReference))['digest'],
        isNotNull,
      );

      final scratch = await Directory('.tooling').create(recursive: true);
      final fixture = await scratch.createTemp('gcm108-live-');
      final workspace = await fixture.resolveSymbolicLinks();
      final registry = DirectoryRegistry(File('$workspace/registry.json'));
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);
      final images = ImageService(
        bridge: bridge,
        deletionAudit: ImageDeletionAudit(File('$workspace/audit.sqlite3')),
      );
      final projects = ProjectService(
        cli: _LiveDiskUsageCli(bridge),
        containerService: containers,
        imageService: images,
        directoryRegistry: registry,
        resourceDirectory: '$workspace/resources',
        buildLogDirectory: '$workspace/build-logs',
      );
      final compose = ComposeService(
        bridge: bridge,
        containerService: containers,
        directoryRegistry: registry,
      );
      final kubernetes = KubernetesService(
        open: local.open,
        directoryRegistry: registry,
        projectService: projects,
        readComposeImageReferences: compose.readStaticImageReferences,
      );
      addTearDown(kubernetes.dispose);
      await projects.initProject(path: workspace, prefix: prefix);
      await registry.registerKubernetesNamespace(
        workspace,
        targetId,
        namespaceUid,
        name: namespace,
      );
      final source = File('$workspace/Dockerfile');
      final template = await dockerfile.readAsString();
      final built = <String, String>{};
      var expectedGeneration =
          _object(initial['metadata'])['generation'] as int;
      var expectedReference = initialReference;
      final report = File('${scratch.absolute.path}/$namespace-t10.json');
      final evidence = <Map<String, dynamic>>[];
      final resultRecord = <String, Object?>{
        'status': 'incomplete',
        'namespace': namespace,
        'namespaceUid': namespaceUid,
        'targetId': targetId,
        'rounds': evidence,
      };
      Future<void> writeReport() => report.writeAsString(
        const JsonEncoder.withIndent('  ').convert(resultRecord),
      );
      await writeReport();
      Future<(String, String)> build(int version) async {
        await source.writeAsString(
          '$template\nLABEL io.ghost233.gcm.fixture-version="$prefix-$version"\n',
        );
        final build = await projects.buildProject(
          path: workspace,
          name: 'v$version',
        );
        expect(build.exitCode, 0, reason: 'fixture build $version');
        final record = build.resourceTracking?['resource'] as Map?;
        expect(record?['id'], isA<String>());
        final id = images.requireImageId(await images.inspect(build.image));
        built[build.image] = id;
        return (build.image, id);
      }

      Future<void> checkNativeScope() async {
        final opened = await local.open();
        try {
          expect(opened.target.id, targetId);
          expect(opened.target.context, context);
          expect(
            _object(
              (await opened.get('/api/v1/namespaces/$namespace'))['metadata'],
            )['uid'],
            namespaceUid,
          );
        } finally {
          opened.close();
        }
        final checked = await bridge.cliRun(['context', 'show']);
        expect(checked.ok, isTrue);
        expect(checked.stdout.trim(), dockerContext);
        final resolved = await bridge.cliRun([
          'context',
          'inspect',
          dockerContext,
          '--format',
          '{{.Endpoints.docker.Host}}',
        ]);
        expect(resolved.ok, isTrue);
        expect(resolved.stdout.trim(), config['dockerEndpoint']);
      }

      Future<void> setFixtureImage(String image) async {
        await checkNativeScope();
        final latest = await native.get(workloadPath);
        final metadata = _object(latest['metadata']);
        expect(metadata['uid'], deploymentUid);
        expect(
          metadata['generation'],
          expectedGeneration,
          reason: 'Fixture generation drifted, inspect before restoring.',
        );
        expect(
          _image(latest, container),
          expectedReference,
          reason: 'Fixture image drifted, inspect before restoring.',
        );
        if (_image(latest, container) == image) return;
        final updated = await writer.patchPreviewDeployment(workloadPath, {
          'metadata': {
            'uid': deploymentUid,
            'resourceVersion': metadata['resourceVersion'],
          },
          'spec': {
            'template': {
              'spec': {
                'containers': [
                  {'name': container, 'image': image},
                ],
              },
            },
          },
        });
        expect(_image(updated, container), image);
        expectedGeneration = _object(updated['metadata'])['generation'] as int;
        expectedReference = image;
      }

      Future<KubernetesResource> awaitDeployment() async {
        final run = Stopwatch()..start();
        while (run.elapsed < const Duration(minutes: 2)) {
          final raw = await native.get(workloadPath);
          final status = _object(raw['status']);
          final desired = _object(raw['spec'])['replicas'] ?? 1;
          final state = await kubernetes.listResources(
            namespace,
            expectedTargetId: targetId,
            expectedNamespaceUid: namespaceUid,
          );
          final result = state.resources.singleWhere(
            (row) => row.uid == deploymentUid,
          );
          final sets = state.resources
              .where(
                (row) =>
                    row.kind == KubernetesKind.replicaSet &&
                    row.owners.any(
                      (owner) => owner.controller && owner.uid == deploymentUid,
                    ),
              )
              .toList();
          final podCount = sets.length == 1
              ? state.resources
                    .where(
                      (row) =>
                          row.kind == KubernetesKind.pod &&
                          !row.terminating &&
                          row.ready == true &&
                          row.owners.any(
                            (owner) =>
                                owner.controller &&
                                owner.uid == sets.single.uid,
                          ),
                    )
                    .length
              : 0;
          if (status['observedGeneration'] ==
                  _object(raw['metadata'])['generation'] &&
              status['updatedReplicas'] == desired &&
              status['readyReplicas'] == desired &&
              status['replicas'] == desired &&
              sets.length == 1 &&
              podCount == desired &&
              result.ready == true) {
            return result;
          }
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        throw StateError('Fixture Deployment did not converge');
      }

      var fixtureTouched = false;
      addTearDown(() async {
        if (fixtureTouched) {
          await setFixtureImage(initialReference);
          await awaitDeployment();
        }
        for (final entry in built.entries) {
          await checkNativeScope();
          final listing = await bridge.imageList();
          if (!listing.any((row) => row['reference'] == entry.key)) continue;
          final references = (await kubernetes.readImageReferences())
              .protectionFor(entry.value, knownReferences: [entry.key]);
          expect(
            references.reasons,
            isEmpty,
            reason: '${entry.key}: ${references.references}',
          );
          final inspected = await images.inspect(entry.key);
          expect(inspected.labels['com.ghost233.project'], prefix);
          expect(images.requireImageId(inspected), entry.value);
          await bridge.imageDelete(entry.key);
          expect(
            (await bridge.imageList()).any(
              (row) => row['digest'] == entry.value,
            ),
            isFalse,
            reason: entry.key,
          );
        }
        await fixture.delete(recursive: true);
      });

      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => proxy.close(force: true));
      final http = HttpClient()..findProxy = ((_) => 'DIRECT');
      addTearDown(() => http.close(force: true));
      Set<String> interruptAfter = const {};
      var interruptions = 0;
      proxy.listen((incoming) async {
        try {
          final marker = incoming.headers.value('X-GCM-Rollout-Probe');
          final forward = await http.getUrl(upstream);
          forward.followRedirects = false;
          forward.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
          if (marker != null) {
            forward.headers.set('X-GCM-Rollout-Probe', marker);
          }
          final response = await forward.close();
          final body = await utf8.decoder.bind(response).join();
          if (response.statusCode == HttpStatus.ok &&
              marker != null &&
              interruptAfter.isNotEmpty &&
              !interruptAfter.contains(_object(jsonDecode(body))['podUid'])) {
            interruptAfter = const {};
            interruptions++;
            final socket = await incoming.response.detachSocket(
              writeHeaders: false,
            );
            socket.destroy();
            return;
          }
          incoming.response.statusCode = response.statusCode;
          incoming.response.write(body);
        } on Object {
          incoming.response.statusCode = HttpStatus.badGateway;
        }
        await incoming.response.close();
      });
      final url = Uri.parse('http://127.0.0.1:${proxy.port}/probe');
      Future<String> probe({String? marker}) async {
        final request = await http.getUrl(url);
        if (marker != null) request.headers.set('X-GCM-Rollout-Probe', marker);
        final response = await request.close();
        expect(response.statusCode, HttpStatus.ok);
        final body = _object(
          jsonDecode(await utf8.decoder.bind(response).join()),
        );
        if (marker != null) expect(body['marker'], marker);
        return body['podUid'] as String;
      }

      final server = GcmMcpServer(
        systemService: SystemService(bridge: bridge),
        containerService: containers,
        imageService: images,
        projectService: projects,
        kubernetesService: kubernetes,
        composeService: compose,
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);
      final client = McpClient(
        const Implementation(name: 'gcm108-live', version: '1'),
      );
      await client.connect(
        StreamableHttpClientTransport(
          Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
        ),
      );
      addTearDown(client.close);
      final help = await client.callTool(
        CallToolRequest(
          name: 'gcm_help',
          arguments: {'tool': 'kubernetes_workspace_services_start'},
        ),
      );
      expect(help.isError, isNot(true));
      final manifest = File('$workspace/preview.json');
      Future<Map<String, dynamic>> rollout(
        String image, {
        String? expectedNamespace,
      }) async {
        await manifest.writeAsString(
          jsonEncode({
            'apiVersion': 'apps/v1',
            'kind': 'Deployment',
            'metadata': {
              'name': deploymentName,
              'namespace': namespace,
              'annotations': {
                'io.ghost233.gcm.rollout.mode': 'web',
                'io.ghost233.gcm.rollout.url': url.toString(),
                'io.ghost233.gcm.rollout.service': serviceName,
                'io.ghost233.gcm.rollout.container': container,
                'io.ghost233.gcm.rollout.rollback-image': 'none',
              },
            },
            'spec': {
              'template': {
                'spec': {
                  'containers': [
                    {'name': container, 'image': image},
                  ],
                },
              },
            },
          }),
        );
        final response = await client.callTool(
          CallToolRequest(
            name: 'gcm_call',
            arguments: {
              'tool': 'kubernetes_workspace_services_start',
              'arguments': {
                'directory': workspace,
                'files': [manifest.path],
                'targetId': targetId,
                'namespaceUid': expectedNamespace ?? namespaceUid,
              },
            },
          ),
        );
        if (expectedNamespace != null) {
          expect(response.isError, isTrue);
          return {};
        }
        expect(
          response.isError,
          isNot(true),
          reason: '${response.structuredContent}',
        );
        return _object(response.structuredContent!['previewRollout']);
      }

      Future<({Set<String> services, Set<String> orphans, int history})>
      inventory() async {
        final state = await kubernetes.listResources(
          namespace,
          expectedTargetId: targetId,
          expectedNamespaceUid: namespaceUid,
        );
        final byUid = {for (final row in state.resources) row.uid: row};
        final ownedSets = state.resources
            .where(
              (row) =>
                  row.kind == KubernetesKind.replicaSet &&
                  row.owners.any(
                    (owner) => owner.controller && owner.uid == deploymentUid,
                  ),
            )
            .toList();
        return (
          services: {
            for (final row in state.resources)
              if (row.kind == KubernetesKind.service) row.uid,
          },
          orphans: {
            for (final row in state.resources)
              if (row.kind == KubernetesKind.pod ||
                  row.kind == KubernetesKind.replicaSet)
                if (!row.owners.any(
                  (owner) => owner.controller && byUid.containsKey(owner.uid),
                ))
                  row.uid,
          },
          history: ownedSets.length - 1,
        );
      }

      Future<Map<String, Object?>> protection() async => {
        for (final path in [servicePath, ...protectedPaths])
          path: _identity(await native.get(path)),
      };
      final seed = await build(0);
      fixtureTouched = true;
      await setFixtureImage(seed.$1);
      await awaitDeployment();
      await rollout(seed.$1, expectedNamespace: 'stale-gcm108');
      final saved = await protection();
      final initialInventory = await inventory();
      final baseBytes = await projects.diskUsageBytes();
      expect(baseBytes, isNotNull);
      resultRecord.addAll({'protected': saved, 'baselineBytes': baseBytes});
      final baseline = Stopwatch()..start();
      for (var i = 0; i < 100; i++) {
        final ordinary = await probe();
        expect(await probe(marker: 'baseline-$i'), ordinary);
      }
      baseline.stop();
      var priorId = seed.$2;
      var priorPods = {await probe()};
      final interruptionPhase = Stopwatch()..start();
      final measured = Stopwatch();
      for (var i = 1; i <= 110; i++) {
        if (i == 11) measured.start();
        await checkNativeScope();
        final image = await build(i);
        expect(image.$2, isNot(priorId));
        if (i == 5) interruptAfter = priorPods;
        final elapsed = Stopwatch()..start();
        final result = await rollout(image.$1);
        evidence.add({
          'round': i,
          'rollout': result,
          'elapsedMs': elapsed.elapsedMilliseconds,
        });
        resultRecord['interruptedConnections'] = interruptions;
        await writeReport();
        expect(result['status'], 'verified', reason: '$result');
        expect(result['previousImageId'], priorId);
        expect(result['currentImageId'], image.$2);
        final deployed = await native.get(workloadPath);
        final deploymentMetadata = _object(deployed['metadata']);
        expect(deploymentMetadata['uid'], deploymentUid);
        expect(deploymentMetadata['generation'], expectedGeneration + 1);
        expect(_image(deployed, container), image.$1);
        expectedGeneration++;
        expectedReference = image.$1;
        final newPods = (result['currentPodUids'] as List)
            .cast<String>()
            .toSet();
        expect(newPods, isNotEmpty);
        expect(priorPods.intersection(newPods), isEmpty);
        expect(newPods, contains(await probe()));
        expect(newPods, contains(await probe(marker: 'confirmed-$i')));
        await awaitDeployment();
        final currentInventory = await inventory();
        expect(currentInventory.services, initialInventory.services);
        expect(
          currentInventory.orphans.difference(initialInventory.orphans),
          isEmpty,
        );
        expect(currentInventory.history, 0);
        expect(await protection(), saved);
        final history = (result['imageHistory'] as List).cast<Map>();
        expect(history, hasLength(1));
        expect(history.single['identity'], priorId);
        expect(
          history.single['result'],
          isIn(['deleted', 'alreadyAbsent']),
          reason:
              'The approved fixture declares no protection for its old dedicated image. Evidence ${history.single}',
        );
        expect(
          (await bridge.imageList()).any((row) => row['digest'] == priorId),
          isFalse,
          reason: 'Prior fixture image ID $priorId still exists',
        );
        evidence.last['verified'] = true;
        await writeReport();
        priorId = image.$2;
        priorPods = newPods;
        if (i == 10) {
          interruptionPhase.stop();
          expect(interruptions, 1);
        }
      }
      measured.stop();
      final afterBytes = await projects.diskUsageBytes();
      expect(afterBytes, isNotNull);
      resultRecord.addAll({
        'status': 'verifiedBeforeCleanup',
        'interruptedPhaseRounds': 10,
        'effectiveReplacements': 100,
        'baselineMs': baseline.elapsedMilliseconds,
        'interruptionPhaseMs': interruptionPhase.elapsedMilliseconds,
        'replacementPhaseMs': measured.elapsedMilliseconds,
        'afterBytes': afterBytes,
      });
      await writeReport();
    },
    skip: approved && configPath != null
        ? false
        : 'Requires explicitly approved isolated Kubernetes/Docker fixture',
    timeout: const Timeout(Duration(hours: 2)),
  );
}

Map<String, dynamic> _object(Object? value) =>
    (value as Map).cast<String, dynamic>();

String _image(Map<String, dynamic> deployment, String name) {
  final spec = _object(
    _object(_object(deployment['spec'])['template'])['spec'],
  );
  final containers = (spec['containers'] as List).map(_object);
  return containers.singleWhere((row) => row['name'] == name)['image']
      as String;
}

Map<String, Object?> _identity(Map<String, dynamic> object) {
  final metadata = _object(object['metadata']);
  return {
    'uid': metadata['uid'],
    'generation': metadata['generation'],
    'spec': object['spec'],
  };
}

class _LiveDiskUsageCli extends BridgeProjectCli {
  _LiveDiskUsageCli(super.bridge);

  @override
  Future<BridgeCommandResult> run(List<String> args, {Duration? timeout}) =>
      super.run(
        args,
        timeout: switch (args) {
          ['system', 'df', ...] => const Duration(minutes: 6),
          _ => timeout,
        },
      );
}

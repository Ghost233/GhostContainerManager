import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_deletion_audit.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

import '../services/project_service_test.dart'
    show FakeProjectCli, FakeProjectCliProcess, addImage;

void main() {
  for (final scenario in [
    'web',
    'worker',
    'workerWithService',
    'failedRoute',
    'oldPod',
    'wrongEndpoint',
    'wrongImage',
    'staticAlias',
    'unregisteredCompose',
    'incompleteCompose',
    'runtimeUnavailable',
  ]) {
    test(
      'HTTP MCP verifies versioned Preview rollout and protection ($scenario)',
      () async {
        final worker = scenario.startsWith('worker');
        final storage = await Directory('.tooling').create(recursive: true);
        final root = await storage.createTemp('gcm108-rollout-');
        addTearDown(() => root.delete(recursive: true));
        final path = await root.resolveSymbolicLinks();
        final registry = DirectoryRegistry(File('$path/registry.json'));
        final bridge = _PreviewDocker();
        if (scenario == 'unregisteredCompose') {
          bridge.containers.add({
            'configuration': {
              'id': 'external',
              'labels': {
                ComposeService.projectLabel: 'external',
                ComposeService.workingDirectoryLabel: '/untrusted',
                'com.docker.compose.project.config_files':
                    '/untrusted/compose.yaml',
              },
              'docker': {'Id': 'e' * 64, 'Image': 'sha256:${'e' * 64}'},
            },
          });
        }
        final containers = ContainerService(bridge: bridge);
        addTearDown(containers.dispose);
        final cli = FakeProjectCli();
        final projects = ProjectService(
          cli: cli,
          containerService: containers,
          imageService: ImageService(
            bridge: bridge,
            deletionAudit: ImageDeletionAudit(File('$path/audit.sqlite3')),
          ),
          directoryRegistry: registry,
          resourceDirectory: '$path/resources',
        );
        await projects.initProject(path: path, prefix: 'fixed');
        await File('$path/Dockerfile').writeAsString('FROM scratch\n');
        Future<String> build(String name, String id, String manifest) async {
          final process = FakeProjectCliProcess();
          cli.onStart = (args) {
            final reference = args[args.indexOf('-t') + 1];
            addImage(bridge, reference, imageId: id, project: 'fixed');
            bridge.images.last['repoDigests'] = ['$reference@$manifest'];
            bridge.imageInspectResponses[id] =
                bridge.imageInspectResponses[reference]!;
            unawaited(process.finish(0));
            return process;
          };
          final result = await projects.buildProject(path: path, name: name);
          expect(result.resourceTracking?['warning'], isNull);
          return (result.resourceTracking!['resource'] as Map)['id'] as String;
        }

        final oldResource = await build('v1', oldImage, oldManifest);
        await build('v2', newImage, newManifest);
        final kube = PreviewFixture(scenario: scenario);
        final gateway = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => gateway.close(force: true));
        final observed = <String>[];
        gateway.listen((request) async {
          final marker = request.headers.value('X-GCM-Rollout-Probe');
          observed.add(marker == null ? 'ordinary' : 'marked');
          request.response.write(
            jsonEncode({
              'podUid':
                  scenario == 'failedRoute' &&
                      kube.generation == 2 &&
                      marker != null
                  ? 'pod-1'
                  : kube.pod,
              'marker': marker,
              'drainedPodUids': [
                for (var i = 1; i < kube.generation; i++) 'pod-$i',
              ],
            }),
          );
          await request.response.close();
        });
        final compose = ComposeService(
          bridge: bridge,
          containerService: containers,
          directoryRegistry: registry,
        );
        final service = KubernetesService(
          open: () async => kube,
          directoryRegistry: registry,
          projectService: projects,
          readComposeImageReferences: scenario == 'incompleteCompose'
              ? (_) async => null
              : compose.readStaticImageReferences,
          previewObservationTimeout: Duration.zero,
        );
        addTearDown(service.dispose);
        await registry.registerKubernetesNamespace(
          path,
          'target',
          'ns-uid',
          name: 'preview',
        );
        final server = GcmMcpServer(
          systemService: SystemService(bridge: bridge),
          containerService: containers,
          kubernetesService: service,
          projectService: projects,
          port: 0,
          enableJsonResponse: true,
        );
        await server.start();
        addTearDown(server.stop);
        final client = McpClient(
          const Implementation(name: 'gcm108', version: '1'),
        );
        await client.connect(
          StreamableHttpClientTransport(
            Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
          ),
        );
        addTearDown(client.close);
        final file = File('$path/preview.yaml');
        final input = {
          'apiVersion': 'apps/v1',
          'kind': 'Deployment',
          'metadata': {
            'name': 'active',
            'namespace': 'preview',
            'annotations': {
              'io.ghost233.gcm.rollout.mode': worker ? 'worker' : 'web',
              'io.ghost233.gcm.rollout.url':
                  'http://127.0.0.1:${gateway.port}/probe',
              if (!worker) 'io.ghost233.gcm.rollout.service': 'active',
              'io.ghost233.gcm.rollout.rollback-image': 'none',
            },
          },
          'spec': {
            'template': {
              'spec': {
                'containers': [
                  {'name': 'app', 'image': newReference},
                ],
              },
            },
          },
        };
        final staticReference = {
          'apiVersion': 'apps/v1',
          'kind': 'Deployment',
          'metadata': {'name': 'standby', 'namespace': 'preview'},
          'spec': {
            'template': {
              'spec': {
                'containers': [
                  {'name': 'app', 'image': 'docker.io/library/fixed-v1:latest'},
                ],
              },
            },
          },
        };
        await file.writeAsString(
          [
            jsonEncode(input),
            if (scenario == 'staticAlias') jsonEncode(staticReference),
          ].join('\n---\n'),
        );
        Future<CallToolResult> run(
          String tool,
          Map<String, dynamic> arguments,
        ) => client.callTool(
          CallToolRequest(
            name: 'gcm_call',
            arguments: {'tool': tool, 'arguments': arguments},
          ),
        );
        final args = {
          'directory': path,
          'files': [file.path],
          'targetId': 'target',
          'namespaceUid': 'ns-uid',
        };
        expect(
          (await run('kubernetes_workspace_services_start', {
            ...args,
            'namespaceUid': 'stale',
          })).isError,
          isTrue,
        );
        expect(
          (await run('kubernetes_workspace_services_start', {
            ...args,
            'drained': true,
          })).isError,
          isTrue,
        );
        expect(kube.writes, isEmpty);
        bridge.containerListThrows = scenario == 'runtimeUnavailable';
        final result = await run('kubernetes_workspace_services_start', args);
        expect(
          result.isError,
          isNot(true),
          reason: '${result.structuredContent}',
        );
        final rollout = result.structuredContent!['previewRollout'] as Map;
        if (scenario == 'workerWithService') {
          expect(rollout, containsPair('reason', 'workerServiceDetected'));
          expect(kube.writes, isEmpty);
          expect(bridge.deletedImages, isEmpty);
          return;
        }
        final recovered = [
          'failedRoute',
          'oldPod',
          'wrongEndpoint',
          'wrongImage',
        ].contains(scenario);
        expect(
          rollout['status'],
          recovered ? 'recovered' : 'verified',
          reason: '$rollout',
        );
        expect(rollout['previousImageId'], oldImage);
        expect(rollout['currentImageId'], recovered ? oldImage : newImage);
        expect(rollout['currentPodUids'], recovered ? ['pod-3'] : ['pod-2']);
        expect(
          kube.writes,
          List.filled(
            recovered ? 2 : 1,
            '/apis/apps/v1/namespaces/preview/deployments/active',
          ),
        );
        expect(
          kube.deployment['spec'],
          containsPair('revisionHistoryLimit', 0),
        );
        expect(
          observed,
          containsAllInOrder(['ordinary', 'marked', 'ordinary', 'marked']),
        );
        final listed = await run('kubernetes_resource_list', {
          'namespace': 'preview',
          'namespaceUid': 'ns-uid',
        });
        expect(
          listed.isError,
          isNot(true),
          reason: '${listed.structuredContent}',
        );
        final rows = (listed.structuredContent!['resources'] as List)
            .cast<Map>();
        expect(
          rows
              .where((row) => row['kind'] == 'Deployment')
              .map((row) => row['uid']),
          unorderedEquals(['active-uid', 'other-uid']),
        );
        expect(
          rows
              .where((row) => row['kind'] == 'Service')
              .map((row) => row['uid']),
          unorderedEquals([if (!worker) 'active-service', 'shared-service']),
        );
        final history = rollout['imageHistory'] as List;
        if (recovered) {
          expect(history, isEmpty);
          expect(bridge.deletedImages, isEmpty);
        } else {
          expect(history.single, containsPair('id', oldResource));
          expect(history.single, containsPair('identity', oldImage));
          expect(history.single, containsPair('reference', oldReference));
          final retained = const {
            'staticAlias',
            'incompleteCompose',
            'runtimeUnavailable',
          }.contains(scenario);
          expect(
            history.single,
            containsPair('result', retained ? 'retained' : 'deleted'),
          );
          expect(
            history.single,
            containsPair('reason', switch (scenario) {
              'staticAlias' => 'staticReference',
              'unregisteredCompose' => 'verifiedReplacement',
              'incompleteCompose' => 'composeImageInventoryIncomplete',
              'runtimeUnavailable' => 'RUNTIME_UNAVAILABLE',
              _ => 'verifiedReplacement',
            }),
          );
          expect(
            bridge.deletedImages,
            retained ? isEmpty : equals([oldReference]),
          );
          if (scenario == 'unregisteredCompose') {
            expect(
              bridge.calls.where((call) => call.startsWith('composeRun')),
              isEmpty,
            );
          }
        }
      },
    );
  }
  test(
    'HTTP MCP reports missing Worker takeover proof without mutation',
    () async {
      final storage = await Directory('.tooling').create(recursive: true);
      final root = await storage.createTemp('gcm108-mcp-');
      addTearDown(() => root.delete(recursive: true));
      final workspace = await root.resolveSymbolicLinks();
      final registry = DirectoryRegistry(File('$workspace/registry.json'));
      final kube = PreviewFixture();
      final service = KubernetesService(
        open: () async => kube,
        directoryRegistry: registry,
      );
      addTearDown(service.dispose);
      await registry.registerKubernetesNamespace(
        workspace,
        'target',
        'ns-uid',
        name: 'preview',
      );
      final bridge = FakeContainerBridge();
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);
      final server = GcmMcpServer(
        systemService: SystemService(bridge: bridge),
        containerService: containers,
        kubernetesService: service,
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);
      final client = McpClient(
        const Implementation(name: 'gcm108', version: '1'),
      );
      await client.connect(
        StreamableHttpClientTransport(
          Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
        ),
      );
      addTearDown(client.close);
      final file = File('$workspace/worker.json');
      await file.writeAsString(
        jsonEncode({
          'apiVersion': 'apps/v1',
          'kind': 'Deployment',
          'metadata': {
            'name': 'worker',
            'namespace': 'preview',
            'annotations': {'io.ghost233.gcm.rollout.mode': 'worker'},
          },
          'spec': {
            'template': {
              'spec': {
                'containers': [
                  {'name': 'worker', 'image': 'worker:next'},
                ],
              },
            },
          },
        }),
      );
      final discovery = await client.callTool(
        CallToolRequest(
          name: 'gcm_help',
          arguments: {'tool': 'kubernetes_workspace_services_start'},
        ),
      );
      expect(discovery.isError, isNot(true));
      final result = await client.callTool(
        CallToolRequest(
          name: 'gcm_call',
          arguments: {
            'tool': 'kubernetes_workspace_services_start',
            'arguments': {
              'directory': workspace,
              'files': [file.path],
              'targetId': 'target',
              'namespaceUid': 'ns-uid',
            },
          },
        ),
      );
      expect(result.isError, isNot(true));
      expect(
        result.structuredContent?['previewRollout'],
        containsPair('status', 'unverified'),
      );
      expect(kube.writes, isEmpty);
    },
  );
}

final oldImage = 'sha256:${'1' * 64}';
final newImage = 'sha256:${'2' * 64}';
final oldManifest = 'sha256:${'3' * 64}';
final newManifest = 'sha256:${'4' * 64}';
const oldReference = 'fixed-v1:latest';
const newReference = 'fixed-v2:latest';

class _PreviewDocker extends FakeContainerBridge {
  @override
  Future<void> imageDelete(String reference) async {
    final id = imageInspectResponses[reference]?['digest'];
    await super.imageDelete(reference);
    imageInspectResponses.removeWhere((_, row) => row['digest'] == id);
  }
}

class PreviewFixture
    implements KubernetesWriteSession, KubernetesPreviewSession {
  PreviewFixture({this.scenario});
  final String? scenario;
  int generation = 1;
  String reference = oldReference;
  String get pod => 'pod-$generation';

  Map<String, dynamic> makeObject(
    String name,
    String uid,
    Map<String, dynamic> payload, {
    List<Map<String, dynamic>> owners = const [],
  }) => {
    'metadata': <String, dynamic>{
      'name': name,
      'namespace': 'preview',
      'uid': uid,
      'ownerReferences': owners,
    },
    ...payload,
  };

  Map<String, dynamic> owner(String kind, String name, String uid) => {
    'apiVersion': kind == 'Service' ? 'v1' : 'apps/v1',
    'kind': kind,
    'name': name,
    'uid': uid,
    'controller': true,
  };

  Map<String, dynamic> get podSpec => {
    'containers': [
      {'name': 'app', 'image': reference, 'imagePullPolicy': 'Never'},
    ],
  };
  Map<String, dynamic> get template => {
    'metadata': {
      'labels': {'role': 'active'},
    },
    'spec': podSpec,
  };
  Map<String, dynamic> get deployment {
    final result = makeObject('active', 'active-uid', {
      'spec': {'revisionHistoryLimit': 0, 'replicas': 1, 'template': template},
      'status': {
        'observedGeneration': generation,
        'updatedReplicas': 1,
        'availableReplicas': 1,
        'readyReplicas': 1,
        'replicas': 1,
      },
    });
    (result['metadata'] as Map).addAll(<String, dynamic>{
      'generation': generation,
      'resourceVersion': '$generation',
      'annotations': {'deployment.kubernetes.io/revision': '$generation'},
    });
    return result;
  }

  Map<String, dynamic> get activeService =>
      makeObject('active', 'active-service', {
        'spec': {
          'selector': {'role': 'active'},
          'ports': [
            {'port': 8080},
          ],
        },
      });
  Map<String, dynamic> get other => makeObject('other', 'other-uid', {
    'spec': {
      'replicas': 0,
      'template': {
        'spec': {
          'containers': [
            {'name': 'other', 'image': 'isolated-role:v1'},
          ],
        },
      },
    },
  });
  Map<String, dynamic> get replicaSet {
    final result = makeObject(
      'rs-$generation',
      'rs-$generation',
      {
        'spec': {'template': template},
      },
      owners: [owner('Deployment', 'active', 'active-uid')],
    );
    (result['metadata'] as Map)['annotations'] = {
      'deployment.kubernetes.io/revision': '$generation',
    };
    return result;
  }

  Map<String, dynamic> nativePod(int revision, String image) {
    final manifest = scenario == 'wrongImage' && generation == 2
        ? oldManifest
        : image == oldReference
        ? oldManifest
        : newManifest;
    return makeObject(
      'pod-$revision',
      'pod-$revision',
      {
        'spec': {
          'containers': [
            {'name': 'app', 'image': image, 'imagePullPolicy': 'Never'},
          ],
        },
        'status': {
          'phase': 'Running',
          'conditions': [
            {'type': 'Ready', 'status': 'True'},
          ],
          'containerStatuses': [
            {
              'name': 'app',
              'ready': true,
              'imageID': 'docker.io/library/$image@$manifest',
            },
          ],
        },
      },
      owners: [owner('ReplicaSet', 'rs-$revision', 'rs-$revision')],
    );
  }

  Map<String, dynamic> get endpointSlice {
    final result = makeObject(
      'slice',
      'slice-uid',
      {
        'endpoints': [
          {
            'addresses': ['127.0.0.2'],
            'conditions': {'ready': true},
            'targetRef': {
              'kind': 'Pod',
              'namespace': 'preview',
              'uid': scenario == 'wrongEndpoint' && generation == 2
                  ? 'pod-1'
                  : pod,
            },
          },
        ],
      },
      owners: [owner('Service', 'active', 'active-service')],
    );
    (result['metadata'] as Map)['labels'] = {
      'kubernetes.io/service-name': 'active',
    };
    return result;
  }

  @override
  final target = KubernetesTarget(
    context: 'fixture',
    server: Uri.parse('https://127.0.0.1:1'),
    id: 'target',
  );
  @override
  String get defaultNamespace => 'preview';
  final writes = <String>[];

  @override
  Future<Map<String, dynamic>> get(String path) async {
    if (path == '/api/v1/namespaces/preview') {
      return {
        'metadata': {'name': 'preview', 'uid': 'ns-uid'},
        'status': {'phase': 'Active'},
      };
    }
    if (scenario != null) {
      final uri = Uri.parse(path);
      if (uri.hasQuery) {
        final items = switch (uri.pathSegments.last) {
          'namespaces' => [await get('/api/v1/namespaces/preview')],
          'deployments' => [deployment, other],
          'services' => [
            if (scenario != 'worker') activeService,
            makeObject('shared', 'shared-service', {}),
          ],
          'replicasets' => [replicaSet],
          'pods' => [
            nativePod(generation, reference),
            if (scenario == 'oldPod' && generation == 2)
              nativePod(1, oldReference),
          ],
          'endpointslices' => [endpointSlice],
          _ => <Map<String, dynamic>>[],
        };
        return {'metadata': <String, dynamic>{}, 'items': items};
      }
      if (uri.path.endsWith('/deployments/active')) return deployment;
      if (uri.path.endsWith('/services/active')) return activeService;
    }
    throw const GcmException(GcmErrorCode.notFound, 'Fixture object absent');
  }

  @override
  Future<Map<String, dynamic>> apply(
    String path,
    Map<String, dynamic> body,
  ) async {
    writes.add(path);
    return {
      ...body,
      'metadata': {...body['metadata'] as Map, 'uid': 'deployment-uid'},
    };
  }

  @override
  Future<Map<String, dynamic>> post(String path, Map<String, dynamic> body) =>
      apply(path, body);

  @override
  Future<Map<String, dynamic>> patchPreviewDeployment(
    String path,
    Map<String, dynamic> body,
  ) async {
    expect(path, '/apis/apps/v1/namespaces/preview/deployments/active');
    expect(
      body['metadata'],
      allOf(
        containsPair('uid', 'active-uid'),
        containsPair('resourceVersion', '$generation'),
      ),
    );
    final selected =
        ((((body['spec'] as Map)['template'] as Map)['spec']
                        as Map)['containers']
                    as List)
                .single
            as Map;
    expect(selected.keys, unorderedEquals(['name', 'image']));
    expect(selected['name'], 'app');
    writes.add(path);
    reference = selected['image'] as String;
    generation++;
    return deployment;
  }

  @override
  void close() {}
}

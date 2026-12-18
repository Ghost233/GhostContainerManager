import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/mcp/tool_catalog.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_deletion_audit.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/kubernetes_test_run.dart';
import 'package:ghost_container_manager/services/mount_service.dart';
import 'package:ghost_container_manager/services/network_service.dart';
import 'package:ghost_container_manager/services/project_build_log_store.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/registry_service.dart';
import 'package:ghost_container_manager/services/system_parser.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

import '../services/container_service_test.dart' show snapshotPayload;

class _RoutedBridge extends FakeContainerBridge {
  BridgeCommandResult Function(List<String> args)? onCliRun;
  BridgeCommandResult? customSystemStatus;

  @override
  Future<BridgeCommandResult> systemStatus() async {
    if (customSystemStatus != null) {
      calls.add('systemStatus');
      return customSystemStatus!;
    }
    return super.systemStatus();
  }

  @override
  Future<BridgeCommandResult> cliRun(
    List<String> arguments, {
    Duration? timeout,
  }) async {
    calls.add('cliRun ${arguments.join(' ')}');
    cliRunRequests.add(<String, Object?>{
      'arguments': List<String>.unmodifiable(arguments),
      'timeout': timeout,
    });
    final handler = onCliRun;
    if (handler != null) return handler(arguments);
    return super.cliRun(arguments, timeout: timeout);
  }
}

class _FakeProjectCli implements ProjectCli {
  BridgeCommandResult dfResult = const BridgeCommandResult(
    exitCode: 0,
    stdout:
        '{"Type":"Images","Size":"100MB"}\n'
        '{"Type":"Local Volumes","Size":"50MB"}\n'
        '{"Type":"Containers","Size":"10MB"}\n',
    stderr: '',
  );

  @override
  Future<BridgeCommandResult> run(
    List<String> args, {
    Duration? timeout,
  }) async {
    if (args.length >= 2 && args[0] == 'system' && args[1] == 'df') {
      return dfResult;
    }
    return const BridgeCommandResult(exitCode: 0, stdout: '[]', stderr: '');
  }

  @override
  ProjectCliProcess start(List<String> args) => _FakeProjectCliProcess();
}

class _FakeProjectCliProcess implements ProjectCliProcess {
  @override
  Stream<String> get stdoutLines => const Stream.empty();

  @override
  Stream<String> get stderrLines => const Stream.empty();

  @override
  Future<int> get exitCode => Future.value(0);

  @override
  void terminate() {}
}

class _MemoryBuildLogStore implements ProjectBuildLogStore {
  final Map<(String, String), String> _logs = <(String, String), String>{};

  @override
  Future<String> write({
    required String project,
    required String imageName,
    required String dockerfile,
    required String stage,
    required String reason,
    required String logTail,
  }) async {
    final content = 'project: $project\nname: $imageName\n$logTail';
    _logs[(project, imageName)] = content;
    return '/memory/$project-$imageName.log';
  }

  @override
  Future<String?> readLatest({
    required String project,
    required String imageName,
  }) async => _logs[(project, imageName)];
}

class _FakeK8sSession
    implements
        KubernetesWriteSession,
        KubernetesLogSession,
        KubernetesResourceManageSession {
  _FakeK8sSession();

  final String targetId = 'cluster-uid-1';
  @override
  final String defaultNamespace = 'work';
  final Map<String, Map<String, dynamic>> objects = {};
  final Map<String, List<Map<String, dynamic>>> lists = {};
  final Map<String, String> logs = {};
  final List<String> logPaths = [];
  final List<({String path, Map<String, dynamic> body})> patched = [];
  final List<({String path, String uid, String rv, String policy})> deleted =
      [];

  @override
  KubernetesTarget get target => KubernetesTarget(
    context: 'fake-local',
    server: Uri.parse('https://127.0.0.1:16443'),
    id: targetId,
  );

  @override
  Future<Map<String, dynamic>> get(String path) async {
    final clean = Uri.parse(path).path;
    final obj = objects[clean];
    if (obj != null) return obj;
    if (clean == '/api/v1/namespaces') {
      final nsItems = [
        for (final entry in objects.entries)
          if (RegExp(r'^/api/v1/namespaces/[^/]+$').hasMatch(entry.key))
            entry.value,
      ];
      return {'metadata': <String, dynamic>{}, 'items': nsItems};
    }
    final list = lists[clean];
    if (list != null) {
      return {'metadata': <String, dynamic>{}, 'items': list};
    }
    throw const GcmException(GcmErrorCode.notFound, 'not found');
  }

  @override
  Future<String> readLog(String path) async {
    logPaths.add(path);
    return logs[path] ?? 'hello from pod\n';
  }

  @override
  Future<Map<String, dynamic>> post(
    String path,
    Map<String, dynamic> body,
  ) async => body;

  @override
  Future<Map<String, dynamic>> apply(
    String path,
    Map<String, dynamic> body,
  ) async => body;

  @override
  Future<Map<String, dynamic>> patchResource(
    String path,
    Map<String, dynamic> body,
  ) async {
    patched.add((path: path, body: body));
    return Map<String, dynamic>.from(objects[path]!);
  }

  @override
  Future<void> deleteResourceObject(
    String path,
    String uid,
    String resourceVersion, {
    String propagationPolicy = 'Background',
  }) async {
    deleted.add((
      path: path,
      uid: uid,
      rv: resourceVersion,
      policy: propagationPolicy,
    ));
  }

  @override
  void close() {}
}

void main() {
  late Directory tempDir;
  late String rootPath;
  late _RoutedBridge bridge;
  late _FakeProjectCli projectCli;
  late _MemoryBuildLogStore buildLogs;
  late DirectoryRegistry directoryRegistry;
  late _FakeK8sSession k8sSession;
  late ImageDeletionAudit deletionAudit;
  late GcmMcpServer server;
  late McpClient client;

  Future<CallToolResult> queryTool(
    String tool, [
    Map<String, Object?> arguments = const {},
  ]) => client.callTool(
    CallToolRequest(
      name: 'gcm_query',
      arguments: {'tool': tool, 'arguments': arguments},
    ),
  );

  Future<CallToolResult> callTool(
    String tool, [
    Map<String, Object?> arguments = const {},
  ]) => client.callTool(
    CallToolRequest(
      name: 'gcm_call',
      arguments: {'tool': tool, 'arguments': arguments},
    ),
  );

  setUp(() async {
    final base = await Directory('.tooling').create(recursive: true);
    tempDir = await base.createTemp('gcm-w2a-mcp-');
    rootPath = await tempDir.resolveSymbolicLinks();
    bridge = _RoutedBridge()
      ..customSystemStatus = const BridgeCommandResult(
        exitCode: 0,
        stdout:
            '{"ID":"engine-abc-123","DockerRootDir":"/var/lib/docker",'
            '"ContainersRunning":1,"Containers":2,"Images":3}',
        stderr: '',
      )
      ..composeHelpResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'Usage: docker compose\nCommands:\n  up\n  down\n',
        stderr: '',
      );
    invalidateDockerEngineIdCache(bridge);
    projectCli = _FakeProjectCli();
    buildLogs = _MemoryBuildLogStore();
    directoryRegistry = DirectoryRegistry(File('$rootPath/registry.json'));
    deletionAudit = ImageDeletionAudit(File('$rootPath/audit.db'));

    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final images = ImageService(bridge: bridge, deletionAudit: deletionAudit);
    final mounts = MountService(containerService: containers, bridge: bridge);
    final networks = NetworkService(
      bridge: bridge,
      containerService: containers,
    );
    final projects = ProjectService(
      cli: projectCli,
      containerService: containers,
      imageService: images,
      buildLogStore: buildLogs,
      resourceDirectory: '$rootPath/resources',
      directoryRegistry: directoryRegistry,
    );
    final compose = ComposeService(
      bridge: bridge,
      containerService: containers,
      directoryRegistry: directoryRegistry,
      projectService: projects,
    );
    final registry = RegistryService(
      containers: containers,
      images: images,
      cli: projectCli,
    );
    k8sSession = _FakeK8sSession();
    final kubernetes = KubernetesService(
      open: () async => k8sSession,
      directoryRegistry: directoryRegistry,
      projectService: projects,
    );
    addTearDown(kubernetes.dispose);

    server = GcmMcpServer(
      systemService: SystemService(bridge: bridge),
      containerService: containers,
      imageService: images,
      mountService: mounts,
      networkService: networks,
      composeService: compose,
      projectService: projects,
      registryService: registry,
      kubernetesService: kubernetes,
      port: 0,
      enableJsonResponse: true,
    );
    await server.start();
    client = McpClient(
      const Implementation(name: 'wave2a-test', version: '1'),
      options: McpClientOptions(protocolVersion: '2025-06-18'),
    );
    await client.connect(
      StreamableHttpClientTransport(
        Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
      ),
    );
  });

  tearDown(() async {
    await client.close();
    await server.stop();
    deletionAudit.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'system_status includes engineId and compose; system_df reads usage',
    () async {
      final status = await queryTool('system_status');
      expect(status.isError, isNot(true));
      final data = status.structuredContent!;
      expect(data['engineId'], 'engine-abc-123');
      expect((data['compose'] as Map)['installed'], isTrue);
      final text = (status.content.single as TextContent).text;
      expect(text, contains('engine-abc-123'));

      bridge.diskUsageResult = const BridgeCommandResult(
        exitCode: 0,
        stdout:
            '{"Type":"Images","Size":"100MB","Reclaimable":"20MB"}\n'
            '{"Type":"Local Volumes","Size":"50MB","Reclaimable":"0B"}\n'
            '{"Type":"Containers","Size":"10MB","Reclaimable":"5MB"}\n',
        stderr: '',
      );
      final df = await queryTool('system_df');
      expect(df.isError, isNot(true));
      final dfData = df.structuredContent!;
      expect(dfData['available'], isTrue);
      expect(dfData['totalBytes'], isA<int>());
      expect(dfData['imagesBytes'], isA<int>());
      expect(dfData['volumesBytes'], isA<int>());
      expect(dfData['totalBytes'], greaterThan(0));

      bridge.diskUsageResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: 'not json',
        stderr: 'boom',
      );
      final dfUnavailable = await queryTool('system_df');
      expect(dfUnavailable.isError, isNot(true));
      expect(dfUnavailable.structuredContent!['available'], isFalse);
    },
  );

  test('compose_detect returns plugin status via gcm_query', () async {
    final res = await queryTool('compose_detect');
    expect(res.isError, isNot(true));
    expect(res.structuredContent!['installed'], isTrue);
    expect(res.structuredContent!['detail'], contains('up'));
  });

  test('container_list exposes dockerId, health, failure, kubernetesManaged, ports', () async {
    final fullId = 'a' * 64;
    final payload = snapshotPayload(
      id: 'api',
      labels: const {'io.kubernetes.pod.uid': 'pod-1'},
    );
    final cfg = payload['configuration'] as Map<String, Object?>;
    cfg['docker'] = <String, Object?>{
      'Id': fullId,
      'State': <String, Object?>{
        'Health': <String, Object?>{'Status': 'unhealthy'},
      },
    };
    cfg['publishedPorts'] = <Map<String, Object?>>[
      <String, Object?>{
        'hostAddress': '127.0.0.1',
        'hostPort': 8080,
        'containerPort': 80,
        'proto': 'tcp',
      },
    ];
    bridge.containers = [payload];

    final res = await queryTool('container_list');
    expect(res.isError, isNot(true));
    final item = (res.structuredContent!['containers'] as List).single as Map;
    expect(item['dockerId'], fullId);
    expect(item['health'], 'unhealthy');
    expect(item['failure'], isNotNull);
    expect(item['kubernetesManaged'], isTrue);
    expect((item['ports'] as List).single, {
      'hostAddress': '127.0.0.1',
      'hostPort': 8080,
      'containerPort': 80,
      'proto': 'tcp',
    });
    expect((res.content.single as TextContent).text, contains(fullId));
  });

  test(
    'container_exec forwards user and lifecycle ops forward dockerId pin',
    () async {
      final pinned = 'b' * 64;
      final devPayload = snapshotPayload(id: 'dev');
      (devPayload['configuration'] as Map<String, Object?>)['docker'] =
          <String, Object?>{'Id': pinned};
      bridge.containers = [devPayload, snapshotPayload(id: pinned)];

      final execRes = await callTool('container_exec', {
        'id': 'dev',
        'command': ['id'],
        'user': '1000:1000',
      });
      expect(execRes.isError, isNot(true));
      expect(bridge.execRequests.single['user'], '1000:1000');

      expect(
        (await queryTool('container_exec', {
          'id': 'dev',
          'command': ['id'],
        })).isError,
        isTrue,
      );

      bridge.calls.clear();
      expect(
        (await callTool('container_start', {
          'id': 'dev',
          'dockerId': pinned,
        })).isError,
        isNot(true),
      );
      expect(bridge.calls, contains('containerStart:$pinned'));

      bridge.calls.clear();
      expect(
        (await callTool('container_stop', {
          'id': 'dev',
          'dockerId': pinned,
        })).isError,
        isNot(true),
      );
      expect(bridge.calls, contains('containerStop:$pinned timeout=5'));

      bridge.calls.clear();
      expect(
        (await callTool('container_restart', {
          'id': 'dev',
          'dockerId': pinned,
        })).isError,
        isNot(true),
      );
      expect(
        bridge.calls,
        containsAll([
          'containerStop:$pinned timeout=5',
          'containerStart:$pinned',
        ]),
      );

      bridge.calls.clear();
      expect(
        (await callTool('container_delete', {
          'id': 'dev',
          'dockerId': pinned,
          'force': true,
        })).isError,
        isNot(true),
      );
      expect(bridge.calls, contains('containerDelete:$pinned force=true'));
    },
  );

  test(
    'mount_volume_list includes unmounted volumes with driver and nativeId',
    () async {
      final attached = snapshotPayload(id: 'db');
      (attached['configuration'] as Map<String, Object?>)['mounts'] = [
        {
          'destination': '/var/lib/pg',
          'options': ['rw'],
          'source': 'pg-data',
          'type': {'volume': <String, Object?>{}},
        },
      ];
      bridge.containers = [attached];
      bridge.onCliRun = (args) {
        if (args.length >= 2 && args[0] == 'volume' && args[1] == 'ls') {
          return const BridgeCommandResult(
            exitCode: 0,
            stdout: 'pg-data\norphan-vol\n',
            stderr: '',
          );
        }
        if (args.length >= 2 && args[0] == 'volume' && args[1] == 'inspect') {
          return const BridgeCommandResult(
            exitCode: 0,
            stdout:
                '[{"Name":"pg-data","Driver":"local","Scope":"local","Options":null,"Mountpoint":"/var/lib/docker/volumes/pg-data/_data","CreatedAt":"2026-01-01T00:00:00Z","Labels":{}},'
                '{"Name":"orphan-vol","Driver":"local","Scope":"local","Options":null,"Mountpoint":"/var/lib/docker/volumes/orphan-vol/_data","CreatedAt":"2026-01-02T00:00:00Z","Labels":{}}]',
            stderr: '',
          );
        }
        return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
      };

      final res = await queryTool('mount_volume_list');
      expect(res.isError, isNot(true), reason: '${res.structuredContent}');
      final volumes = (res.structuredContent!['volumes'] as List).cast<Map>();
      expect(volumes.map((v) => v['name']).toList(), ['orphan-vol', 'pg-data']);
      expect(volumes[0]['usedBy'], isEmpty);
      expect(volumes[0]['driver'], 'local');
      expect(volumes[0]['nativeId'], isNotEmpty);
      expect((volumes[1]['usedBy'] as List).single['containerId'], 'db');
    },
  );

  test('image_archive_checksum computes SHA-256 via gcm_query', () async {
    final archive = File('$rootPath/sample.tar');
    final bytes = utf8.encode('fake-tar-payload');
    await archive.writeAsBytes(bytes);
    final expected = sha256.convert(bytes).toString();

    final res = await queryTool('image_archive_checksum', {
      'path': archive.path,
    });
    expect(res.isError, isNot(true));
    expect(res.structuredContent!['sha256'], expected);
    expect(res.structuredContent!['path'], archive.path);
  });

  test('project tools: preview, directory_list, resource_protection_list, image_history, build_logs', () async {
    final ws = await Directory('$rootPath/ws-a').create();
    final wsPath = await ws.resolveSymbolicLinks();
    await directoryRegistry.registerContainer(wsPath, 'c' * 64);

    // project_cleanup_preview works via gcm_query and rejects prepareApproval.
    final preview = await queryTool('project_cleanup_preview', {
      'path': wsPath,
      'mode': 'history',
    });
    expect(
      preview.isError,
      isNot(true),
      reason: '${preview.structuredContent}',
    );
    expect(preview.structuredContent!['executable'], isFalse);
    expect(preview.structuredContent!.containsKey('planId'), isFalse);

    final badPreview = await queryTool('project_cleanup_preview', {
      'path': wsPath,
      'mode': 'workspace',
      'prepareApproval': true,
    });
    expect(badPreview.isError, isTrue);

    // project_cleanup_plan is rejected by gcm_query.
    final planRejected = await queryTool('project_cleanup_plan', {
      'path': wsPath,
      'mode': 'history',
    });
    expect(planRejected.isError, isTrue);

    // directory_list lists registered managed directories.
    final dirs = await queryTool('directory_list');
    expect(dirs.isError, isNot(true));
    final dirRows = (dirs.structuredContent!['directories'] as List)
        .cast<Map>();
    expect(dirRows.single['path'], wsPath);
    expect(dirRows.single['status'], 'available');

    // resource_protection_list works via gcm_query.
    final imgId = 'sha256:${'d' * 64}';
    bridge.images = [
      {
        'reference': 'example.io/app:1',
        'digest': imgId,
        'mediaType': 'application/vnd.oci.image.index.v1+json',
        'sizeBytes': 123,
      },
    ];
    final prot = await queryTool('resource_protection_list', {'kind': 'image'});
    expect(prot.isError, isNot(true), reason: '${prot.structuredContent}');
    expect(prot.structuredContent!['kind'], 'image');
    final protRows = (prot.structuredContent!['resources'] as List).cast<Map>();
    expect(protRows.single['identity'], imgId);
    expect(protRows.single['group'], isA<String>());
    expect(protRows.single['reasons'], isA<List>());

    // project_image_history returns paginated automaticHistory records.
    final hist = await queryTool('project_image_history', {'path': wsPath});
    expect(hist.isError, isNot(true));
    expect(hist.structuredContent!['path'], wsPath);
    expect(hist.structuredContent!['records'], isEmpty);
    expect(hist.structuredContent!['total'], 0);

    // project_build_logs returns found=false then found=true after write.
    final missingLog = await queryTool('project_build_logs', {
      'project': 'demo',
      'name': 'web',
    });
    expect(missingLog.isError, isNot(true));
    expect(missingLog.structuredContent!['found'], isFalse);

    await buildLogs.write(
      project: 'demo',
      imageName: 'web',
      dockerfile: 'Dockerfile',
      stage: 'build',
      reason: 'exit 1',
      logTail: 'error: compile failed',
    );
    final foundLog = await queryTool('project_build_logs', {
      'project': 'demo',
      'name': 'web',
    });
    expect(foundLog.isError, isNot(true));
    expect(foundLog.structuredContent!['found'], isTrue);
    expect(foundLog.structuredContent!['content'], contains('compile failed'));
  });

  test('Wave 1 Kubernetes tools and Secret redaction by default', () async {
    k8sSession.objects['/api/v1/namespaces/work'] = {
      'metadata': {'name': 'work', 'uid': 'ns-uid-1'},
      'status': {'phase': 'Active'},
    };
    k8sSession.objects['/api/v1/namespaces/work/pods/web-1'] = {
      'metadata': {'name': 'web-1', 'namespace': 'work', 'uid': 'pod-uid-1'},
      'status': {'phase': 'Running'},
    };
    k8sSession.objects['/api/v1/namespaces/work/secrets/db-cred'] = {
      'metadata': {
        'name': 'db-cred',
        'namespace': 'work',
        'uid': 'sec-uid-1',
        'resourceVersion': '10',
        'annotations': {
          'kubectl.kubernetes.io/last-applied-configuration':
              '{"data":{"password":"SUPER_SECRET_VALUE"}}',
          'keep': 'yes',
        },
      },
      'data': {'password': 'U1VQRVJfU0VDUkVUX1ZBTFVF'},
      'stringData': {'token': 'RAW_TOKEN_SECRET'},
    };
    k8sSession.objects['/apis/apps/v1/namespaces/work/deployments/web'] = {
      'metadata': {
        'name': 'web',
        'namespace': 'work',
        'uid': 'dep-uid-1',
        'resourceVersion': '42',
      },
      'spec': {'replicas': 1},
    };
    k8sSession.lists['/api/v1/namespaces/work/events'] = [
      {
        'metadata': {'name': 'ev-1'},
        'involvedObject': {'kind': 'Pod', 'name': 'web-1'},
        'message': 'Started container',
      },
      {
        'metadata': {'name': 'ev-2'},
        'involvedObject': {'kind': 'Deployment', 'name': 'other'},
        'message': 'Scaled up',
      },
    ];
    k8sSession.lists['/api/v1/namespaces/work/pods'] = [
      {
        'metadata': {
          'name': 'done-pod',
          'namespace': 'work',
          'uid': 'done-uid',
          'resourceVersion': '7',
        },
        'status': {'phase': 'Succeeded'},
      },
      {
        'metadata': {
          'name': 'fail-pod',
          'namespace': 'work',
          'uid': 'fail-uid',
          'resourceVersion': '8',
        },
        'status': {'phase': 'Failed'},
      },
    ];

    // 1. kubernetes_pod_logs
    final podLogs = await queryTool('kubernetes_pod_logs', {
      'namespace': 'work',
      'pod': 'web-1',
      'container': 'app',
      'tailLines': 50,
      'previous': true,
      'timestamps': true,
    });
    expect(podLogs.isError, isNot(true));
    expect(podLogs.structuredContent!['logs'], 'hello from pod\n');
    expect(k8sSession.logPaths.single, contains('container=app'));
    expect(k8sSession.logPaths.single, contains('tailLines=50'));
    expect(k8sSession.logPaths.single, contains('previous=true'));

    // 2. kubernetes_event_list
    final events = await queryTool('kubernetes_event_list', {
      'namespace': 'work',
      'involvedObjectName': 'web-1',
      'involvedObjectKind': 'Pod',
    });
    expect(events.isError, isNot(true));
    expect((events.structuredContent!['events'] as List), hasLength(1));

    // 3. kubernetes_resource_get redacts Secret by default in both structuredContent & content
    final secretRedacted = await queryTool('kubernetes_resource_get', {
      'kind': 'Secret',
      'namespace': 'work',
      'name': 'db-cred',
    });
    expect(secretRedacted.isError, isNot(true));
    final secretObj = secretRedacted.structuredContent!['resource'] as Map;
    expect((secretObj['data'] as Map)['password'], '[REDACTED]');
    expect((secretObj['stringData'] as Map)['token'], '[REDACTED]');
    final annotations = (secretObj['metadata'] as Map)['annotations'] as Map;
    expect(
      annotations.containsKey(
        'kubectl.kubernetes.io/last-applied-configuration',
      ),
      isFalse,
    );
    expect(annotations['keep'], 'yes');
    final secretText = (secretRedacted.content.single as TextContent).text;
    expect(secretText, isNot(contains('U1VQRVJfU0VDUkVUX1ZBTFVF')));
    expect(secretText, isNot(contains('RAW_TOKEN_SECRET')));
    expect(secretText, isNot(contains('SUPER_SECRET_VALUE')));

    // gcm_query rejects includeSecretData: true with INVALID_ARGUMENT + gcm_call hint.
    final secretViaQuery = await queryTool('kubernetes_resource_get', {
      'kind': 'Secret',
      'namespace': 'work',
      'name': 'db-cred',
      'includeSecretData': true,
    });
    expect(secretViaQuery.isError, isTrue);
    final secretQueryErr =
        secretViaQuery.structuredContent!['error'] as Map<String, dynamic>;
    expect(secretQueryErr['code'], 'INVALID_ARGUMENT');
    expect(secretQueryErr['hint'] as String, contains('gcm_call'));
    final secretQueryText = (secretViaQuery.content.single as TextContent).text;
    expect(secretQueryText, isNot(contains('U1VQRVJfU0VDUkVUX1ZBTFVF')));

    // Explicit includeSecretData: true via gcm_call returns raw data for non-system namespace.
    final secretRaw = await callTool('kubernetes_resource_get', {
      'kind': 'Secret',
      'namespace': 'work',
      'name': 'db-cred',
      'includeSecretData': true,
    });
    expect(secretRaw.isError, isNot(true));
    expect(
      ((secretRaw.structuredContent!['resource'] as Map)['data']
          as Map)['password'],
      'U1VQRVJfU0VDUkVUX1ZBTFVF',
    );

    // System namespaces forbid includeSecretData: true even via gcm_call, while redacted reads stay allowed.
    for (final sysNs in const [
      'kube-system',
      'kube-public',
      'kube-node-lease',
    ]) {
      k8sSession.objects['/api/v1/namespaces/$sysNs'] = {
        'metadata': {'name': sysNs, 'uid': 'uid-$sysNs'},
        'status': {'phase': 'Active'},
      };
      k8sSession.objects['/api/v1/namespaces/$sysNs/secrets/sys-cred'] = {
        'metadata': {
          'name': 'sys-cred',
          'namespace': sysNs,
          'uid': 'sec-$sysNs',
          'resourceVersion': '1',
        },
        'data': {'token': 'U1lTVEVNX1NFQ1JFVA=='},
      };
      final sysDenied = await callTool('kubernetes_resource_get', {
        'kind': 'Secret',
        'namespace': sysNs,
        'name': 'sys-cred',
        'includeSecretData': true,
      });
      expect(sysDenied.isError, isTrue, reason: sysNs);
      expect(
        (sysDenied.structuredContent!['error'] as Map)['code'],
        'PERMISSION_DENIED',
        reason: sysNs,
      );
      expect(
        (sysDenied.content.single as TextContent).text,
        isNot(contains('U1lTVEVNX1NFQ1JFVA==')),
        reason: sysNs,
      );

      final sysRedacted = await queryTool('kubernetes_resource_get', {
        'kind': 'Secret',
        'namespace': sysNs,
        'name': 'sys-cred',
      });
      expect(sysRedacted.isError, isNot(true), reason: sysNs);
      expect(
        ((sysRedacted.structuredContent!['resource'] as Map)['data']
            as Map)['token'],
        '[REDACTED]',
        reason: sysNs,
      );
    }

    // 4. kubernetes_workload_scale
    final scaled = await callTool('kubernetes_workload_scale', {
      'kind': 'Deployment',
      'namespace': 'work',
      'name': 'web',
      'replicas': 0,
      'uid': 'dep-uid-1',
      'resourceVersion': '42',
    });
    expect(scaled.isError, isNot(true));
    expect((k8sSession.patched.last.body['spec'] as Map)['replicas'], 0);

    // 5. kubernetes_workload_restart
    final restarted = await callTool('kubernetes_workload_restart', {
      'kind': 'Deployment',
      'namespace': 'work',
      'name': 'web',
      'uid': 'dep-uid-1',
      'resourceVersion': '42',
    });
    expect(restarted.isError, isNot(true));
    expect(
      ((((k8sSession.patched.last.body['spec'] as Map)['template']
                      as Map)['metadata']
                  as Map)['annotations']
              as Map)
          .containsKey('kubectl.kubernetes.io/restartedAt'),
      isTrue,
    );

    // 6. kubernetes_resource_delete
    final deleted = await callTool('kubernetes_resource_delete', {
      'kind': 'Secret',
      'namespace': 'work',
      'name': 'db-cred',
      'uid': 'sec-uid-1',
      'resourceVersion': '10',
      'propagationPolicy': 'Foreground',
    });
    expect(deleted.isError, isNot(true));
    expect(deleted.structuredContent!['deleted'], isTrue);
    expect(k8sSession.deleted.last.policy, 'Foreground');

    // 7. kubernetes_terminal_pods_cleanup (dryRun default true, then approved)
    k8sSession.deleted.clear();
    final preview = await callTool('kubernetes_terminal_pods_cleanup', {
      'namespace': 'work',
    });
    expect(preview.isError, isNot(true));
    expect(preview.structuredContent!['dryRun'], isTrue);
    expect((preview.structuredContent!['candidates'] as List), hasLength(2));
    expect(preview.structuredContent!['deletedUids'], isEmpty);
    expect(k8sSession.deleted, isEmpty);

    final executed = await callTool('kubernetes_terminal_pods_cleanup', {
      'namespace': 'work',
      'dryRun': false,
      'approvedUids': ['done-uid'],
    });
    expect(executed.isError, isNot(true));
    expect(executed.structuredContent!['deletedUids'], ['done-uid']);
    expect(k8sSession.deleted.single.uid, 'done-uid');

    // 8 & 9. kubernetes_joint_test_unbind & delete
    final ws = await Directory('$rootPath/k8s-ws').create();
    final wsPath = await ws.resolveSymbolicLinks();
    await directoryRegistry.bindKubernetesJointTestMember(
      'grp',
      'cluster-uid-1',
      JointTestMember(
        namespace: 'work',
        service: 'api',
        ownership: JointTestOwnership.workspace,
        directory: wsPath,
      ),
    );
    final unbound = await callTool('kubernetes_joint_test_unbind', {
      'group': 'grp',
      'directory': wsPath,
    });
    expect(unbound.isError, isNot(true));
    expect(unbound.structuredContent!['removed'], isTrue);

    await directoryRegistry.bindKubernetesJointTestMember(
      'grp2',
      'cluster-uid-1',
      JointTestMember(
        namespace: 'work',
        service: 'api',
        ownership: JointTestOwnership.workspace,
        directory: wsPath,
      ),
    );
    final delGrp = await callTool('kubernetes_joint_test_delete', {
      'group': 'grp2',
    });
    expect(delGrp.isError, isNot(true));
    expect(delGrp.structuredContent!['removed'], isTrue);

    // 10. kubernetes_workspace_test_abandon (happy path + missing run)
    await directoryRegistry.registerKubernetesNamespace(
      wsPath,
      'cluster-uid-1',
      'ns-uid-1',
      name: 'work',
    );
    const runId = 'fedcba9876543210fedcba9876543210';
    await directoryRegistry.reserveKubernetesTestRun(
      KubernetesTestRun(
        id: runId,
        workspace: wsPath,
        targetId: 'cluster-uid-1',
        namespace: 'work',
        namespaceUid: 'ns-uid-1',
        jobName: 'gcm-test-$runId',
      ),
    );
    final abandoned = await callTool('kubernetes_workspace_test_abandon', {
      'directory': wsPath,
      'runId': runId,
    });
    expect(
      abandoned.isError,
      isNot(true),
      reason: '${abandoned.structuredContent}',
    );
    expect(abandoned.structuredContent!['finished'], isTrue);
    expect(abandoned.structuredContent!['state'], 'cancelled');

    final missingRun = await callTool('kubernetes_workspace_test_abandon', {
      'directory': wsPath,
      'runId': 'no-such-run',
      'forceStale': true,
    });
    expect(missingRun.isError, isTrue);
    expect(
      (missingRun.structuredContent!['error'] as Map)['code'],
      'NOT_FOUND',
    );

    // 11. kubernetes_namespace_unregister_stale
    await directoryRegistry.registerKubernetesNamespace(
      wsPath,
      'cluster-uid-1',
      'gone-ns-uid',
      name: 'gone-ns',
    );
    final stale = await callTool('kubernetes_namespace_unregister_stale', {
      'directory': wsPath,
      'namespaceUid': 'gone-ns-uid',
    });
    expect(stale.isError, isNot(true), reason: '${stale.structuredContent}');
    expect(stale.structuredContent!['removed'], isTrue);
  });

  test('gcm_query rejects every non-read-only tool in the catalog', () async {
    for (final entry in kToolCatalog) {
      if (entry.annotations.readOnlyHint) continue;
      final res = await queryTool(entry.name);
      expect(res.isError, isTrue, reason: '${entry.name} must be rejected');
      final err = res.structuredContent!['error'] as Map;
      expect(err['code'], 'INVALID_ARGUMENT', reason: entry.name);
      expect(err['hint'] as String, contains('gcm_call'), reason: entry.name);
    }
  });
}

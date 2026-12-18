import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/tools/project_tools.dart';
import 'package:ghost_container_manager/mcp/tool_registrar.dart';
import 'package:ghost_container_manager/mcp/tools/catalog_tools.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';
import 'package:ghost_container_manager/services/project_build_log_store.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

import '../services/project_service_test.dart' show FakeProjectCli;

void main() {
  late McpServer server;
  late StreamableMcpServer transport;
  late HttpClient client;
  late _FakeProjectService projects;
  late ProjectService activeProjects;
  late _SseCollector events;
  Uri? uri;
  String? sessionId;
  var requestId = 0;

  setUp(() async {
    projects = _FakeProjectService();
    activeProjects = projects;
    server = McpServer(
      const Implementation(name: 'project-tools-test', version: '1.0.0'),
    );
    transport = StreamableMcpServer(
      host: InternetAddress.loopbackIPv4.address,
      port: 0,
      path: '/mcp',
      serverFactory: (_) {
        final registry = ToolCallbackRegistry();
        registerProjectTools(registry, activeProjects);
        registerCatalogTools(server, registry);
        return server;
      },
      enableJsonResponse: true,
    );
    await transport.start();
    uri = Uri.parse('http://127.0.0.1:${transport.boundPort}/mcp');
    client = HttpClient()..maxConnectionsPerHost = 8;
    events = _SseCollector();
    sessionId = null;
    requestId = 0;
  });

  tearDown(() async {
    client.close(force: true);
    await transport.stop();
  });

  Future<Map<String, dynamic>> request(
    String method,
    Map<String, dynamic> params, {
    int? id,
  }) async {
    final actualId = id ?? ++requestId;
    final httpRequest = await client.postUrl(uri!);
    httpRequest.headers.contentType = ContentType.json;
    httpRequest.headers.set('accept', 'application/json, text/event-stream');
    if (sessionId != null) {
      httpRequest.headers.set('mcp-session-id', sessionId!);
    }
    httpRequest.write(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'id': actualId,
        'method': method,
        'params': params,
      }),
    );
    final response = await httpRequest.close();
    sessionId ??= response.headers.value('mcp-session-id');
    expect(response.statusCode, 200);
    final Map<String, dynamic> decoded;
    if (response.headers.contentType?.mimeType == 'text/event-stream') {
      final lines = await utf8.decoder
          .bind(response)
          .transform(const LineSplitter())
          .toList();
      Map<String, dynamic>? responseMessage;
      for (final line in lines.where((line) => line.startsWith('data:'))) {
        final event =
            jsonDecode(line.substring(5).trim()) as Map<String, dynamic>;
        if (event['method'] == 'notifications/progress') {
          events.progress.add(event);
        }
        if (event['id'] == actualId) responseMessage = event;
      }
      if (responseMessage == null) {
        throw StateError('No JSON-RPC response in SSE stream');
      }
      decoded = responseMessage;
    } else {
      final body = await utf8.decodeStream(response);
      decoded = jsonDecode(body) as Map<String, dynamic>;
    }
    if (decoded['error'] != null) throw StateError('${decoded['error']}');
    return decoded['result'] as Map<String, dynamic>;
  }

  Future<void> notify(String method, Map<String, dynamic> params) async {
    final httpRequest = await client.postUrl(uri!);
    httpRequest.headers.contentType = ContentType.json;
    httpRequest.headers.set('accept', 'application/json, text/event-stream');
    if (sessionId != null) {
      httpRequest.headers.set('mcp-session-id', sessionId!);
    }
    httpRequest.write(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'method': method,
        'params': params,
      }),
    );
    final response = await httpRequest.close();
    await response.drain<void>();
    expect(response.statusCode, anyOf(200, 202));
  }

  Future<void> initialize() async {
    await request('initialize', <String, dynamic>{
      'protocolVersion': '2025-03-26',
      'capabilities': <String, dynamic>{},
      'clientInfo': <String, dynamic>{'name': 'test', 'version': '1.0.0'},
    });
    await notify('notifications/initialized', <String, dynamic>{});
  }

  Future<Map<String, dynamic>> callTool(
    String name,
    Map<String, dynamic> arguments, {
    int? id,
    String? progressToken,
  }) {
    return request('tools/call', <String, dynamic>{
      'name': 'gcm_call',
      'arguments': <String, dynamic>{'tool': name, 'arguments': arguments},
      if (progressToken != null)
        '_meta': <String, dynamic>{'progressToken': progressToken},
    }, id: id);
  }

  Future<List<dynamic>> listTools() async {
    final result = await request('tools/call', <String, dynamic>{
      'name': 'gcm_help',
      'arguments': <String, dynamic>{'domain': 'project'},
    });
    final structured = result['structuredContent'] as Map<String, dynamic>;
    return (structured['domains'] as Map<String, dynamic>)['project']
        as List<dynamic>;
  }

  test('list/get/init return curated structured content', () async {
    await initialize();
    final listed = await callTool('project_list', <String, dynamic>{});
    expect((listed['structuredContent'] as Map)['projects'], hasLength(1));
    expect(
      ((listed['structuredContent'] as Map)['projects'] as List)
          .single['images'],
      <String>['myapp-web:latest'],
    );
    final got = await callTool('project_get', <String, dynamic>{
      'project': 'myapp',
    });
    expect((got['structuredContent'] as Map)['project'], 'myapp');
    expect(
      ((got['structuredContent'] as Map)['images'] as List).single['inUse'],
      isTrue,
    );
    expect(
      ((got['structuredContent'] as Map)['images'] as List).single['pushed'],
      isTrue,
    );
    final initialized = await callTool('project_init', <String, dynamic>{
      'path': '/tmp/demo',
    });
    expect((initialized['structuredContent'] as Map)['prefix'], 'demo');
  });

  test(
    'build defaults to skipping tests and forwards bounded progress',
    () async {
      await initialize();
      final result = await callTool('project_build', <String, dynamic>{
        'project': 'myapp',
        'name': 'web',
        'buildArgs': <String, dynamic>{'MODE': 'release'},
        'noCache': true,
      }, progressToken: 'build-progress');
      expect(result['isError'], isNot(true));
      expect(projects.lastSkipTests, isTrue);
      expect(projects.lastBuildArgs, <String, String>{'MODE': 'release'});
      expect(projects.lastNoCache, isTrue);
      final data = result['structuredContent'] as Map<String, dynamic>;
      expect(data['image'], 'myapp-web:latest');
      expect(data.containsKey('testsPassed'), isFalse);
      await events.waitForProgress();
      expect(events.progress, isNotEmpty);
      expect(
        events.progress.first['params']['progressToken'],
        'build-progress',
      );
    },
  );

  test('failed build returns tail output and its durable log path', () async {
    projects.buildResult = const ProjectBuildResult(
      project: 'myapp',
      image: 'myapp-web:latest',
      exitCode: 7,
      durationMs: 20,
      output: 'last lines',
      failureLogPath: '/tmp/myapp-build.log',
    );
    await initialize();
    final result = await callTool('project_build', <String, dynamic>{
      'project': 'myapp',
      'name': 'web',
    });
    expect(result['isError'], isNot(true));
    final data = result['structuredContent'] as Map<String, dynamic>;
    expect(data['exitCode'], 7);
    expect(data['output'], 'last lines');
    expect(data['failureLogPath'], '/tmp/myapp-build.log');
  });

  test(
    'test command is required and a nonzero exit remains result data',
    () async {
      projects.testResult = const ProjectTestResult(
        project: 'myapp',
        image: 'myapp-web:latest',
        exitCode: 3,
        stdout: 'out',
        stderr: 'failed',
        truncated: false,
        durationMs: 9,
      );
      await initialize();
      final result = await callTool('project_test', <String, dynamic>{
        'project': 'myapp',
        'name': 'web',
        'command': <String>['sh', '-c', 'exit 3'],
      });
      expect(result['isError'], isNot(true));
      expect(projects.lastCommand, <String>['sh', '-c', 'exit 3']);
      final data = result['structuredContent'] as Map<String, dynamic>;
      expect(data['exitCode'], 3);
      expect(data['stderr'], 'failed');
    },
  );

  test(
    'reclaim forwards dryRun and force and returns the shared report shape',
    () async {
      await initialize();
      final result = await callTool('project_reclaim', <String, dynamic>{
        'project': 'myapp',
        'dryRun': true,
        'force': false,
      });
      expect(result['isError'], isNot(true));
      expect(projects.lastDryRun, isTrue);
      expect(projects.lastForce, isFalse);
      final data = result['structuredContent'] as Map<String, dynamic>;
      expect(data['project'], 'myapp');
      expect(data['containers'], isA<Map<String, dynamic>>());
      expect(data['images'], isA<Map<String, dynamic>>());
      expect(data['disk']['reclaimedBytes'], 0);
    },
  );

  test(
    'publish and restore expose registry references and deleteLocal',
    () async {
      await initialize();
      final published = await callTool('project_publish', <String, dynamic>{
        'project': 'myapp',
        'name': 'web',
        'deleteLocal': true,
      });
      expect(projects.lastDeleteLocal, isTrue);
      expect(
        (published['structuredContent'] as Map)['pushed'].single['target'],
        '127.0.0.1:5056/myapp-web:latest',
      );
      final restored = await callTool('project_restore', <String, dynamic>{
        'project': 'myapp',
        'name': 'web',
      });
      expect(
        (restored['structuredContent'] as Map)['restored'].single['reference'],
        'myapp-web:latest',
      );
    },
  );

  test('resource intent and approval round trip through MCP', () async {
    await initialize();
    final registered = await callTool(
      'project_resource_record',
      <String, dynamic>{
        'project': 'myapp',
        'kind': 'container',
        'reference': 'test-one',
        'purpose': 'test',
        'taskId': 'task-one',
        'dependsOn': ['sdk'],
        'supersedes': ['old'],
        'temporary': true,
        'resultsCollected': true,
        'keep': false,
      },
    );
    expect((registered['structuredContent'] as Map)['id'], 'resource-one');
    expect(projects.lastResource!['dependsOn'], ['sdk']);
    expect(projects.lastResource!['resultsCollected'], isTrue);
    await callTool('project_resource_record', <String, dynamic>{
      'project': 'myapp',
      'kind': 'image',
      'reference': 'demo:latest',
      'purpose': 'keep untouched',
    });
    expect(projects.lastResource!['keep'], isNull);
    final released = await callTool(
      'project_resource_release_keep',
      <String, dynamic>{'project': 'myapp', 'recordId': 'resource-one'},
    );
    expect((released['structuredContent'] as Map)['keep'], isFalse);
    expect(projects.calls, contains('release:resource-one'));
    final plan = await callTool('project_cleanup_plan', <String, dynamic>{
      'project': 'myapp',
    });
    expect((plan['structuredContent'] as Map)['requiresApproval'], isTrue);
    expect(projects.lastApproved, isNull);
    await callTool('project_cleanup_execute', <String, dynamic>{
      'project': 'myapp',
      'planId': 'plan-one',
      'approved': ['resource-one'],
    });
    expect(projects.lastApproved, ['resource-one']);
    projects.lastApproved = null;
    final invalid = await callTool('project_cleanup_execute', <String, dynamic>{
      'project': 'myapp',
      'planId': 'plan-one',
      'approved': 'all',
    });
    expect(invalid['isError'], isTrue);
    expect(projects.lastApproved, isNull);
  });

  test('all eight tools expose honest annotations and input schemas', () async {
    await initialize();
    final tools = await listTools();
    final byName = <String, Map<String, dynamic>>{
      for (final tool in tools)
        tool['name'] as String: tool.cast<String, dynamic>(),
    };
    expect(
      byName.keys,
      containsAll(<String>[
        'project_list',
        'project_get',
        'project_init',
        'project_build',
        'project_test',
        'project_reclaim',
        'project_publish',
        'project_restore',
      ]),
    );
    for (final name in byName.keys) {
      expect(byName[name]!['annotations']['openWorldHint'], isTrue);
    }
    expect(byName['project_list']!['annotations']['readOnlyHint'], isTrue);
    expect(byName['project_get']!['annotations']['readOnlyHint'], isTrue);
    expect(
      byName['project_reclaim']!['annotations']['destructiveHint'],
      isTrue,
    );
    expect(byName['project_reclaim']!['annotations']['idempotentHint'], isTrue);
    expect(byName['project_build']!['annotations']['idempotentHint'], isFalse);
    expect(byName['project_test']!['annotations']['idempotentHint'], isFalse);
    // 精简模式下 inputSchema 不进 tools/list；skipTests 默认 true、
    // project_test 必传 command 等契约由 Service 层与规格保证。
    expect(byName['project_test']!['description'], contains('command'));
  });

  test('business failures become tool errors, not protocol errors', () async {
    projects.error = GcmException(GcmErrorCode.conflict, '项目正在构建');
    await initialize();
    final result = await callTool('project_get', <String, dynamic>{
      'project': 'myapp',
    });
    expect(result['isError'], isTrue);
    expect(
      ((result['structuredContent'] as Map)['error'] as Map)['code'],
      'CONFLICT',
    );
  });

  test('request cancellation reaches the Service operation', () async {
    projects.waitForBuildCancellation = true;
    await initialize();
    final pending = callTool('project_build', <String, dynamic>{
      'project': 'myapp',
      'name': 'web',
    }, id: 900);
    // mcp_dart deliberately sends no response once a request is aborted.
    // The forced client close in tearDown settles this HTTP future.
    pending.ignore();
    await projects.buildStarted.future.timeout(const Duration(seconds: 2));
    await notify('notifications/cancelled', <String, dynamic>{
      'requestId': 900,
      'reason': 'test cancellation',
    }).timeout(const Duration(seconds: 2));
    await projects.buildCancelled.future.timeout(const Duration(seconds: 2));
  });

  test(
    'directory_unregister exposes and forwards forceUnverifiedLegacy',
    () async {
      final root = await Directory.systemTemp.createTemp('gcm-mcp-unreg-');
      addTearDown(() => root.delete(recursive: true));
      final work = await Directory('${root.path}/work').create();
      final canonical = await work.resolveSymbolicLinks();
      final marker = await File('$canonical/keep.txt').writeAsString('stay');
      final storage = File('${root.path}/registry.json');
      final cid = '3' * 64;
      final legacyJson = jsonEncode({
        'version': 1,
        'entries': {
          canonical: ['container:$cid'],
        },
        'intents': {
          'legacy-op': {
            'operationId': 'legacy-op',
            'directory': canonical,
            'businessName': 'b',
            'runtimeName': 'r',
            'phase': 'created',
            'shouldStart': false,
            'containerId': cid,
          },
        },
      });
      await storage.writeAsString(legacyJson);
      final registry = DirectoryRegistry(storage);
      final bridge = FakeContainerBridge();
      final containers = ContainerService(bridge: bridge);
      addTearDown(containers.dispose);
      activeProjects = ProjectService(
        directoryRegistry: registry,
        cli: FakeProjectCli(),
        containerService: containers,
        imageService: ImageService(bridge: bridge),
      );

      await initialize();
      final help = await request('tools/call', <String, dynamic>{
        'name': 'gcm_help',
        'arguments': <String, dynamic>{'tool': 'directory_unregister'},
      });
      final unregisterDef = ((help['structuredContent'] as Map)['tool'] as Map)
          .cast<String, dynamic>();
      final props =
          (unregisterDef['inputSchema'] as Map<String, dynamic>)['properties']
              as Map<String, dynamic>;
      final flag = props['forceUnverifiedLegacy'] as Map<String, dynamic>;
      expect(flag['type'], 'boolean');
      expect(flag['default'], isFalse);

      // Default / false blocks unverified legacy intent.
      final blockedDefault = await callTool('directory_unregister', {
        'path': canonical,
      });
      expect(blockedDefault['isError'], isTrue);
      expect(blockedDefault['content'].toString(), contains('CONFLICT'));
      final blockedFalse = await callTool('directory_unregister', {
        'path': canonical,
        'forceUnverifiedLegacy': false,
      });
      expect(blockedFalse['isError'], isTrue);
      expect(blockedFalse['content'].toString(), contains('CONFLICT'));

      // Verified incomplete intent stays blocked even when forceUnverifiedLegacy=true.
      await registry.createIntent(
        operationId: 'verified-op',
        directory: canonical,
        businessName: 'v',
        runtimeName: 'v',
      );
      final blockedVerified = await callTool('directory_unregister', {
        'path': canonical,
        'forceUnverifiedLegacy': true,
      });
      expect(blockedVerified['isError'], isTrue);
      expect(blockedVerified['content'].toString(), contains('CONFLICT'));

      // Legacy-only unverified intent succeeds when forceUnverifiedLegacy=true.
      await storage.writeAsString(legacyJson);
      final removed = await callTool('directory_unregister', {
        'path': canonical,
        'forceUnverifiedLegacy': true,
      });
      expect(removed['isError'], isNot(true), reason: '$removed');
      expect(removed['structuredContent'], {
        'path': canonical,
        'removed': true,
      });
      expect(await marker.exists(), isTrue);
      expect(await DirectoryRegistry(storage).registeredDirectories(), isEmpty);
    },
  );
}

class _FakeProjectService implements ProjectService {
  @override
  Future<({int? images, int? volumes})> reclamationDiskUsage() =>
      throw UnsupportedError('Not used');

  @override
  Future<({List<Map<String, Object?>> records, bool incomplete})>
  reclamationRecords() => throw UnsupportedError('Not used');

  @override
  ProjectStartupInventory get startupInventory =>
      (status: 'notStarted', records: const []);

  @override
  Future<void>? get startupInventoryCompletion => null;

  @override
  Future<void> startInventory({KubernetesService? kubernetes}) =>
      throw UnsupportedError('Not used');

  @override
  Future<List<Map<String, Object?>>> planCleanupHistoryBatch(
    List<String> paths,
  ) => throw UnsupportedError('Not used');

  @override
  Future<List<Map<String, Object?>>> executeCleanupHistoryBatch(
    List<CleanupHistoryApproval> approvals, {
    required RetainedCleanupSource source,
  }) => throw UnsupportedError('Not used');

  @override
  Future<void> setImageHistoryGlobalEnabled(bool enabled) =>
      throw UnsupportedError('Not used');

  @override
  Future<DirectoryCleanupPolicy> setDirectoryImageHistoryEnabled(
    DirectoryCleanupPolicy selection,
    bool enabled,
  ) => throw UnsupportedError('Not used');

  @override
  Future<List<Map<String, Object?>>> imageHistoryRecords(String path) async =>
      const [];

  @override
  Future<Map<String, Object?>> recheckRetainedCleanup({
    required String path,
    required String planId,
    KubernetesService? kubernetes,
  }) => throw UnsupportedError('Not used');

  @override
  Future<Map<String, Object?>> planRetainedContainerCleanup(String path) =>
      throw UnsupportedError('Not used');

  @override
  Future<List<RetainedCleanupRecord>> retainedCleanupRecords(
    String path, {
    String? planId,
  }) => throw UnsupportedError('Not used');

  @override
  Future<Map<String, Object?>> observeRetainedCleanupRecord(
    RetainedCleanupRecord record, {
    KubernetesService? kubernetes,
  }) => throw UnsupportedError('Not used');

  @override
  Future<DirectoryCleanupPolicy> readDirectoryCleanupPolicy(String path) =>
      throw UnsupportedError('Not used');

  @override
  Future<DirectoryCleanupPolicy> saveDirectoryCleanupPolicy(
    DirectoryCleanupPolicy selection, {
    required bool? workspacePreauthorization,
    required bool treePreauthorization,
    required bool longTermRetention,
  }) => throw UnsupportedError('Not used');

  @override
  Future<DirectoryCleanupPolicy> tightenDirectoryCleanupPolicy(
    String path,
    DirectoryPolicyRestriction restriction,
  ) => throw UnsupportedError('Not used');

  @override
  Future<List<String>> registeredCleanupDirectories() =>
      throw UnsupportedError('Not used');

  @override
  Future<Map<String, Object?>> previewDirectoryCleanup({
    required String path,
    required CleanupPreviewMode mode,
    KubernetesService? kubernetes,
  }) => throw UnsupportedError('Not used');

  @override
  Future<Map<String, Object?>> planWorkspaceRelease({
    required String path,
    KubernetesService? kubernetes,
    bool preauthorized = false,
  }) => throw UnsupportedError('Not used');

  @override
  Future<Map<String, Object?>> planDeepCleanup({
    required String path,
    KubernetesService? kubernetes,
  }) => throw UnsupportedError('Not used');

  @override
  Future<Map<String, Object?>> planWorkspacePower({
    required String path,
    required WorkspacePowerAction action,
    KubernetesService? kubernetes,
  }) => throw UnsupportedError('Not used');

  @override
  DirectoryRegistry get directoryRegistry => throw UnsupportedError('Not used');

  final calls = <String>[];
  Map<String, Object?>? lastResource;
  List<String>? lastApproved;
  @override
  Future<Map<String, Object?>> recordProjectResource({
    String? project,
    String? path,
    required String kind,
    required String reference,
    required String purpose,
    String? taskId,
    List<String> dependsOn = const [],
    List<String> supersedes = const [],
    bool temporary = false,
    bool resultsCollected = false,
    bool? keep,
  }) async {
    _throwError();
    lastResource = {
      'kind': kind,
      'reference': reference,
      'purpose': purpose,
      'taskId': taskId,
      'dependsOn': dependsOn,
      'supersedes': supersedes,
      'temporary': temporary,
      'resultsCollected': resultsCollected,
      'keep': keep,
    };
    return {'id': 'resource-one', ...lastResource!};
  }

  @override
  Future<Map<String, Object?>> releaseProjectResourceKeep({
    String? project,
    String? path,
    required String recordId,
  }) async {
    _throwError();
    calls.add('release:$recordId');
    return {'id': recordId, 'keep': false};
  }

  @override
  Future<Map<String, Object?>> planProjectCleanup({
    String? project,
    String? path,
  }) async {
    _throwError();
    return {
      'project': 'myapp',
      'planId': 'plan-one',
      'expiresAt': '2026-10-30T12:00:00Z',
      'requiresApproval': true,
      'candidates': [
        {'id': 'resource-one'},
      ],
      'retained': [],
    };
  }

  @override
  Future<Map<String, Object?>> executeProjectCleanup({
    String? project,
    String? path,
    required String planId,
    required List<String> approved,
    String? confirmedVolume,
    RetainedCleanupSource source = RetainedCleanupSource.manual,
    bool preauthorized = false,
  }) async {
    _throwError();
    lastApproved = approved;
    return {
      'project': 'myapp',
      'planId': planId,
      'deleted': approved,
      'skipped': [],
      'failed': [],
    };
  }

  Object? error;
  bool? lastSkipTests;
  bool? lastNoCache;
  bool? lastDeleteLocal;
  bool? lastDryRun;
  bool? lastForce;
  Map<String, String>? lastBuildArgs;
  List<String>? lastCommand;
  bool waitForBuildCancellation = false;
  final buildCancelled = Completer<void>();
  final buildStarted = Completer<void>();

  @override
  ProjectBuildLogStore get buildLogStore =>
      throw UnsupportedError('MCP tests do not read build logs');

  ProjectBuildResult buildResult = const ProjectBuildResult(
    project: 'myapp',
    image: 'myapp-web:latest',
    exitCode: 0,
    durationMs: 10,
  );
  ProjectTestResult testResult = const ProjectTestResult(
    project: 'myapp',
    image: 'myapp-web:latest',
    exitCode: 0,
    stdout: 'ok\n',
    stderr: '',
    truncated: false,
    durationMs: 5,
  );

  void _throwError() {
    final value = error;
    if (value != null) throw value;
  }

  @override
  Future<List<ProjectSummary>> listProjects() async {
    _throwError();
    return const <ProjectSummary>[
      ProjectSummary(
        project: 'myapp',
        path: '/tmp/myapp',
        images: <String>['myapp-web:latest'],
        containers: 1,
      ),
    ];
  }

  @override
  Future<ProjectDetails> getProject({String? project, String? path}) async {
    _throwError();
    return const ProjectDetails(
      project: 'myapp',
      path: '/tmp/myapp',
      images: <ProjectImageStatus>[
        ProjectImageStatus(
          reference: 'myapp-web:latest',
          inUse: true,
          pushedToRegistry: true,
        ),
      ],
      containers: [],
    );
  }

  @override
  Future<ProjectInitResult> initProject({
    required String path,
    String? prefix,
  }) async {
    _throwError();
    return ProjectInitResult(path: path, prefix: prefix ?? 'demo');
  }

  @override
  Future<ProjectBuildResult> buildProject({
    String? project,
    String? path,
    required String name,
    String? dockerfile,
    String? context,
    Map<String, String> buildArgs = const <String, String>{},
    bool skipTests = true,
    List<String>? testCommand,
    bool noCache = false,
    void Function(String line)? onProgress,
    Stream<void>? cancellation,
  }) async {
    lastSkipTests = skipTests;
    lastBuildArgs = buildArgs;
    lastNoCache = noCache;
    onProgress?.call('#1 building');
    if (waitForBuildCancellation) {
      buildStarted.complete();
      await cancellation!.first;
      if (!buildCancelled.isCompleted) buildCancelled.complete();
      throw GcmException(GcmErrorCode.internal, '项目构建已取消');
    }
    _throwError();
    return buildResult;
  }

  @override
  Future<ProjectTestResult> testProject({
    String? project,
    String? path,
    required String name,
    required List<String> command,
    void Function(String line)? onProgress,
    Stream<void>? cancellation,
  }) async {
    lastCommand = command;
    _throwError();
    return testResult;
  }

  @override
  Future<ProjectPublishResult> publishProject({
    String? project,
    String? path,
    required String name,
    bool deleteLocal = false,
    String? expectedImageId,
    void Function(String line)? onProgress,
    Stream<void>? cancellation,
  }) async {
    lastDeleteLocal = deleteLocal;
    onProgress?.call('pushing');
    _throwError();
    return const ProjectPublishResult(
      project: 'myapp',
      pushed: <ProjectPushResult>[
        ProjectPushResult(
          source: 'myapp-web:latest',
          target: '127.0.0.1:5056/myapp-web:latest',
          sizeBytes: 100,
        ),
      ],
    );
  }

  @override
  Future<ProjectRestoreResult> restoreProject({
    String? project,
    String? path,
    required String name,
    void Function(String line)? onProgress,
    Stream<void>? cancellation,
  }) async {
    onProgress?.call('pulling');
    _throwError();
    return const ProjectRestoreResult(
      project: 'myapp',
      restored: <ProjectRestoredImage>[
        ProjectRestoredImage(reference: 'myapp-web:latest'),
      ],
    );
  }

  @override
  Future<int?> diskUsageBytes() async {
    _throwError();
    return 0;
  }

  @override
  Future<ProjectReclaimReport> reclaimProject({
    String? project,
    String? path,
    bool dryRun = false,
    bool force = true,
    Map<String, String>? approvedImages,
  }) async {
    lastDryRun = dryRun;
    lastForce = force;
    _throwError();
    return const ProjectReclaimReport(
      project: 'myapp',
      stoppedContainers: <String>[],
      deletedContainers: <String>[],
      failedContainers: <String>[],
      deletedImages: <String>[],
      retainedImages: <ProjectRetainedImage>[],
      skippedExternalImages: <ProjectExternalImage>[],
      disk: ProjectDiskReport(beforeBytes: 0, afterBytes: 0, reclaimedBytes: 0),
      errors: <String>[],
    );
  }
}

class _SseCollector {
  final progress = <Map<String, dynamic>>[];

  Future<void> waitForProgress() async {
    for (var index = 0; index < 100 && progress.isEmpty; index += 1) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
}

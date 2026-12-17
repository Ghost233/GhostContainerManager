import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/settings/mcp_settings_controller.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/mount_service.dart';
import 'package:ghost_container_manager/services/network_service.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';
import 'package:ghost_container_manager/services/registry_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';

import '../support/kubernetes_fixture.dart';
import '../support/kubernetes_joint_fixture.dart';

/// Minimal ProjectCli fake for wiring tests (T7 logic is covered by its own
/// suites; here we only need construction to succeed).
class _FakeProjectCli implements ProjectCli {
  @override
  Future<BridgeCommandResult> run(List<String> args, {Duration? timeout}) =>
      Future.value(
        const BridgeCommandResult(exitCode: 0, stdout: '', stderr: ''),
      );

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

class _WorkspaceKubernetesService extends KubernetesService {
  _WorkspaceKubernetesService({required super.open, super.directoryRegistry});

  final starts = <({String directory, List<String> files, String? targetId})>[];

  @override
  Future<
    ({
      KubernetesTarget target,
      KubernetesNamespace namespace,
      List<KubernetesResource> resources,
      Map<String, Object?>? previewRollout,
    })
  >
  startWorkspaceServices({
    required String directory,
    required List<String> files,
    String? expectedTargetId,
    String? expectedNamespaceUid,
    Map<String, String> observedNamespaceUids = const {},
  }) async {
    if (directory != '/工程/工作区') {
      return super.startWorkspaceServices(
        directory: directory,
        files: files,
        expectedTargetId: expectedTargetId,
        expectedNamespaceUid: expectedNamespaceUid,
      );
    }
    starts.add((
      directory: directory,
      files: files,
      targetId: expectedTargetId,
    ));
    return (
      previewRollout: null,
      target: KubernetesTarget(
        context: 'fixture-local',
        server: Uri.parse('https://127.0.0.1:16443'),
        id: 'cluster-uid',
      ),
      namespace: KubernetesNamespace(
        'workspace',
        'workspace-uid',
        'Active',
        KubernetesOwnership.workspace(directory),
      ),
      resources: const [
        KubernetesResource(
          kind: KubernetesKind.deployment,
          name: 'web',
          uid: 'web-uid',
          owners: [],
        ),
        KubernetesResource(
          kind: KubernetesKind.service,
          name: 'web',
          uid: 'web-service-uid',
          owners: [],
        ),
      ],
    );
  }
}

class _InvalidPageSession implements KubernetesReadSession {
  _InvalidPageSession(this.fixture);
  final KubernetesFixture fixture;
  @override
  KubernetesTarget get target => fixture.target;
  @override
  Future<Map<String, dynamic>> get(String path) async {
    final page = await fixture.get(path);
    if (Uri.parse(path).path == '/api/v1/namespaces') {
      page['metadata'] = {'continue': 42};
    }
    return page;
  }

  @override
  void close() => fixture.close();
}

class _NamespaceRaceCluster extends JointTestCluster {
  final registrationReadStarted = Completer<void>();
  final releaseRegistrationRead = Completer<void>();
  var namespaceReads = 0;
  void Function()? afterSharedRead;
  Future<void> Function()? beforeSharedRead;

  @override
  Future<Map<String, dynamic>> get(String path) async {
    if (path == '/api/v1/namespaces/race' && ++namespaceReads == 1) {
      registrationReadStarted.complete();
      await releaseRegistrationRead.future;
    }
    if (path == '/api/v1/namespaces/shared') await beforeSharedRead?.call();
    final result = await super.get(path);
    if (path == '/api/v1/namespaces/shared') {
      final callback = afterSharedRead;
      afterSharedRead = null;
      if (callback != null) {
        final snapshot = jsonDecode(jsonEncode(result)) as Map<String, dynamic>;
        callback();
        return snapshot;
      }
    }
    return result;
  }
}

/// P2 full-wiring evidence: with every service domain handed to
/// [GcmMcpServer], `tools/list` exposes the complete v1 surface
/// (system/container/image/mount/network/compose), and the settings
/// controller starts the server on launch when enabled.
void main() {
  late FakeContainerBridge bridge;
  late SystemService systemService;
  late ContainerService containerService;
  late ImageService imageService;
  late MountService mountService;
  late NetworkService networkService;
  late ComposeService composeService;
  late ProjectService projectService;
  late RegistryService registryService;

  setUp(() {
    bridge = FakeContainerBridge();
    systemService = SystemService(bridge: bridge);
    containerService = ContainerService(bridge: bridge);
    imageService = ImageService(bridge: bridge);
    mountService = MountService(containerService: containerService);
    networkService = NetworkService(
      bridge: bridge,
      containerService: containerService,
    );
    composeService = ComposeService(
      bridge: bridge,
      containerService: containerService,
    );
    projectService = ProjectService(
      cli: _FakeProjectCli(),
      containerService: containerService,
      imageService: imageService,
      cleanup: ProjectCleanup(
        containers: containerService,
        images: imageService,
      ),
    );
    registryService = RegistryService(
      containers: containerService,
      images: imageService,
      cli: _FakeProjectCli(),
    );
  });

  GcmMcpServer makeServer(KubernetesService kubernetes) => GcmMcpServer(
    kubernetesService: kubernetes,
    systemService: systemService,
    containerService: containerService,
    imageService: imageService,
    mountService: mountService,
    networkService: networkService,
    composeService: composeService,
    projectService: projectService,
    registryService: registryService,
    port: 0,
    enableJsonResponse: true,
  );

  test(
    'tools/list exposes two tools and gcm_help catalogs all business tools',
    () async {
      final reads = <String>[];
      final fixture = KubernetesFixture(onGet: reads.add);
      final temporary = await (await Directory(
        '.tooling',
      ).create(recursive: true)).createTemp('gcm-public-mcp-');
      addTearDown(() => temporary.delete(recursive: true));
      final directory = await temporary.resolveSymbolicLinks();
      final storage = File('$directory/registry.json');
      final registry = DirectoryRegistry(storage);
      await registry.registerKubernetesNamespace(
        directory,
        fixture.target.id,
        'workspace-uid',
      );
      final initialRegistry = await storage.readAsString();
      KubernetesReadSession session = fixture;
      Completer<void>? sessionOpened;
      Future<void> Function()? beforeOpen;
      var unavailable = false;
      var malformedPage = false;
      var targetOpens = 0;
      final kubernetes = _WorkspaceKubernetesService(
        open: () async {
          targetOpens++;
          final pause = beforeOpen;
          beforeOpen = null;
          await pause?.call();
          if (unavailable) {
            throw const GcmException(
              GcmErrorCode.runtimeUnavailable,
              '远程或无法核实为本机的 Kubernetes 目标不受支持。',
            );
          }
          sessionOpened?.complete();
          return malformedPage ? _InvalidPageSession(fixture) : session;
        },
        directoryRegistry: registry,
      );
      final server = makeServer(kubernetes);
      await server.start();
      addTearDown(server.stop);

      final http = HttpClient();
      addTearDown(http.close);

      Future<(Map<String, dynamic>?, String?, String?)> rpc(
        Map<String, dynamic> message, {
        String? sessionId,
        String? protocolVersion,
      }) async {
        final request = await http.postUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
        );
        request.headers
          ..set('content-type', 'application/json')
          ..set('accept', 'application/json, text/event-stream');
        if (sessionId != null) request.headers.set('mcp-session-id', sessionId);
        if (protocolVersion != null) {
          request.headers.set('mcp-protocol-version', protocolVersion);
        }
        request.add(utf8.encode(jsonEncode(message)));
        final response = await request.close();
        final body = await utf8.decoder.bind(response).join();
        return (
          body.trim().isEmpty ? null : jsonDecode(body) as Map<String, dynamic>,
          response.headers.value('mcp-session-id'),
          response.headers.value('mcp-protocol-version'),
        );
      }

      final (initBody, sessionId, _) = await rpc(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'initialize',
        'params': <String, dynamic>{
          'protocolVersion': '2025-06-18',
          'capabilities': <String, dynamic>{},
          'clientInfo': <String, dynamic>{
            'name': 'wiring-test',
            'version': '0.0.0',
          },
        },
      });
      expect(initBody?['result'], isNotNull);
      final initialization = initBody!['result'] as Map<String, dynamic>;
      final negotiatedVersion = initialization['protocolVersion'] as String?;
      expect(
        initialization['instructions'],
        allOf(<Matcher>[
          contains('after failure or cancellation'),
          contains('kubernetes_workspace_test_status'),
          contains('kubernetes_resource_list'),
          contains('kubernetes_workload_scale'),
          contains('gcm_query'),
          contains('workspaceAction: pause'),
          contains('Tier A'),
          contains('Tier B'),
          contains('Tier C'),
          isNot(contains('docker compose config')),
        ]),
      );

      // notifications/initialized（必须先于 tools/list）。
      await rpc(
        <String, dynamic>{
          'jsonrpc': '2.0',
          'method': 'notifications/initialized',
        },
        sessionId: sessionId,
        protocolVersion: negotiatedVersion,
      );

      final (listBody, _, _) = await rpc(
        <String, dynamic>{'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
        sessionId: sessionId,
        protocolVersion: negotiatedVersion,
      );
      final tools = (listBody?['result'] as Map)['tools'] as List;
      final names = tools.map((t) => (t as Map)['name'] as String).toSet();
      // 精简注册模式：tools/list 暴露 gcm_help、gcm_query 与 gcm_call。
      expect(names, <String>{'gcm_help', 'gcm_query', 'gcm_call'});

      final (helpBody, _, _) = await rpc(
        <String, dynamic>{
          'jsonrpc': '2.0',
          'id': 3,
          'method': 'tools/call',
          'params': <String, dynamic>{
            'name': 'gcm_help',
            'arguments': <String, dynamic>{},
          },
        },
        sessionId: sessionId,
        protocolVersion: negotiatedVersion,
      );
      final structured =
          (helpBody?['result'] as Map)['structuredContent']
              as Map<String, dynamic>;
      final domains = structured['domains'] as Map<String, dynamic>;
      final catalogNames = <String>{
        for (final domainTools in domains.values)
          for (final tool in domainTools as List)
            (tool as Map)['name'] as String,
      };

      const expected = {
        'system_status',
        'system_start',
        'system_stop',
        'system_df',
        'system_info',
        'system_context_list',
        'system_prune',
        'system_builder_prune',
        'container_list',
        'container_inspect',
        'container_logs',
        'container_stats',
        'container_create',
        'container_start',
        'container_stop',
        'container_restart',
        'container_delete',
        'container_kill',
        'container_exec',
        'container_pause',
        'container_unpause',
        'container_rename',
        'container_cp',
        'container_prune',
        'container_top',
        'container_diff',
        'image_list',
        'image_inspect',
        'image_delete',
        'image_delete_audit',
        'image_pull',
        'image_save',
        'image_load',
        'image_archive_checksum',
        'image_build',
        'image_tag',
        'image_push',
        'image_history',
        'image_prune',
        'image_deletion_audit',
        'mount_list',
        'mount_inspect',
        'mount_volume_list',
        'mount_volume_create',
        'mount_volume_inspect',
        'mount_volume_delete',
        'mount_volume_prune',
        'network_list',
        'network_get',
        'network_create',
        'network_delete',
        'network_connect',
        'network_disconnect',
        'network_prune',
        'compose_list',
        'compose_events',
        'compose_config',
        'compose_up',
        'compose_run',
        'compose_task_status',
        'compose_task_wait',
        'compose_task_cancel',
        'compose_exec',
        'compose_logs',
        'compose_stop',
        'compose_down',
        'compose_detect',
        'compose_build',
        'compose_pull',
        'compose_restart',
        'compose_ps',
        'compose_task_list',
        'project_list',
        'project_get',
        'project_init',
        'project_build',
        'project_test',
        'project_reclaim',
        'project_resource_record',
        'project_cleanup_policy',
        'project_cleanup_policy_tighten',
        'project_cleanup_plan',
        'project_cleanup_execute',
        'project_cleanup_history_batch_plan',
        'project_cleanup_history_batch_execute',
        'project_cleanup_records',
        'project_startup_inventory',
        'project_cleanup_recheck',
        'project_resource_release_keep',
        'project_publish',
        'project_restore',
        'project_cleanup_preview',
        'directory_list',
        'directory_register',
        'directory_unregister',
        'resource_protection_list',
        'project_image_history',
        'project_build_logs',
        'registry_status',
        'registry_start',
        'registry_stop',
        'kubernetes_namespace_list',
        'kubernetes_namespace_register_public',
        'kubernetes_namespace_unregister_public',
        'kubernetes_resource_list',
        'kubernetes_workspace_services_start',
        'kubernetes_joint_test_bind',
        'kubernetes_joint_test_list',
        'kubernetes_joint_test_status',
        'kubernetes_workspace_test_start',
        'kubernetes_workspace_test_status',
        'kubernetes_workspace_test_logs',
        'kubernetes_workspace_test_cancel',
        'kubernetes_pod_logs',
        'kubernetes_event_list',
        'kubernetes_resource_get',
        'kubernetes_workload_scale',
        'kubernetes_workload_restart',
        'kubernetes_resource_delete',
        'kubernetes_terminal_pods_cleanup',
        'kubernetes_joint_test_unbind',
        'kubernetes_joint_test_delete',
        'kubernetes_workspace_test_abandon',
        'kubernetes_namespace_unregister_stale',
      };
      expect(
        catalogNames,
        hasLength(expected.length),
        reason: 'catalog: $catalogNames',
      );

      expect(
        catalogNames,
        expected,
        reason:
            'missing: ${expected.difference(catalogNames)}; '
            'unexpected: ${catalogNames.difference(expected)}',
      );
      expect(structured['totalTools'], expected.length);
      var nextRpcId = 4;
      Future<Map> call(String name, Map<String, Object?> arguments) async {
        final (body, _, _) = await rpc(
          {
            'jsonrpc': '2.0',
            'id': nextRpcId++,
            'method': 'tools/call',
            'params': {'name': name, 'arguments': arguments},
          },
          sessionId: sessionId,
          protocolVersion: negotiatedVersion,
        );
        return (body!['result'] as Map)['structuredContent'] as Map;
      }

      Future<Map> query(String tool, Map<String, Object?> arguments) =>
          call('gcm_call', {'tool': tool, 'arguments': arguments});
      final help = await call('gcm_help', {'domain': 'kubernetes'});
      expect(help['totalTools'], 23);
      final cancelHelp = await call('gcm_help', {
        'tool': 'kubernetes_workspace_test_cancel',
      });
      final cancelDefinition = cancelHelp['tool'] as Map;
      expect(
        cancelDefinition['annotations'],
        containsPair('destructiveHint', true),
      );
      expect(cancelDefinition['inputSchema']['required'], [
        'directory',
        'runId',
      ]);
      // Starting a test can reclaim an earlier result. Status and logs also
      // reconcile the durable run record, so neither is read-only.
      for (final (tool, destructive, guidance) in [
        ('kubernetes_workspace_test_start', true, '按轮次核对结果和回收状态'),
        ('kubernetes_workspace_test_status', false, 'accepted 和 deleting 仍在处理'),
        ('kubernetes_workspace_test_logs', false, null),
      ]) {
        final definition =
            (await call('gcm_help', {'tool': tool}))['tool'] as Map;
        expect(definition['annotations']['readOnlyHint'], false, reason: tool);
        expect(
          definition['annotations']['destructiveHint'],
          destructive,
          reason: tool,
        );
        if (guidance != null) {
          expect(definition['description'], contains(guidance), reason: tool);
        }
      }
      const startTool = 'kubernetes_workspace_services_start';
      final startHelp = await call('gcm_help', {'tool': startTool});
      final startDefinition = startHelp['tool'] as Map;
      expect(
        startDefinition['description'],
        allOf(contains('ErrImageNeverPull'), contains('Deployment 归属')),
      );
      expect(
        startDefinition['annotations'],
        containsPair('readOnlyHint', false),
      );
      expect(
        startDefinition['annotations'],
        containsPair('destructiveHint', false),
      );
      expect(startDefinition['inputSchema']['required'], [
        'directory',
        'files',
      ]);
      const sampleDirectory = '/工程/工作区';
      const files = [
        '$sampleDirectory/deployment.yaml',
        '$sampleDirectory/service.yaml',
      ];
      final invalidStart = await query(startTool, {
        'directory': sampleDirectory,
        'files': [],
      });
      expect(invalidStart['error']['code'], 'INVALID_ARGUMENT');
      expect(kubernetes.starts, isEmpty);
      final started = await query(startTool, {
        'directory': sampleDirectory,
        'files': files,
        'targetId': 'cluster-uid',
      });
      final start = kubernetes.starts.single;
      expect(start.directory, sampleDirectory);
      expect(start.files, files);
      expect(start.targetId, 'cluster-uid');
      expect(started['target'], containsPair('id', 'cluster-uid'));
      expect(started['namespace'], containsPair('uid', 'workspace-uid'));
      expect(started['namespace']['ownership'], {
        'category': 'workspace',
        'workspacePath': sampleDirectory,
      });
      expect(
        {
          for (final resource in started['resources'] as List)
            resource['kind']: resource['uid'],
        },
        {'Deployment': 'web-uid', 'Service': 'web-service-uid'},
      );
      final startedWithoutTarget = await query(startTool, {
        'directory': sampleDirectory,
        'files': files,
      });
      expect(startedWithoutTarget['target'], started['target']);
      expect(kubernetes.starts.last.targetId, isNull);
      final detail = await call('gcm_help', {
        'tool': 'kubernetes_namespace_list',
      });
      expect(detail['tool']['annotations'], containsPair('readOnlyHint', true));
      expect(
        detail['tool']['annotations'],
        containsPair('destructiveHint', false),
      );
      final invalid = await query('kubernetes_namespace_list', {'limit': 501});
      expect(invalid['error']['code'], 'INVALID_ARGUMENT');
      expect(reads, isEmpty);
      final first = await query('kubernetes_namespace_list', {'limit': 2});
      expect(first['total'], 4);
      expect(first['returned'], 2);
      expect(first['hasMore'], true);
      expect(first['nextOffset'], 2);
      expect(first['target']['id'], 'cluster-uid');
      expect((first['namespaces'] as List).map((item) => item['name']), [
        'external',
        'kube-system',
      ]);
      expect(first['namespaces'][0]['ownership']['category'], 'unassociated');
      expect(first['namespaces'][1]['ownership']['category'], 'system');
      final second = await query('kubernetes_namespace_list', {
        'limit': 2,
        'offset': 2,
      });
      expect(second['namespaces'][0]['ownership']['category'], 'unassociated');
      expect(second['namespaces'][1]['ownership']['category'], 'workspace');
      expect(second['namespaces'][1]['ownership']['workspacePath'], directory);
      expect(second['hasMore'], false);
      expect(second['nextOffset'], isNull);
      expect(await storage.readAsString(), initialRegistry);
      final objects = await query('kubernetes_resource_list', {
        'namespace': 'workspace',
        'namespaceUid': 'workspace-uid',
        'targetId': 'cluster-uid',
      });
      final byName = {
        for (final item in objects['resources'] as List) item['name']: item,
      };
      expect(
        byName['web-rs']['ownerReferences'].single['uid'],
        byName['web']['uid'],
      );
      expect(
        byName['web-pod']['ownerReferences'].single['uid'],
        byName['web-rs']['uid'],
      );
      expect(byName['web-pod']['ready'], true);
      expect(byName['test-pod']['phase'], 'Succeeded');
      expect(byName['web-pod']['testRecordState'], isNull);
      expect(byName['test-pod']['testRecordState'], 'pendingIdentification');
      expect(
        byName['replacement-orphan']['testRecordState'],
        'pendingIdentification',
      );
      expect(
        byName['older-replica-pod']['testRecordState'],
        'pendingIdentification',
      );
      expect(
        byName['test-pod']['ownerReferences'].single['uid'],
        byName['tests']['uid'],
      );
      final conflict = await query('kubernetes_resource_list', {
        'namespace': 'workspace',
        'namespaceUid': 'replaced-namespace',
      });
      expect(conflict['error']['code'], 'CONFLICT');
      final beforeRejectedTarget = reads.length;
      unavailable = true;
      final targetError = await query('kubernetes_namespace_list', {});
      expect(targetError['error']['code'], 'RUNTIME_UNAVAILABLE');
      expect(targetError['error']['message'], contains('远程或无法核实为本机'));
      expect(reads, hasLength(beforeRejectedTarget));
      expect(fixture.closes, 4);
      unavailable = false;
      malformedPage = true;
      final invalidPage = await query('kubernetes_namespace_list', {});
      expect(invalidPage['error']['code'], 'RUNTIME_UNAVAILABLE');
      malformedPage = false;

      unavailable = false;
      final cluster = _NamespaceRaceCluster()
        ..targetId = fixture.target.id
        ..namespace('shared', 'shared-uid')
        ..namespace('workspace', 'workspace-uid')
        ..namespace('kube-system', 'kube-system-uid')
        ..namespace('race', 'race-uid')
        ..service('shared', 'shared-service-uid')
        ..endpoints['shared'] = JointTestCluster().slice(
          'shared',
          'shared-service-uid',
        );
      session = cluster;
      const register = 'kubernetes_namespace_register_public';
      final registerHelp = await call('gcm_help', {'tool': register});
      expect(registerHelp['tool']['annotations']['readOnlyHint'], false);
      const shared = {
        'targetId': 'cluster-uid',
        'namespace': 'shared',
        'namespaceUid': 'shared-uid',
      };
      expect(
        (await query(register, {'namespace': 'shared'}))['error']['code'],
        'INVALID_ARGUMENT',
      );
      for (final rejected in [
        {...shared, 'targetId': 'stale-target'},
        {...shared, 'namespaceUid': 'stale-uid'},
        {...shared, 'namespace': 'workspace', 'namespaceUid': 'workspace-uid'},
        {
          ...shared,
          'namespace': 'kube-system',
          'namespaceUid': 'kube-system-uid',
        },
      ]) {
        expect((await query(register, rejected))['error']['code'], 'CONFLICT');
      }
      expect(await storage.readAsString(), initialRegistry);
      final bindingArgs = {
        ...shared,
        'group': 'shared-dependency',
        'service': 'api',
      };
      final previous = await query('kubernetes_joint_test_bind', bindingArgs);
      expect(previous['members'][0]['ownership'], 'unassociated');
      Future<Map> sharedMemberStatus() async {
        final status = await query('kubernetes_joint_test_status', {
          'group': bindingArgs['group'],
        });
        return (status['members'] as List).single as Map;
      }

      expect((await sharedMemberStatus())['state'], 'ready');
      const unregister = 'kubernetes_namespace_unregister_public';
      Future<Map> statusDuringOwnershipChange(
        String tool,
        String resultField,
      ) async {
        final opened = Completer<void>();
        final resume = Completer<void>();
        beforeOpen = () async {
          opened.complete();
          await resume.future;
        };
        final status = sharedMemberStatus();
        try {
          await opened.future.timeout(const Duration(seconds: 5));
          expect((await query(tool, shared))[resultField], isNotNull);
        } finally {
          resume.complete();
        }
        return status;
      }

      final whileRegistering = await statusDuringOwnershipChange(
        register,
        'namespace',
      );
      final whileUnregistering = await statusDuringOwnershipChange(
        unregister,
        'namespaceUid',
      );
      expect(
        [whileRegistering, whileUnregistering],
        [
          {
            ...(previous['members'][0] as Map),
            'ownership': 'public',
            'state': 'ready',
            'reason': 'ready',
          },
          {
            ...(previous['members'][0] as Map),
            'state': 'ready',
            'reason': 'ready',
          },
        ],
      );
      final beforeRegister = await storage.readAsString();
      final opensBeforeChurn = targetOpens;
      beforeOpen = () async {
        expect((await query(register, shared))['namespace'], isNotNull);
        beforeOpen = () async {
          expect(
            (await query(unregister, shared))['namespaceUid'],
            'shared-uid',
          );
        };
      };
      final duringChurn = await sharedMemberStatus().timeout(
        const Duration(seconds: 5),
      );
      expect(duringChurn['ownership'], 'unassociated');
      expect(duringChurn['reason'], 'observationUnavailable');
      // Two status observations, two opens for registration, one for removal.
      expect(targetOpens - opensBeforeChurn, 5);
      expect(await storage.readAsString(), beforeRegister);
      final verifying = Completer<void>();
      final interruptVerification = Completer<void>();
      var sharedReads = 0;
      cluster.beforeSharedRead = () async {
        if (++sharedReads != 2) return;
        verifying.complete();
        await interruptVerification.future;
        throw const GcmException(
          GcmErrorCode.timeout,
          'verification interrupted',
        );
      };
      final interrupted = query(register, shared);
      try {
        await verifying.future.timeout(const Duration(seconds: 5));
        expect(await storage.readAsString(), beforeRegister);
        final member = await sharedMemberStatus();
        expect(member['ownership'], 'unassociated');
        expect(member['state'], 'ready');
      } finally {
        cluster.beforeSharedRead = null;
        interruptVerification.complete();
        expect((await interrupted)['error']['code'], 'TIMEOUT');
      }
      expect(await storage.readAsString(), beforeRegister);
      for (final change in <void Function()>[
        () => cluster.namespaces.remove('shared'),
        () => cluster.namespace('shared', 'replaced-during-register'),
        () => cluster.namespaces['shared']!['status']['phase'] = 'Terminating',
        () => cluster.targetId = 'other-during-register',
      ]) {
        cluster.afterSharedRead = change;
        expect((await query(register, shared))['error']?['code'], 'CONFLICT');
        expect(await storage.readAsString(), beforeRegister);
        cluster.namespace('shared', 'shared-uid');
        cluster.targetId = fixture.target.id;
      }
      final registered = await query(register, shared);
      expect(registered['namespace']['ownership']['category'], 'public');
      final publicRegistry = await storage.readAsString();
      expect(jsonDecode(publicRegistry)['version'], 6);
      cluster.afterSharedRead = () => cluster.namespaces.remove('shared');
      expect((await query(register, shared))['error']['code'], 'CONFLICT');
      expect(await storage.readAsString(), publicRegistry);
      cluster.namespace('shared', 'shared-uid');
      expect(await query(register, shared), registered);
      expect(await storage.readAsString(), publicRegistry);
      final reopened = KubernetesService(
        open: () async => cluster,
        directoryRegistry: DirectoryRegistry(storage),
      );
      addTearDown(reopened.dispose);
      Future<KubernetesOwnershipKind> reopenedSharedOwnership() async =>
          (await reopened.listNamespaces()).namespaces
              .singleWhere((item) => item.name == 'shared')
              .ownership
              .kind;
      expect(await reopenedSharedOwnership(), KubernetesOwnershipKind.public);
      final binding = await query('kubernetes_joint_test_bind', bindingArgs);
      expect(binding['members'][0]['ownership'], 'public');
      expect(await sharedMemberStatus(), {
        ...(previous['members'][0] as Map),
        'ownership': 'public',
        'state': 'ready',
        'reason': 'ready',
      });
      final manifest = File('$directory/service.yaml');
      Future<void> prepareService(String namespace) =>
          manifest.writeAsString('''apiVersion: v1
kind: Service
metadata: {name: api, namespace: $namespace}
spec: {ports: [{port: 80}]}
''');
      await prepareService('shared');
      final realStart = {
        'directory': directory,
        'files': [manifest.path],
      };
      expect((await query(startTool, realStart))['error']['code'], 'CONFLICT');
      final job = await File('$directory/job.yaml').writeAsString('''
apiVersion: batch/v1
kind: Job
metadata: {name: check, namespace: shared}
spec:
  template:
    spec:
      restartPolicy: Never
      containers: [{name: check, image: local-fixture}]
''');
      final test = await query('kubernetes_workspace_test_start', {
        'directory': directory,
        'file': job.path,
      });
      expect(test['error']['code'], 'CONFLICT');
      expect(cluster.writes, 0);
      cluster.targetId = 'another-target';
      expect(
        await reopenedSharedOwnership(),
        KubernetesOwnershipKind.unassociated,
      );
      cluster.targetId = fixture.target.id;
      expect((await query(unregister, shared))['namespaceUid'], 'shared-uid');
      expect(await sharedMemberStatus(), {
        ...(previous['members'][0] as Map),
        'state': 'ready',
        'reason': 'ready',
      });
      expect(await storage.readAsString(), beforeRegister);
      expect(jsonDecode(beforeRegister)['version'], 5);
      expect(await query(register, shared), registered);
      cluster.namespace('shared', 'replacement-uid');
      expect(
        await reopenedSharedOwnership(),
        KubernetesOwnershipKind.unassociated,
      );
      expect((await query(register, shared))['error']['code'], 'CONFLICT');
      expect(
        (await call('gcm_help', {
          'tool': unregister,
        }))['tool']['annotations']['destructiveHint'],
        true,
      );
      for (final rejected in [
        {...shared, 'targetId': 'stale-target'},
        {...shared, 'namespaceUid': 'replacement-uid'},
        {...shared, 'namespace': 'other-name'},
      ]) {
        expect(
          (await query(unregister, rejected))['error']['code'],
          'CONFLICT',
        );
      }
      expect(
        (await query(register, {
          ...shared,
          'namespaceUid': 'replacement-uid',
        }))['namespace']['uid'],
        'replacement-uid',
      );
      expect((await query(unregister, shared))['namespaceUid'], 'shared-uid');
      expect(await reopenedSharedOwnership(), KubernetesOwnershipKind.public);
      expect((await query(unregister, shared))['error']['code'], 'CONFLICT');
      cluster.namespaces.remove('shared');
      expect(
        (await query(unregister, {
          ...shared,
          'namespaceUid': 'replacement-uid',
        }))['namespaceUid'],
        'replacement-uid',
      );
      expect(await storage.readAsString(), beforeRegister);

      await prepareService('race');
      final registerRace = query(register, {
        ...shared,
        'namespace': 'race',
        'namespaceUid': 'race-uid',
      });
      await cluster.registrationReadStarted.future;
      final openedForStart = sessionOpened = Completer<void>();
      final startRace = query(startTool, realStart);
      try {
        await openedForStart.future.timeout(const Duration(seconds: 5));
        expect(cluster.namespaceReads, 1);
      } finally {
        sessionOpened = null;
        cluster.releaseRegistrationRead.complete();
      }
      expect(
        (await registerRace)['namespace']['ownership']['category'],
        'public',
      );
      expect((await startRace)['error']['code'], 'CONFLICT');
      final raceIdentity = {
        ...shared,
        'namespace': 'race',
        'namespaceUid': 'race-uid',
      };
      final removals = await Future.wait([
        query(unregister, raceIdentity),
        query(unregister, raceIdentity),
      ]);
      expect(
        removals.map(
          (result) => result['namespaceUid'] ?? result['error']['code'],
        ),
        unorderedEquals(['race-uid', 'CONFLICT']),
      );
      expect(await storage.readAsString(), beforeRegister);
      expect(cluster.writes, 0);

      cluster.namespace('shared', 'shared-uid');
      expect(await query(register, shared), registered);
      cluster.targetId = 'new-cluster';
      final replacement = {...shared, 'targetId': 'new-cluster'};
      expect(
        (await query(register, replacement))['namespace']['uid'],
        'shared-uid',
      );
      expect((await query(unregister, shared))['error']['code'], 'CONFLICT');
      final beforeStale = await storage.readAsString();
      const damagedRegistry = '{"version":6, "damaged-marker":';
      await storage.writeAsString(damagedRegistry);
      try {
        final normalError = (await query(unregister, replacement))['error'];
        expect(normalError['code'], 'RUNTIME_UNAVAILABLE');
        expect(await storage.readAsString(), damagedRegistry);
        final opensAfterNormal = targetOpens;
        final staleError = (await query(unregister, {
          ...replacement,
          'stale': true,
        }))['error'];
        expect(targetOpens, opensAfterNormal);
        expect(await storage.readAsString(), damagedRegistry);
        expect(staleError, normalError);
      } finally {
        await storage.writeAsString(beforeStale);
      }
      unavailable = true;
      final beforeOpens = targetOpens;
      for (final mismatched in [
        {...shared, 'targetId': 'missing-target'},
        {...shared, 'namespaceUid': 'missing-uid'},
        {...shared, 'namespace': 'missing-name'},
      ]) {
        final result = await query(unregister, {...mismatched, 'stale': true});
        expect(result['error']['code'], 'CONFLICT');
      }
      expect(await storage.readAsString(), beforeStale);
      final staleArgs = {...shared, 'stale': true};
      final staleAttempts = await Future.wait([
        query(unregister, staleArgs),
        query(unregister, staleArgs),
      ]);
      final stale = staleAttempts.singleWhere(
        (result) => result['target'] != null,
      );
      expect(stale['target'], {'id': 'cluster-uid'});
      expect(stale['namespaceUid'], 'shared-uid');
      expect(
        staleAttempts.singleWhere(
          (result) => result['error'] != null,
        )['error']['code'],
        'CONFLICT',
      );
      expect(targetOpens, beforeOpens);
      unavailable = false;
      expect(await reopenedSharedOwnership(), KubernetesOwnershipKind.public);
      expect(
        (await query(unregister, replacement))['namespaceUid'],
        'shared-uid',
      );
      expect(await storage.readAsString(), beforeRegister);
      expect(cluster.writes, 0);
    },
  );

  test('settings switch on launch starts the server; off stops it', () async {
    final controller = McpSettingsController(
      systemService: systemService,
      containerService: containerService,
      imageService: imageService,
      mountService: mountService,
      networkService: networkService,
      composeService: composeService,
      projectService: projectService,
      registryService: registryService,
    )..port = 0;

    // 启动时按设置开关拉起（enabled 默认 true）。
    await controller.sync();
    expect(controller.running, isTrue, reason: controller.lastError ?? '');
    expect(controller.boundPort, isNotNull);
    expect(controller.boundPort, isNot(0));

    // 关闭开关停止服务。
    await controller.setEnabled(false);
    expect(controller.running, isFalse);
    expect(controller.boundPort, isNull);

    // 重新打开再次拉起。
    await controller.setEnabled(true);
    expect(controller.running, isTrue, reason: controller.lastError ?? '');

    await controller.setEnabled(false);
  });
}

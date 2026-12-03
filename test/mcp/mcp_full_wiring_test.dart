import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/settings/mcp_settings_controller.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/container_service.dart';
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
  _WorkspaceKubernetesService({required super.open, super.lookupOwnership});

  final starts = <({String directory, List<String> files, String? targetId})>[];

  @override
  Future<
    ({
      KubernetesTarget target,
      KubernetesNamespace namespace,
      List<KubernetesResource> resources,
    })
  >
  startWorkspaceServices({
    required String directory,
    required List<String> files,
    String? expectedTargetId,
    String? expectedNamespaceUid,
    Map<String, String> observedNamespaceUids = const {},
  }) async {
    starts.add((
      directory: directory,
      files: files,
      targetId: expectedTargetId,
    ));
    return (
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
    imageService = ImageService(
      bridge: bridge,
      containerService: containerService,
    );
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
      var unavailable = false;
      final kubernetes = _WorkspaceKubernetesService(
        open: () async {
          if (unavailable) {
            throw const GcmException(
              GcmErrorCode.runtimeUnavailable,
              '远程或无法核实为本机的 Kubernetes 目标不受支持。',
            );
          }
          return fixture;
        },
        lookupOwnership: fixture.service.lookupOwnership,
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
      final negotiatedVersion =
          (initBody!['result'] as Map<String, dynamic>)['protocolVersion']
              as String?;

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
      // 精简注册模式（2026-10-26 用户拍板）：tools/list 只暴露两个入口工具。
      expect(names, <String>{'gcm_help', 'gcm_call'});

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
        'image_list',
        'image_inspect',
        'image_delete',
        'image_delete_audit',
        'image_pull',
        'image_save',
        'image_load',
        'mount_list',
        'mount_inspect',
        'network_list',
        'network_get',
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
        'project_list',
        'project_get',
        'project_init',
        'project_build',
        'project_test',
        'project_reclaim',
        'project_resource_record',
        'project_cleanup_plan',
        'project_cleanup_execute',
        'project_resource_release_keep',
        'project_publish',
        'project_restore',
        'registry_status',
        'registry_start',
        'registry_stop',
        'kubernetes_namespace_list',
        'kubernetes_resource_list',
        'kubernetes_workspace_services_start',
        'kubernetes_joint_test_bind',
        'kubernetes_joint_test_list',
        'kubernetes_joint_test_status',
        'kubernetes_workspace_test_start',
        'kubernetes_workspace_test_status',
        'kubernetes_workspace_test_logs',
        'kubernetes_workspace_test_cancel',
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
      expect(help['totalTools'], 10);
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
      const startTool = 'kubernetes_workspace_services_start';
      final startHelp = await call('gcm_help', {'tool': startTool});
      final startDefinition = startHelp['tool'] as Map;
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
      const directory = '/工程/工作区';
      const files = ['$directory/deployment.yaml', '$directory/service.yaml'];
      final invalidStart = await query(startTool, {
        'directory': directory,
        'files': [],
      });
      expect(invalidStart['error']['code'], 'INVALID_ARGUMENT');
      expect(kubernetes.starts, isEmpty);
      final started = await query(startTool, {
        'directory': directory,
        'files': files,
        'targetId': 'cluster-uid',
      });
      final start = kubernetes.starts.single;
      expect(start.directory, directory);
      expect(start.files, files);
      expect(start.targetId, 'cluster-uid');
      expect(started['target'], containsPair('id', 'cluster-uid'));
      expect(started['namespace'], containsPair('uid', 'workspace-uid'));
      expect(started['namespace']['ownership'], {
        'category': 'workspace',
        'workspacePath': directory,
      });
      expect(
        {
          for (final resource in started['resources'] as List)
            resource['kind']: resource['uid'],
        },
        {'Deployment': 'web-uid', 'Service': 'web-service-uid'},
      );
      final startedWithoutTarget = await query(startTool, {
        'directory': directory,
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
      expect(second['namespaces'][0]['ownership']['category'], 'public');
      expect(second['namespaces'][1]['ownership']['category'], 'workspace');
      expect(
        second['namespaces'][1]['ownership']['workspacePath'],
        startsWith('/工程/'),
      );
      expect(second['hasMore'], false);
      expect(second['nextOffset'], isNull);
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

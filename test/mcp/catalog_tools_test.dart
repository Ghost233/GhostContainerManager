import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/catalog_revision.dart';
import 'package:ghost_container_manager/mcp/tool_catalog.dart';
import 'package:ghost_container_manager/mcp/tool_example.dart';
import 'package:ghost_container_manager/mcp/tools/catalog_tools.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

void main() {
  group('catalogRevision（issue #30）', () {
    test('sha256HexDigest 通过 FIPS 180-4 标准已知向量', () {
      // 空串（单分块边界）。
      expect(
        sha256HexDigest(utf8.encode('')),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      // 短消息。
      expect(
        sha256HexDigest(utf8.encode('abc')),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      // 56 字节消息，跨两个分块。
      expect(
        sha256HexDigest(
          utf8.encode(
            'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq',
          ),
        ),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );
    });

    test('catalogRevision 为 12 位小写 hex 且重复调用稳定', () {
      final revision = catalogRevision();
      expect(revision, matches(RegExp(r'^[0-9a-f]{12}$')));
      expect(catalogRevision(), revision);
    });

    test('canonicalJson 对 Map 键递归排序', () {
      expect(
        canonicalJson(<String, Object?>{
          'b': 1,
          'a': <String, Object?>{'y': null, 'x': true},
        }),
        '{"a":{"x":true,"y":null},"b":1}',
      );
    });
  });

  group('tool catalog', () {
    test('124 entries across nine domains', () {
      expect(kToolCatalog, hasLength(124));
      expect(kToolCatalog, <ToolCatalogEntry>[
        ...systemCatalog,
        ...containerCatalog,
        ...imageCatalog,
        ...mountCatalog,
        ...networkCatalog,
        ...composeCatalog,
        ...projectCatalog,
        ...registryCatalog,
        ...kubernetesCatalog,
      ]);
      expect(kToolCatalog.map((e) => e.name).toSet(), hasLength(124));
      for (final entry in kToolCatalog) {
        expect(identical(catalogEntryByName(entry.name), entry), isTrue);
      }
      final byDomain = catalogByDomain();
      expect(byDomain.keys, <String>[
        'system',
        'container',
        'image',
        'mount',
        'network',
        'compose',
        'project',
        'registry',
        'kubernetes',
      ]);
      expect(byDomain['system'], hasLength(8));
      expect(byDomain['container'], hasLength(18));
      expect(byDomain['image'], hasLength(14));
      expect(byDomain['mount'], hasLength(7));
      expect(byDomain['network'], hasLength(7));
      expect(byDomain['compose'], hasLength(18));
      expect(byDomain['project'], hasLength(26));
      expect(byDomain['registry'], hasLength(3));
      expect(byDomain['kubernetes'], hasLength(23));
    });

    test('catalogEntryByName resolves known and rejects unknown', () {
      expect(catalogEntryByName('container_list')?.domain, 'container');
      expect(
        catalogEntryByName('registry_stop')?.annotations.destructiveHint,
        isTrue,
      );
      expect(catalogEntryByName('nope'), isNull);
    });

    test('every catalog entry has a non-empty title and description', () {
      for (final entry in kToolCatalog) {
        expect(entry.title, isNotEmpty, reason: entry.name);
        expect(entry.description, isNotEmpty, reason: entry.name);
      }
    });

    test('issue #35：35 个工具各有一份通过自身 inputSchema 校验的示例', () {
      for (final entry in kToolCatalog) {
        final example = exampleForSchema(entry.inputSchema);
        expect(example, isA<Map<String, Object?>>(), reason: entry.name);
        expect(
          () => entry.inputSchema.validate(example),
          returnsNormally,
          reason: '${entry.name} 的示例必须通过自身 schema 校验',
        );
      }
    });

    test(
      'every entry declares both schemas and all five annotation fields',
      () {
        // issue #29：注册表是唯一事实来源，每个条目必须自带 inputSchema、
        // outputSchema 与完整五字段注解（title/RO/D/I/OW），gcm_help、
        // gcm_call 分发校验与测试全部从这里读。
        for (final entry in kToolCatalog) {
          expect(entry.inputSchema, isNotNull, reason: entry.name);
          expect(entry.outputSchema, isNotNull, reason: entry.name);
          final annotations = entry.annotations;
          expect(annotations.title, isNotEmpty, reason: entry.name);
          expect(annotations.readOnlyHint, isA<bool>(), reason: entry.name);
          expect(annotations.destructiveHint, isA<bool>(), reason: entry.name);
          expect(annotations.idempotentHint, isA<bool>(), reason: entry.name);
          // 规格 §3：所有工具操作本机运行时，openWorldHint 一律 true。
          expect(annotations.openWorldHint, isTrue, reason: entry.name);
        }
      },
    );

    test('entry domain matches the tool name prefix', () {
      const explicitDomainExceptions = <String, String>{
        'directory_list': 'project',
        'directory_register': 'project',
        'directory_unregister': 'project',
        'resource_protection_list': 'project',
      };
      for (final entry in kToolCatalog) {
        final allowedException =
            explicitDomainExceptions[entry.name] == entry.domain;
        expect(
          allowedException || entry.name.startsWith('${entry.domain}_'),
          isTrue,
          reason: '${entry.name} in domain ${entry.domain}',
        );
      }
    });

    test('catalog annotations mirror the spec RO/D/I decisions', () {
      // 抽查规格 §3 表中的代表性注解（readOnly/destructive/idempotent）。
      final expected = <String, (bool ro, bool d, bool i)>{
        'system_status': (true, false, true),
        'system_stop': (false, true, true),
        'container_create': (false, false, false),
        'container_kill': (false, true, true),
        'container_exec': (false, false, false),
        'image_delete': (false, true, true),
        'compose_down': (false, true, true),
        'project_init': (false, false, false),
        'project_reclaim': (false, true, true),
        'project_publish': (false, true, true),
        'directory_unregister': (false, true, true),
        'registry_stop': (false, true, true),
      };
      for (final sample in expected.entries) {
        final entry = catalogEntryByName(sample.key);
        expect(entry, isNotNull, reason: sample.key);
        expect(
          entry!.annotations.readOnlyHint,
          sample.value.$1,
          reason: sample.key,
        );
        expect(
          entry.annotations.destructiveHint,
          sample.value.$2,
          reason: sample.key,
        );
        expect(
          entry.annotations.idempotentHint,
          sample.value.$3,
          reason: sample.key,
        );
      }
    });

    test('idempotentHint 与生命周期并发契约逐一核对', () {
      // 对照 docs/spec/container-lifecycle.md §3 并发契约核对：
      // start/stop/kill 幂等（重试无额外效果）；delete 对 notFound 视为
      // 成功（幂等）；create 重名报 CONFLICT（非幂等）；restart 每次执行
      // 都是一个完整的 stop+start 周期——合成、非原子、重复调用有额外效果
      // （MCP idempotentHint 语义），故非幂等；exec 每次在容器内真实执行
      // 进程，非幂等。与上面 #30 的抽样测试共存：这张表是穷举断言。
      const expected = <String, bool>{
        'system_status': true,
        'system_start': true,
        'system_stop': true,
        'system_df': true,
        'system_info': true,
        'system_context_list': true,
        'system_prune': false,
        'system_builder_prune': false,
        'container_list': true,
        'container_inspect': true,
        'container_logs': true,
        'container_stats': true,
        'container_create': false,
        'container_start': true,
        'container_stop': true,
        'container_restart': false,
        'container_kill': true,
        'container_delete': true,
        'container_exec': false,
        'container_pause': true,
        'container_unpause': true,
        'container_rename': false,
        'container_cp': false,
        'container_prune': false,
        'container_top': true,
        'container_diff': true,
        'image_list': true,
        'image_inspect': true,
        'image_delete': true,
        'image_delete_audit': true,
        'image_pull': true,
        'image_save': false,
        'image_load': false,
        'image_archive_checksum': true,
        'image_build': false,
        'image_tag': true,
        'image_push': true,
        'image_history': true,
        'image_prune': false,
        'image_deletion_audit': true,
        'mount_list': true,
        'mount_inspect': true,
        'mount_volume_list': true,
        'mount_volume_create': false,
        'mount_volume_inspect': true,
        'mount_volume_delete': false,
        'mount_volume_prune': false,
        'network_list': true,
        'network_get': true,
        'network_create': false,
        'network_delete': false,
        'network_connect': false,
        'network_disconnect': false,
        'network_prune': false,
        'compose_list': true,
        'compose_events': true,
        'compose_config': true,
        'compose_up': true,
        'compose_run': false,
        'compose_task_status': true,
        'compose_task_wait': true,
        'compose_task_cancel': true,
        'compose_exec': false,
        'compose_logs': true,
        'compose_stop': true,
        'compose_down': true,
        'compose_detect': true,
        'compose_build': false,
        'compose_pull': true,
        'compose_restart': false,
        'compose_ps': true,
        'compose_task_list': true,
        'project_list': true,
        'project_get': true,
        'project_init': false,
        'project_build': false,
        'project_test': false,
        'project_reclaim': true,
        'project_resource_record': true,
        'project_cleanup_policy': true,
        'project_cleanup_policy_tighten': true,
        'project_cleanup_plan': false,
        'project_cleanup_execute': false,
        'project_cleanup_history_batch_plan': false,
        'project_cleanup_history_batch_execute': false,
        'project_cleanup_records': true,
        'project_startup_inventory': true,
        'project_cleanup_recheck': false,
        'project_resource_release_keep': true,
        'project_publish': true,
        'project_restore': true,
        'project_cleanup_preview': true,
        'directory_list': true,
        'directory_register': true,
        'directory_unregister': true,
        'resource_protection_list': true,
        'project_image_history': true,
        'project_build_logs': true,
        'registry_status': true,
        'registry_start': true,
        'registry_stop': true,
        'kubernetes_namespace_list': true,
        'kubernetes_namespace_register_public': true,
        'kubernetes_namespace_unregister_public': true,
        'kubernetes_resource_list': true,
        'kubernetes_workspace_services_start': true,
        'kubernetes_joint_test_bind': true,
        'kubernetes_joint_test_list': true,
        'kubernetes_joint_test_status': true,
        'kubernetes_workspace_test_start': false,
        'kubernetes_workspace_test_status': true,
        'kubernetes_workspace_test_logs': true,
        'kubernetes_workspace_test_cancel': true,
        'kubernetes_pod_logs': true,
        'kubernetes_event_list': true,
        'kubernetes_resource_get': true,
        'kubernetes_workload_scale': true,
        'kubernetes_workload_restart': false,
        'kubernetes_resource_delete': false,
        'kubernetes_terminal_pods_cleanup': false,
        'kubernetes_joint_test_unbind': true,
        'kubernetes_joint_test_delete': true,
        'kubernetes_workspace_test_abandon': true,
        'kubernetes_namespace_unregister_stale': true,
      };
      expect(kToolCatalog, hasLength(expected.length));
      for (final entry in kToolCatalog) {
        expect(
          expected.containsKey(entry.name),
          isTrue,
          reason: '穷举表缺少 ${entry.name}',
        );
        expect(
          entry.annotations.idempotentHint,
          expected[entry.name],
          reason: entry.name,
        );
      }
    });
  });

  group('buildBusinessToolRegistry', () {
    test('collects only wired domains (system + container here)', () {
      final bridge = FakeContainerBridge();
      final registry = buildBusinessToolRegistry(
        systemService: SystemService(bridge: bridge),
        containerService: ContainerService(bridge: bridge),
      );
      expect(
        registry.callbacks.keys,
        containsAll(<String>[
          'system_status',
          'system_start',
          'system_stop',
          'system_df',
          'system_info',
          'system_context_list',
          'system_prune',
          'system_builder_prune',
          'container_list',
          'container_exec',
          'container_pause',
          'container_diff',
        ]),
      );
      expect(registry.callbacks, hasLength(26));
      expect(registry.callbacks.containsKey('image_list'), isFalse);
    });
  });

  group('ToolCallbackRegistry 定义快照（issue #29 验收 4）', () {
    test('注册时保存完整定义快照，元数据即注册表条目本身', () {
      final bridge = FakeContainerBridge();
      final registry = buildBusinessToolRegistry(
        systemService: SystemService(bridge: bridge),
        containerService: ContainerService(bridge: bridge),
      );
      expect(registry.tools, hasLength(26));
      for (final snapshot in registry.tools.values) {
        final entry = catalogEntryByName(snapshot.name);
        expect(entry, isNotNull, reason: snapshot.name);
        // registerCatalogTool 透传条目对象本身：快照与注册表不可能漂移。
        expect(
          identical(snapshot.inputSchema, entry!.inputSchema),
          isTrue,
          reason: snapshot.name,
        );
        expect(
          identical(snapshot.outputSchema, entry.outputSchema),
          isTrue,
          reason: snapshot.name,
        );
        expect(
          identical(snapshot.annotations, entry.annotations),
          isTrue,
          reason: snapshot.name,
        );
        expect(snapshot.title, entry.title, reason: snapshot.name);
        expect(snapshot.description, entry.description, reason: snapshot.name);
      }
    });

    test('callbacks 是由快照派生的只读视图', () {
      final bridge = FakeContainerBridge();
      final registry = buildBusinessToolRegistry(
        systemService: SystemService(bridge: bridge),
        containerService: ContainerService(bridge: bridge),
      );
      expect(
        registry.callbacks.keys,
        registry.tools.keys,
        reason: 'callbacks 必须覆盖全部已注册工具',
      );
      for (final name in registry.tools.keys) {
        expect(
          identical(registry.callbacks[name], registry.tools[name]!.callback),
          isTrue,
          reason: name,
        );
      }
    });
  });

  group('gcm_help/gcm_call 以注册快照为准（部分接线 e2e）', () {
    late HttpClient client;
    late StreamableMcpServer httpServer;
    String? sessionId;
    String? protocolVersion;

    setUp(() async {
      sessionId = null;
      protocolVersion = null;
      final bridge = FakeContainerBridge();
      httpServer = StreamableMcpServer(
        serverFactory: (_) {
          final server = McpServer(
            const Implementation(name: 'catalog-snapshot-test', version: '0'),
          );
          registerCatalogTools(
            server,
            buildBusinessToolRegistry(
              systemService: SystemService(bridge: bridge),
              containerService: ContainerService(bridge: bridge),
            ),
          );
          return server;
        },
        host: '127.0.0.1',
        port: 0,
        path: '/mcp',
        enableJsonResponse: true,
      );
      await httpServer.start();
      client = HttpClient();
    });

    tearDown(() async {
      client.close(force: true);
      await httpServer.stop();
    });

    Future<Map<String, dynamic>> rpc(Map<String, dynamic> body) async {
      final request = await client.postUrl(
        Uri.parse('http://127.0.0.1:${httpServer.boundPort}/mcp'),
      );
      request.headers
        ..contentType = ContentType.json
        ..set(HttpHeaders.acceptHeader, 'application/json, text/event-stream');
      if (sessionId != null) request.headers.set('mcp-session-id', sessionId!);
      if (protocolVersion != null) {
        request.headers.set('mcp-protocol-version', protocolVersion!);
      }
      request.write(jsonEncode(body));
      final response = await request.close();
      final text = await utf8.decoder.bind(response).join();
      expect(response.statusCode, inInclusiveRange(200, 202));
      sessionId ??= response.headers.value('mcp-session-id');
      return text.trim().isEmpty
          ? <String, dynamic>{}
          : jsonDecode(text) as Map<String, dynamic>;
    }

    Future<void> initialize() async {
      final initialized = await rpc(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'initialize',
        'params': <String, dynamic>{
          'protocolVersion': '2025-06-18',
          'capabilities': <String, dynamic>{},
          'clientInfo': <String, dynamic>{'name': 'test', 'version': '1.0.0'},
        },
      });
      protocolVersion =
          (initialized['result'] as Map<String, dynamic>)['protocolVersion']
              as String?;
      await rpc(<String, dynamic>{
        'jsonrpc': '2.0',
        'method': 'notifications/initialized',
      });
    }

    var nextId = 100;
    Future<Map<String, dynamic>> callTool(
      String name,
      Map<String, dynamic> arguments,
    ) async {
      final body = await rpc(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': nextId++,
        'method': 'tools/call',
        'params': <String, dynamic>{'name': name, 'arguments': arguments},
      });
      return body['result'] as Map<String, dynamic>;
    }

    test('gcm_help 只列出已接线的 26 个工具，未接线域不出现', () async {
      await initialize();
      final result = await callTool('gcm_help', <String, dynamic>{});
      final structured = result['structuredContent'] as Map<String, dynamic>;
      expect(structured['totalTools'], 26);
      expect((structured['domains'] as Map<String, dynamic>).keys, <String>[
        'system',
        'container',
      ]);
    });

    test('gcm_help 过滤未接线域返回空目录', () async {
      await initialize();
      final result = await callTool('gcm_help', <String, dynamic>{
        'domain': 'image',
      });
      final structured = result['structuredContent'] as Map<String, dynamic>;
      expect(structured['totalTools'], 0);
      expect(structured['domains'], isEmpty);
    });

    test('gcm_call 调未接线的已知工具返回 NOT_FOUND', () async {
      await initialize();
      final result = await callTool('gcm_call', <String, dynamic>{
        'tool': 'image_list',
        'arguments': <String, dynamic>{},
      });
      expect(result['isError'], isTrue);
      final structured = (result['structuredContent'] as Map)
          .cast<String, dynamic>();
      expect((structured['error'] as Map)['code'], 'NOT_FOUND');
    });

    test('issue #30：default 与 domain 模式响应含相同 catalogRevision', () async {
      await initialize();
      final defaultResult = await callTool('gcm_help', <String, dynamic>{});
      final domainResult = await callTool('gcm_help', <String, dynamic>{
        'domain': 'container',
      });
      final defaultStructured = (defaultResult['structuredContent'] as Map)
          .cast<String, dynamic>();
      final domainStructured = (domainResult['structuredContent'] as Map)
          .cast<String, dynamic>();
      final revision = defaultStructured['catalogRevision'];
      expect(revision, isA<String>());
      expect(revision, matches(RegExp(r'^[0-9a-f]{12}$')));
      expect(domainStructured['catalogRevision'], revision);
      expect(revision, catalogRevision());
    });

    test('issue #30：tool 模式返回单工具完整定义', () async {
      await initialize();
      final result = await callTool('gcm_help', <String, dynamic>{
        'tool': 'container_create',
      });
      expect(result['isError'], isNot(true));
      final structured = (result['structuredContent'] as Map)
          .cast<String, dynamic>();
      expect(structured['mode'], 'tool');
      expect(structured['catalogRevision'], catalogRevision());
      final tool = (structured['tool'] as Map).cast<String, dynamic>();
      expect(tool['name'], 'container_create');
      expect(tool['domain'], 'container');
      expect(tool['title'], 'Create Container');
      expect(tool['description'] as String, isNotEmpty);
      final inputSchema = (tool['inputSchema'] as Map).cast<String, dynamic>();
      expect(
        (inputSchema['properties'] as Map).keys,
        containsAll(<String>['image', 'name', 'ports', 'mounts']),
      );
      final outputSchema = (tool['outputSchema'] as Map)
          .cast<String, dynamic>();
      expect(
        outputSchema['required'] as List,
        containsAll(<String>['id', 'name', 'status', 'warnings']),
      );
      final annotations = (tool['annotations'] as Map).cast<String, dynamic>();
      expect(annotations['readOnlyHint'], isFalse);
      expect(annotations['destructiveHint'], isFalse);
      expect(annotations['idempotentHint'], isFalse);
      expect(annotations['openWorldHint'], isTrue);
      expect(tool.containsKey('meta'), isTrue);
    });

    test('issue #30：domain 与 tool 同传返回 INVALID_ARGUMENT', () async {
      await initialize();
      final result = await callTool('gcm_help', <String, dynamic>{
        'domain': 'container',
        'tool': 'container_create',
      });
      expect(result['isError'], isTrue);
      final structured = (result['structuredContent'] as Map)
          .cast<String, dynamic>();
      final error = (structured['error'] as Map).cast<String, dynamic>();
      expect(error['code'], 'INVALID_ARGUMENT');
      expect(error['message'] as String, contains('互斥'));
    });

    test('issue #30：未知工具名返回结构化错误并附合法名提示', () async {
      await initialize();
      final result = await callTool('gcm_help', <String, dynamic>{
        'tool': 'nope_not_a_tool',
      });
      expect(result['isError'], isTrue);
      final structured = (result['structuredContent'] as Map)
          .cast<String, dynamic>();
      final error = (structured['error'] as Map).cast<String, dynamic>();
      expect(error['code'], 'NOT_FOUND');
      expect(error['message'] as String, contains('nope_not_a_tool'));
      final hint = error['hint'] as String;
      expect(hint, contains('gcm_help'));
      expect(hint, contains('container_create'));
    });

    test('issue #35：gcm_call 外层注解保守为 destructive（钉住防回退）', () async {
      await initialize();
      final body = await rpc(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': nextId++,
        'method': 'tools/list',
        'params': <String, dynamic>{},
      });
      final tools = ((body['result'] as Map<String, dynamic>)['tools'] as List)
          .cast<Map<String, dynamic>>();
      final call = tools.singleWhere((t) => t['name'] == 'gcm_call');
      final annotations = (call['annotations'] as Map).cast<String, dynamic>();
      expect(annotations['destructiveHint'], isTrue);
      expect(annotations['readOnlyHint'], isFalse);
      expect(annotations['idempotentHint'], isFalse);
    });

    test('issue #35：未知 domain 返回中文结构化错误（不走协议层 -32602）', () async {
      await initialize();
      final result = await callTool('gcm_help', <String, dynamic>{
        'domain': 'bogus',
      });
      expect(result['isError'], isTrue);
      final structured = (result['structuredContent'] as Map)
          .cast<String, dynamic>();
      final error = (structured['error'] as Map).cast<String, dynamic>();
      expect(error['code'], 'INVALID_ARGUMENT');
      expect(error['message'] as String, contains('未知域'));
      expect(error['hint'] as String, contains('container'));
    });

    test('issue #35：tool 模式响应含示例参数', () async {
      await initialize();
      final result = await callTool('gcm_help', <String, dynamic>{
        'tool': 'container_create',
      });
      final structured = (result['structuredContent'] as Map)
          .cast<String, dynamic>();
      final tool = (structured['tool'] as Map).cast<String, dynamic>();
      expect(tool['example'], isA<Map<String, dynamic>>());
      expect((tool['example'] as Map).containsKey('image'), isTrue);
    });

    test('issue #30：catalogRevision 跨服务器实例一致', () async {
      await initialize();
      final first = await callTool('gcm_help', <String, dynamic>{});
      final firstRevision =
          ((first['structuredContent'] as Map)
                  .cast<String, dynamic>())['catalogRevision']
              as String;

      // 第二个完全独立的服务器实例（独立 McpServer + 独立端口）。
      final bridge = FakeContainerBridge();
      final secondServer = StreamableMcpServer(
        serverFactory: (_) {
          final server = McpServer(
            const Implementation(name: 'catalog-snapshot-test-2', version: '0'),
          );
          registerCatalogTools(
            server,
            buildBusinessToolRegistry(
              systemService: SystemService(bridge: bridge),
              containerService: ContainerService(bridge: bridge),
            ),
          );
          return server;
        },
        host: '127.0.0.1',
        port: 0,
        path: '/mcp',
        enableJsonResponse: true,
      );
      await secondServer.start();
      final secondClient = HttpClient();
      String? secondSession;
      String? secondProtocol;
      try {
        Future<Map<String, dynamic>> secondRpc(
          Map<String, dynamic> body,
        ) async {
          final request = await secondClient.postUrl(
            Uri.parse('http://127.0.0.1:${secondServer.boundPort}/mcp'),
          );
          request.headers
            ..contentType = ContentType.json
            ..set(
              HttpHeaders.acceptHeader,
              'application/json, text/event-stream',
            );
          if (secondSession != null) {
            request.headers.set('mcp-session-id', secondSession!);
          }
          if (secondProtocol != null) {
            request.headers.set('mcp-protocol-version', secondProtocol);
          }
          request.write(jsonEncode(body));
          final response = await request.close();
          final text = await utf8.decoder.bind(response).join();
          expect(response.statusCode, inInclusiveRange(200, 202));
          secondSession ??= response.headers.value('mcp-session-id');
          return text.trim().isEmpty
              ? <String, dynamic>{}
              : jsonDecode(text) as Map<String, dynamic>;
        }

        final initialized = await secondRpc(<String, dynamic>{
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'initialize',
          'params': <String, dynamic>{
            'protocolVersion': '2025-06-18',
            'capabilities': <String, dynamic>{},
            'clientInfo': <String, dynamic>{
              'name': 'test2',
              'version': '1.0.0',
            },
          },
        });
        secondProtocol =
            (initialized['result'] as Map<String, dynamic>)['protocolVersion']
                as String?;
        await secondRpc(<String, dynamic>{
          'jsonrpc': '2.0',
          'method': 'notifications/initialized',
        });
        final second = await secondRpc(<String, dynamic>{
          'jsonrpc': '2.0',
          'id': 2,
          'method': 'tools/call',
          'params': <String, dynamic>{
            'name': 'gcm_help',
            'arguments': <String, dynamic>{},
          },
        });
        final secondRevision =
            (((second['result'] as Map)['structuredContent'] as Map)
                    .cast<String, dynamic>())['catalogRevision']
                as String;
        expect(secondRevision, firstRevision);
      } finally {
        secondClient.close(force: true);
        await secondServer.stop();
      }
    });

    test('content 与 structuredContent 同步包含完整 JSON、required、query、tools 与 gcm_query', () async {
      await initialize();

      // 1. tools/list 包含 gcm_query 且注解为只读非破坏幂等
      final listBody = await rpc(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': nextId++,
        'method': 'tools/list',
        'params': <String, dynamic>{},
      });
      final tools =
          ((listBody['result'] as Map<String, dynamic>)['tools'] as List)
              .cast<Map<String, dynamic>>();
      final queryTool = tools.singleWhere((t) => t['name'] == 'gcm_query');
      final qAnn = (queryTool['annotations'] as Map).cast<String, dynamic>();
      expect(qAnn['readOnlyHint'], isTrue);
      expect(qAnn['destructiveHint'], isFalse);
      expect(qAnn['idempotentHint'], isTrue);

      // 2. gcm_help({}) 的 content 包含 catalogRevision、tool names 与 required
      final helpAll = await callTool('gcm_help', <String, dynamic>{});
      final helpAllText =
          ((helpAll['content'] as List).single as Map)['text'] as String;
      expect(helpAllText, contains('catalogRevision'));
      expect(helpAllText, contains('container_inspect'));
      final helpAllStructured = (helpAll['structuredContent'] as Map)
          .cast<String, dynamic>();
      final containerList =
          ((helpAllStructured['domains'] as Map)['container'] as List)
              .cast<Map<String, dynamic>>();
      final inspectSummary = containerList.singleWhere(
        (t) => t['name'] == 'container_inspect',
      );
      expect(inspectSummary['required'], ['id']);

      // 3. gcm_help({query: 'status'}) 过滤匹配项
      final helpQuery = await callTool('gcm_help', <String, dynamic>{
        'query': 'status',
      });
      expect(helpQuery['isError'], isNot(true));
      final queryStructured = (helpQuery['structuredContent'] as Map)
          .cast<String, dynamic>();
      expect(queryStructured['query'], 'status');
      expect(queryStructured['totalTools'], greaterThan(0));
      final queryText =
          ((helpQuery['content'] as List).single as Map)['text'] as String;
      expect(queryText, contains('system_status'));

      // 4. gcm_help({tools: [...]}) 批量返回定义并在 content 含 schema
      final helpBatch = await callTool('gcm_help', <String, dynamic>{
        'tools': ['system_status', 'container_inspect'],
      });
      expect(helpBatch['isError'], isNot(true));
      final batchStructured = (helpBatch['structuredContent'] as Map)
          .cast<String, dynamic>();
      expect(batchStructured['mode'], 'tools');
      expect((batchStructured['tools'] as List), hasLength(2));
      final batchText =
          ((helpBatch['content'] as List).single as Map)['text'] as String;
      expect(batchText, contains('inputSchema'));

      // 5. gcm_help({tool: 'container_inspect'}) content 包含完整 schema
      final helpOne = await callTool('gcm_help', <String, dynamic>{
        'tool': 'container_inspect',
      });
      final helpOneText =
          ((helpOne['content'] as List).single as Map)['text'] as String;
      expect(helpOneText, contains('inputSchema'));
      expect(helpOneText, contains('outputSchema'));

      // 6. gcm_query 允许只读工具 system_status 并包含完整 JSON 在 content
      final qOk = await callTool('gcm_query', <String, dynamic>{
        'tool': 'system_status',
        'arguments': <String, dynamic>{},
      });
      expect(qOk['isError'], isNot(true));
      final qOkText =
          ((qOk['content'] as List).single as Map)['text'] as String;
      expect(qOkText, contains('cliVersion'));

      // 7. gcm_query 拒绝非只读工具并指引改用 gcm_call
      final qReject = await callTool('gcm_query', <String, dynamic>{
        'tool': 'container_stop',
        'arguments': <String, dynamic>{'id': 'web'},
      });
      expect(qReject['isError'], isTrue);
      final qRejectError =
          ((qReject['structuredContent'] as Map)['error'] as Map)
              .cast<String, dynamic>();
      expect(qRejectError['code'], 'INVALID_ARGUMENT');
      expect(qRejectError['hint'] as String, contains('gcm_call'));
    });

    test('gcm_help tool/tools 拒绝未接线工具，gcm_call 归一整数型 double 参数', () async {
      await initialize();
      final missingOne = await callTool('gcm_help', <String, dynamic>{
        'tool': 'image_list',
      });
      expect(missingOne['isError'], isTrue);
      final missingOneErr =
          ((missingOne['structuredContent'] as Map)['error'] as Map)
              .cast<String, dynamic>();
      expect(missingOneErr['code'], 'NOT_FOUND');
      expect(missingOneErr['hint'] as String, isNot(contains('image_list')));

      final missingBatch = await callTool('gcm_help', <String, dynamic>{
        'tools': ['system_status', 'image_list'],
      });
      expect(missingBatch['isError'], isTrue);
      expect(
        ((missingBatch['structuredContent'] as Map)['error'] as Map)['code'],
        'NOT_FOUND',
      );

      final created = await callTool('gcm_call', <String, dynamic>{
        'tool': 'container_create',
        'arguments': <String, dynamic>{
          'image': 'alpine:latest',
          'name': 'double-int-test',
          'ports': <Object?>[
            <String, Object?>{'host': 8080.0, 'container': 80.0},
          ],
        },
      });
      expect(created['isError'], isNot(true));

      final listed = await callTool('gcm_query', <String, dynamic>{
        'tool': 'container_list',
        'arguments': <String, dynamic>{'limit': 1.0, 'offset': 0.0},
      });
      expect(listed['isError'], isNot(true));
      expect((listed['structuredContent'] as Map)['returned'], 1);

      final overflow = await callTool('gcm_query', <String, dynamic>{
        'tool': 'container_list',
        'arguments': <String, dynamic>{'limit': 1, 'offset': 1e20},
      });
      expect(overflow['isError'], isTrue);
      expect(
        ((overflow['structuredContent'] as Map)['error'] as Map)['code'],
        'INVALID_ARGUMENT',
      );
    });
  });
}

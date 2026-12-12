import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/bridge/project_cli_adapter.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/mcp/tool_catalog.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';

import '../services/container_service_test.dart' show snapshotPayload;

/// End-to-end evidence for issue #16 acceptance 3: an MCP client speaking
/// Streamable HTTP calls the system_* tools and gets structured results;
/// the two-layer error model surfaces tool failures as isError + error code.
void main() {
  late FakeContainerBridge bridge;
  late GcmMcpServer server;
  late Directory workspace;
  late ContainerService containers;
  final http = HttpClient();

  Uri endpoint() => Uri.parse('http://127.0.0.1:${server.boundPort}/mcp');

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('gcm-http-preview-');
    bridge = _DockerIdentityBridge();
    containers = ContainerService(bridge: bridge);
    server = GcmMcpServer(
      systemService: SystemService(bridge: bridge),
      containerService: containers,
      projectService: ProjectService(
        cli: BridgeProjectCli(bridge),
        containerService: containers,
        imageService: ImageService(bridge: bridge),
        resourceDirectory: '${workspace.path}/resources',
        directoryRegistry: DirectoryRegistry(
          File('${workspace.path}/registry'),
        ),
      ),
      port: 0,
      enableJsonResponse: true,
    );
    await server.start();
  });

  tearDown(() async {
    await server.stop();
    await containers.dispose();
    await workspace.delete(recursive: true);
  });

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
      expect(tool['inputSchema']['properties']['mode']['enum'], [
        'history',
        'workspace',
        'deep',
      ]);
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
      for (final arguments in [
        {'path': path, 'mode': 'unknown'},
        {'project': 'demo', 'mode': 'history'},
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
      final directoryResult = await business('project_cleanup_execute', {
        'path': alias.path,
        'planId': directoryPlan['planId'],
        'approved': [firstTask],
      });
      expect(directoryResult['deleted'], [firstTask]);
      expect(bridge.deleteCalls, 2);
      expect(
        (await registry.retainedContainers(managed.path)).map((row) => row.id),
        [secondTask],
      );
      expect(
        bridge.containers.map((row) => (row['configuration'] as Map)['id']),
        ['gcm-task-${'e' * 32}', 'child', 'unrecorded'],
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

class _DockerIdentityBridge extends FakeContainerBridge {
  String _nativeName(String id) {
    for (final row in containers) {
      final config = row['configuration'] as Map;
      final docker = config['docker'];
      if (docker is Map && docker['Id'] == id) return config['id'] as String;
    }
    return id;
  }

  @override
  Future<Map<String, Object?>> containerInspect(String id) =>
      super.containerInspect(_nativeName(id));

  @override
  Future<void> containerDelete(String id, {bool force = false}) =>
      super.containerDelete(_nativeName(id), force: force);
}

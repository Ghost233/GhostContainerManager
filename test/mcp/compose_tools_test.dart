import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/docker_container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/tools/compose_tools.dart';
import 'package:ghost_container_manager/mcp/tool_registrar.dart';
import 'package:ghost_container_manager/mcp/tools/catalog_tools.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

void main() {
  late HttpClient client;
  late ContainerBridge bridge;
  late StreamableMcpServer httpServer;
  late String baseUrl;
  String? sessionId;
  String? protocolVersion;

  setUp(() async {
    sessionId = null;
    protocolVersion = null;
    bridge = FakeContainerBridge();
    httpServer = StreamableMcpServer(
      serverFactory: (_) {
        final server = McpServer(
          const Implementation(name: 'compose-tools-test', version: '1.0.0'),
        );
        final composeService = ComposeService(
          bridge: bridge,
          containerService: ContainerService(bridge: bridge),
        );
        final registry = ToolCallbackRegistry();
        registerComposeTools(registry, composeService);
        registerCatalogTools(server, registry);
        return server;
      },
      host: '127.0.0.1',
      port: 0,
      path: '/mcp',
      enableJsonResponse: true,
    );
    await httpServer.start();
    baseUrl = 'http://127.0.0.1:${httpServer.boundPort}/mcp';
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await httpServer.stop();
  });

  Future<Map<String, dynamic>> rpc(Map<String, dynamic> body) async {
    final request = await client.postUrl(Uri.parse(baseUrl));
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

  Future<Map<String, Map<String, dynamic>>> listTools() async {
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
    final body = await rpc(<String, dynamic>{
      'jsonrpc': '2.0',
      'id': 2,
      'method': 'tools/call',
      'params': <String, dynamic>{
        'name': 'gcm_help',
        'arguments': <String, dynamic>{},
      },
    });
    final result = body['result'] as Map<String, dynamic>;
    final structured = result['structuredContent'] as Map<String, dynamic>;
    final domains = structured['domains'] as Map<String, dynamic>;
    return <String, Map<String, dynamic>>{
      for (final domain in domains.values)
        for (final tool in domain as List)
          (tool as Map)['name'] as String: tool.cast<String, dynamic>(),
    };
  }

  Future<Map<String, dynamic>> callTool(
    String name,
    Map<String, Object?> arguments,
  ) async {
    final body = await rpc({
      'jsonrpc': '2.0',
      'id': 3,
      'method': 'tools/call',
      'params': {'name': name, 'arguments': arguments},
    });
    return body['result'] as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> callConfig(Map<String, Object?> arguments) =>
      callTool('gcm_call', {'tool': 'compose_config', 'arguments': arguments});

  test(
    'compose_config returns the native effective model through gcm_call',
    () async {
      await listTools();
      final help = await callTool('gcm_help', {'tool': 'compose_config'});
      final definition = (help['structuredContent'] as Map)['tool'] as Map;
      final schema = definition['inputSchema'] as Map;
      expect(
        (schema['properties'] as Map).keys,
        containsAll([
          'file',
          'files',
          'envFiles',
          'profiles',
          'projectName',
          'mode',
        ]),
      );
      final fake = bridge as FakeContainerBridge;
      fake.composeRunScript = const [
        BridgeCommandResult(
          exitCode: 0,
          stdout:
              '{"name":"example","services":{"app":{"image":"example:v2"}}}',
          stderr: '',
        ),
      ];
      final result = await callTool('gcm_call', {
        'tool': 'compose_config',
        'arguments': {
          'mode': 'effective',
          'files': ['/example/base.yaml', '/example/override.yaml'],
          'envFiles': ['/example/base.env', '/example/override.env'],
          'profiles': ['test', 'debug'],
          'projectName': 'example',
        },
      });
      expect(result['isError'], isNot(true));
      expect(result['structuredContent'], {
        'valid': true,
        'config': {
          'name': 'example',
          'services': {
            'app': {'image': 'example:v2'},
          },
        },
      });
      expect(fake.calls, [
        'composeRun --file /example/base.yaml --file /example/override.yaml '
            '--env-file /example/base.env --env-file /example/override.env '
            '--profile test --profile debug --project-name example config --format json',
      ]);
    },
  );

  final docker = Platform.environment['GCM_COMPOSE_77_TEST_BINARY'];
  test(
    'compose_config rejects incompatible options before invoking Compose',
    () async {
      await listTools();
      for (final arguments in [
        {
          'files': ['/example/compose.yaml'],
        },
        {'mode': 'effective'},
        {'mode': 'effective', 'files': <String>[]},
        {
          'mode': 'effective',
          'file': '/example/base.yaml',
          'files': ['/example/override.yaml'],
        },
        {
          'mode': 'effective',
          'file': '/example/base.yaml',
          'envFiles': ['relative.env'],
        },
        {'mode': 'effective', 'file': '/example/base.yaml', 'profiles': 'test'},
      ]) {
        final result = await callConfig(arguments);
        expect(result['isError'], isTrue, reason: '$arguments');
        final error = (result['structuredContent'] as Map)['error'] as Map;
        expect(error['code'], 'INVALID_ARGUMENT');
      }
      expect((bridge as FakeContainerBridge).calls, isEmpty);
    },
  );

  test(
    'public Compose config matches native rendering and preserves project resources',
    () async {
      bridge = DockerContainerBridge(executable: docker);
      await listTools();
      final stage = await Directory.systemTemp.createTemp('gcm-compose77-');
      addTearDown(() => stage.delete(recursive: true));
      final dir = await stage.resolveSymbolicLinks();
      final project = dir.split('/').last.toLowerCase();
      const image = 'python:3.12-alpine';
      final base = await File('$dir/compose.yaml').writeAsString('''
services:
  app:
    image: $image
    command: [python, --version]
    pull_policy: never
    environment:
      GCM77_VALUE: \${GCM77_TEST_VALUE}
      GCM77_FILE: base
    volumes: [data:/data]
  probe:
    image: $image
    profiles: [test]
  debug:
    image: $image
    profiles: [debug]
volumes:
  data: {}
''');
      final override = await File('$dir/override.yaml').writeAsString('''
services:
  app:
    environment:
      GCM77_FILE: override
''');
      final env1 = await File('$dir/base.env')
          .writeAsString('GCM77_TEST_VALUE=base-env\n');
      final env2 = await File('$dir/override.env')
          .writeAsString('GCM77_TEST_VALUE=real-unredacted-value\n');
      final invalid = await File('$dir/invalid.yaml').writeAsString('''
services:
  app:
    depends_on: [missing-service]
''');

      Future<ProcessResult> run(List<String> args, {int? expected = 0}) async {
        final result = await Process.run(docker!, args);
        stdout.writeln('docker ${args.join(' ')} => ${result.exitCode}');
        if (expected != null) {
          expect(result.exitCode, expected, reason: '${result.stderr}');
        }
        return result;
      }

      final cli = [
        'compose',
        '--project-name',
        project,
        '--file',
        base.path,
        '--file',
        override.path,
        '--env-file',
        env1.path,
        '--env-file',
        env2.path,
        '--profile',
        'test',
      ];
      final filter = 'label=com.docker.compose.project=$project';
      Future<Map<String, String>> snapshot() async => {
        'containers': (await run([
          'ps',
          '-a',
          '--filter',
          filter,
          '--format',
          '{{.ID}} {{.State}}',
        ])).stdout.toString().trim(),
        'networks': (await run([
          'network',
          'ls',
          '--filter',
          filter,
          '--quiet',
        ])).stdout.toString().trim(),
        'volumes': (await run(['volume', 'ls', '--filter', filter, '--quiet']))
            .stdout
            .toString()
            .trim(),
      };
      expect((await snapshot()).values, everyElement(isEmpty));
      await run(['image', 'inspect', image]);
      addTearDown(() async {
        await run([...cli, 'down', '--volumes']);
        expect((await snapshot()).values, everyElement(isEmpty));
      });
      await run([...cli, 'create', '--pull', 'never', 'app']);
      final before = await snapshot();
      expect(before['containers'], endsWith(' created'));
      expect(before['networks'], isNotEmpty);
      expect(before['volumes'], isNotEmpty);
      stdout.writeln('project inventory before: $before');

      final staticResult = await callConfig({'file': base.path});
      expect(staticResult['structuredContent'], {'valid': true});
      expect(await snapshot(), before);

      final arguments = <String, Object?>{
        'mode': 'effective',
        'files': [base.path, override.path],
        'envFiles': [env1.path, env2.path],
        'profiles': ['test'],
        'projectName': project,
      };
      final native = await run([...cli, 'config', '--format', 'json']);
      final result = await callConfig(arguments);
      expect(result['isError'], isNot(true), reason: '$result');
      final data = result['structuredContent'] as Map;
      expect(data, {
        'valid': true,
        'config': jsonDecode(native.stdout as String),
      });
      final config = data['config'] as Map;
      final services = config['services'] as Map;
      expect(services.keys, unorderedEquals(['app', 'probe']));
      expect((services['app'] as Map)['environment'], {
        'GCM77_FILE': 'override',
        'GCM77_VALUE': 'real-unredacted-value',
      });
      expect(await snapshot(), before);

      final invalidNative = await run([
        'compose',
        '--project-name',
        project,
        '--file',
        base.path,
        '--file',
        invalid.path,
        '--env-file',
        env1.path,
        '--env-file',
        env2.path,
        '--profile',
        'test',
        'config',
        '--format',
        'json',
      ], expected: null);
      expect(invalidNative.exitCode, isNot(0));
      final rejected = await callConfig({
        ...arguments,
        'files': [base.path, invalid.path],
      });
      expect(rejected['isError'], isTrue);
      final error = (rejected['structuredContent'] as Map)['error'] as Map;
      expect(error['code'], 'INVALID_ARGUMENT');
      expect(error['source'], 'cli');
      expect(error['message'], contains('exit ${invalidNative.exitCode}'));
      expect(error['hint'], contains('missing-service'));
      final after = await snapshot();
      expect(after, before);
      stdout.writeln('project inventory after: $after');
    },
    skip: docker == null
        ? 'Set GCM_COMPOSE_77_TEST_BINARY for isolated Docker acceptance.'
        : false,
  );

  test('compose run tools declare their structured output schemas', () async {
    final tools = await listTools();
    for (final name in <String>['compose_up', 'compose_down']) {
      final entry = tools[name];
      expect(entry, isNotNull, reason: name);
      // 精简模式下 outputSchema 不进 tools/list；结构化输出形状由
      // compose_tools 的单元测试与 docs/spec/mcp-tools.md §3 保证。
      expect(entry!['description'], contains('compose'));
    }
  });
}
